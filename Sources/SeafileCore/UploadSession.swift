import Foundation

/// The house fork's resumable upload sessions (finding 245; the fork's client contract, "Upload
/// sessions"). Keyed by a server-chosen session id, never by folder and name (the cause of 188), so a
/// resume can only ever continue our own bytes. Used for uploads over one chunk when server-info lists
/// upload-sessions; the block path (188) stays for servers without them.
public struct UploadSessionView: Sendable, Equatable {
    public var sessionID: String
    public var offset: Int64
    public var size: Int64
    public var state: String

    init?(_ o: [String: Any]?) {
        guard let o, let id = o["session_id"] as? String, !id.isEmpty else { return nil }
        sessionID = id
        offset = (o["offset"] as? NSNumber)?.int64Value ?? 0
        size = (o["size"] as? NSNumber)?.int64Value ?? 0
        state = o["state"] as? String ?? ""
    }
}

/// What a session upload needs beyond `upload`'s arguments: the session to continue (from the journal
/// entry) and where to record a new one.
public struct SessionResume: Sendable {
    public var sessionID: String?
    public var record: @Sendable (String?) async -> Void
    /// Send the chunks detached (a write answered early, with a transport that can): staged as files here
    /// and sent so they outlive the extension (DetachedUpload.swift). nil: in memory, in this process.
    public var detach: DetachHint?
    /// Told (offset, size) when a session is continued from a non-zero offset: how far a reaped upload got.
    public var resumed: (@Sendable (Int64, Int64) async -> Void)?
    /// Chunks as large as the server takes (64 MiB, halved on 413), in memory: the app's uploads, which
    /// have no extension memory limit. The extension keeps 8 MiB.
    public var largeChunks = false
    public init(sessionID: String?, detach: DetachHint? = nil, record: @escaping @Sendable (String?) async -> Void) {
        self.sessionID = sessionID; self.detach = detach; self.record = record
    }
}

enum UploadSessionError: Error, Equatable {
    /// A create found the name taken (409 file_exists): the caller keeps both another way.
    case nameTaken
    /// The session is gone (expired, cancelled, another user's): start a new one.
    case noSession
}

extension SeafileClient {
    static let sessionHeader = "Seafile-Upload-Session"

    /// `.../seafhttp/upload-api/<token>` (or update-api) as `.../seafhttp/upload-session/<token>`.
    static func sessionURL(_ link: URL) -> URL? {
        var c = URLComponents(url: link, resolvingAgainstBaseURL: false)
        guard var parts = c?.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init),
              parts.count >= 2, ["upload-api", "update-api"].contains(parts[parts.count - 2]) else { return nil }
        parts[parts.count - 2] = "upload-session"
        c?.path = parts.joined(separator: "/")
        c?.query = nil
        return c?.url
    }

    private func session(_ method: String, _ url: URL, id: String?, headers: [String: String] = [:], body: Data? = nil,
                         bodyFile: URL? = nil, detached: DetachedTransfer? = nil) async throws -> HTTPResponse {
        var h = headers
        h["User-Agent"] = userAgent
        if let id { h[Self.sessionHeader] = id } // kept out of URLs and access logs
        // never retried blindly: every step is checked against the session's state on the next attempt
        var req = HTTPRequest(method: method, url: url, headers: h, body: body, timeout: 600)
        req.bodyFile = bodyFile; req.detached = detached
        let r = try await transport.send(req)
        if (200..<300).contains(r.status) { return r }
        let o = (try? JSONSerialization.jsonObject(with: r.body.prefix(4096))) as? [String: Any]
        let code = o?["error_code"] as? String
        switch (r.status, code) {
        case (404, _): throw UploadSessionError.noSession
        case (409, "file_exists"): throw UploadSessionError.nameTaken
        case (409, "file_changed"):
            let cur = (o?["current_file_id"] as? String).flatMap(ObjectID.init) ?? Self.conflictFileID(r)
            throw SeafileError.conflict(serverFileID: cur)
        case (409, "name_collision"): throw SeafileError.nameCollision(existing: o?["existing"] as? String)
        case (403, _): throw SeafileError.forbidden
        default:
            throw SeafileError.server(status: r.status, body: Redact.text(String(decoding: r.body.prefix(300), as: UTF8.self)))
        }
    }

    /// One file through an upload session: continue `resume.sessionID` if the server still has it, else
    /// create one (recorded through `resume.record` before any byte is sent); send from the server's offset;
    /// commit (idempotent); clear the record. `expected`: an update of the file with this id (the server
    /// checks it inside the commit); nil: a create, refused with `nameTaken` when the name is in use.
    func uploadInSession(_ repo: RepoID, dir: String, name: String, source: any UploadSource, expected: ObjectID?,
                         options: UploadOptions, resume: SessionResume) async throws -> UploadResult {
        let link = try await link(expected == nil ? "upload" : "update", repo, dir)
        guard let url = Self.sessionURL(link) else { throw SeafileError.corrupt("unexpected upload link") }
        // detached chunks (an early answer's upload, DetachedUpload.swift): only through a transport that can
        let detacher = resume.detach == nil ? nil : (transport as? any DetachableTransport).flatMap { $0.detaches ? $0 : nil }
        var view: UploadSessionView?
        if let id = resume.sessionID {
            // a chunk an earlier launch left in flight lands (or fails) first: its offset is then the server's
            if let detacher { await detacher.settleEarlier(key: DetachedTransfer.key(sessionID: id)) }
            do { view = UploadSessionView(try json(try await session("GET", url, id: id)) as? [String: Any]) }
            catch UploadSessionError.noSession { view = nil }
            if let v = view, v.size != source.size { // not this content: drop it
                _ = try? await session("DELETE", url, id: v.sessionID)
                view = nil
            }
        }
        if view == nil {
            var o: [String: Any] = ["parent_dir": dir, "file_name": name, "size": source.size]
            if let expected { o["expected_file_id"] = expected.hex } else { o["replace"] = false }
            if let m = options.mtime { o["last_modify"] = ISO8601DateFormatter().string(from: m) }
            let r = try await session("POST", url, id: nil, headers: ["Content-Type": "application/json"],
                                      body: try JSONSerialization.data(withJSONObject: o))
            guard let v = UploadSessionView(try json(r) as? [String: Any]) else { throw SeafileError.corrupt("no upload session id") }
            await resume.record(v.sessionID)
            view = v
        }
        guard var v = view else { throw SeafileError.corrupt("no upload session") }
        try await options.beforePost?()
        // detached chunks are files, not memory: as large as the server takes (64 MiB by default), so a
        // reaped extension leaves as much as possible in flight
        var chunk = detacher != nil || resume.largeChunks ? ChunkFiles.maximum : Int64(min(max(options.chunkSize, 1 << 20), UploadOptions.maxChunkSize))
        if v.offset > 0 {
            options.progress?(v.offset)
            await resume.resumed?(v.offset, source.size)
        }
        while v.offset < source.size {
            try Task.checkCancellation()
            let count = Int(min(chunk, source.size - v.offset))
            let headers = ["Upload-Offset": String(v.offset), "Content-Type": "application/octet-stream"]
            let r: HTTPResponse
            do {
                if detacher != nil, let hint = resume.detach {
                    let key = DetachedTransfer.key(sessionID: v.sessionID)
                    let file = try ChunkFiles.write(source, offset: v.offset, count: count, key: key, in: hint.directory)
                    // the transport owns the file from here (DetachableTransport)
                    r = try await session("PUT", url, id: v.sessionID, headers: headers, bodyFile: file,
                                          detached: DetachedTransfer(key: key, itemID: hint.itemID))
                } else {
                    let data = try source.read(offset: v.offset, count: count)
                    guard !data.isEmpty else { throw SeafileError.corrupt("short read at \(v.offset)") }
                    r = try await session("PUT", url, id: v.sessionID, headers: headers, body: data)
                }
            } catch SeafileError.server(413, _) where (detacher != nil || resume.largeChunks) && chunk > ChunkFiles.minimum {
                chunk = max(chunk / 2, ChunkFiles.minimum) // a server configured for smaller chunks
                continue
            } catch SeafileError.server(409, _) {
                // offset_mismatch: an earlier PUT landed without its answer; carry on from the server's offset
                guard let now = UploadSessionView(try json(try await session("GET", url, id: v.sessionID)) as? [String: Any]) else { throw SeafileError.corrupt("no upload session state") }
                v = now
                continue
            }
            let before = v.offset
            v = UploadSessionView(try json(r) as? [String: Any]) ?? v
            if v.offset <= before { throw SeafileError.corrupt("upload session did not advance at \(before)") }
            options.progress?(v.offset - before)
        }
        let done: [String: Any]?
        do { done = try json(try await session("POST", url.appendingPathComponent("commit"), id: v.sessionID)) as? [String: Any] }
        catch UploadSessionError.nameTaken {
            _ = try? await session("DELETE", url, id: v.sessionID) // its data goes; the caller sends another way
            await resume.record(nil)
            throw UploadSessionError.nameTaken
        } catch SeafileError.conflict(let cur) {
            _ = try? await session("DELETE", url, id: v.sessionID) // changed on the server: this session is spent
            await resume.record(nil)
            throw SeafileError.conflict(serverFileID: cur)
        }
        await resume.record(nil)
        detacher?.uploadLanded(key: DetachedTransfer.key(sessionID: v.sessionID))
        guard let fid = (done?["id"] as? String).flatMap(ObjectID.init) else { throw SeafileError.corrupt("commit answered no file id") }
        let stored = done?["name"] as? String ?? name
        return UploadResult(name: stored, fileID: fid, size: source.size, keptBoth: UploadResult.isKeptBoth(stored: stored, requested: name))
    }

    /// Cancels a session (its data is removed on the server); best effort. `update`: a session made through
    /// the update link (an edit), cancelled through the same kind of link.
    func cancelUploadSession(_ repo: RepoID, dir: String, id: String, update: Bool = false) async {
        (transport as? any DetachableTransport)?.cancelDetached(key: DetachedTransfer.key(sessionID: id)) // its chunk in flight too
        guard let link = try? await link(update ? "update" : "upload", repo, dir), let url = Self.sessionURL(link) else { return }
        _ = try? await session("DELETE", url, id: id)
    }
}
