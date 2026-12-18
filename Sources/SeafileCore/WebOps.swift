import Foundation

public struct TrashEntry: Sendable, Equatable {
    public var parentDir: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64
    public var commitID: ObjectID?
    public var objectID: ObjectID?
    public var deletedTime: String
}

public struct SearchHit: Sendable, Equatable {
    public var repo: RepoID
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var mtime: Int64
}

/// Namespace operations through the web API: the server makes the commit, deletes go to the library
/// trash (ARCHITECTURE.md, D4), moves keep history.
extension SeafileClient {
    func form(_ fields: [(String, String)]) -> Data {
        var c = URLComponents(); c.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        return Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    }
    static let formHeaders = ["Content-Type": "application/x-www-form-urlencoded"]

    public func createLibrary(name: String) async throws -> RepoID {
        let r = try await send("api2/repos/", method: "POST", headers: Self.formHeaders, body: form([("name", name)]), idempotent: false)
        guard let id = ((try json(r) as? [String: Any])?["repo_id"] as? String).flatMap(RepoID.init) else { throw SeafileError.corrupt("no repo id") }
        return id
    }

    /// Deletes a whole library (it goes to the server's library trash). Only used by tests and by an
    /// explicit person action in the app.
    public func deleteLibrary(_ repo: RepoID) async throws {
        _ = try await send("api2/repos/\(repo.value)/", method: "DELETE")
    }

    public func makeDirectory(_ repo: RepoID, path: String) async throws {
        _ = try await send("api2/repos/\(repo.value)/dir/", method: "POST", query: [.init(name: "p", value: nfc(path))],
                           headers: Self.formHeaders, body: form([("operation", "mkdir")]), idempotent: false)
    }

    public func rename(_ repo: RepoID, path: String, to newName: String, isDirectory: Bool) async throws {
        _ = try await send("api2/repos/\(repo.value)/\(isDirectory ? "dir" : "file")/", method: "POST",
                           query: [.init(name: "p", value: nfc(path))], headers: Self.formHeaders,
                           body: form([("operation", "rename"), ("newname", nfc(newName))]), idempotent: false)
    }

    /// Moves one file or folder to another folder (same or another library), keeping its name.
    public func move(_ repo: RepoID, path: String, toRepo: RepoID, toDir: String) async throws {
        let p = nfc(path)
        let parent = String(p[..<p.lastIndex(of: "/")!])
        let body = try JSONSerialization.data(withJSONObject: [
            "src_repo_id": repo.value, "src_parent_dir": parent.isEmpty ? "/" : parent,
            "src_dirents": [String(p[p.index(after: p.lastIndex(of: "/")!)...])],
            "dst_repo_id": toRepo.value, "dst_parent_dir": nfc(toDir),
        ])
        _ = try await send("api/v2.1/repos/sync-batch-move-item/", method: "POST", headers: ["Content-Type": "application/json"],
                           body: body, timeout: 600, idempotent: false)
    }

    /// Deletes to the library trash (restorable from the web UI or `restoreFromTrash`).
    public func delete(_ repo: RepoID, path: String, isDirectory: Bool) async throws {
        _ = try await send("api2/repos/\(repo.value)/\(isDirectory ? "dir" : "file")/", method: "DELETE",
                           query: [.init(name: "p", value: nfc(path))])
    }

    public func trash(_ repo: RepoID) async throws -> [TrashEntry] {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/trash/")) as? [String: Any]
        return (o?["data"] as? [[String: Any]] ?? []).map { d in
            TrashEntry(parentDir: d["parent_dir"] as? String ?? "/", name: d["obj_name"] as? String ?? "",
                       isDirectory: d["is_dir"] as? Bool ?? false, size: (d["size"] as? NSNumber)?.int64Value ?? 0,
                       commitID: (d["commit_id"] as? String).flatMap(ObjectID.init), objectID: (d["obj_id"] as? String).flatMap(ObjectID.init),
                       deletedTime: d["deleted_time"] as? String ?? "")
        }
    }

    /// Puts a deleted file or folder back from the library trash.
    public func restoreFromTrash(_ repo: RepoID, _ e: TrashEntry) async throws {
        guard let commit = e.commitID else { throw SeafileError.notFound }
        let path = (e.parentDir.hasSuffix("/") ? e.parentDir : e.parentDir + "/") + e.name
        _ = try await send("api2/repos/\(repo.value)/\(e.isDirectory ? "dir" : "file")/revert/", method: "PUT",
                           headers: Self.formHeaders, body: form([("p", path), ("commit_id", commit.hex)]))
    }

    /// Server-side thumbnail (images, HEIC on server 13; video only with the server's video option).
    public func thumbnail(_ repo: RepoID, path: String, size: Int) async throws -> Data {
        try await send("api2/repos/\(repo.value)/thumbnail/", query: [.init(name: "p", value: nfc(path)), .init(name: "size", value: String(size))],
                       timeout: 30).body
    }

    /// File-name search inside one library (Seafile CE has no full-text search without extra services).
    public func searchNames(_ repo: RepoID, query: String) async throws -> [SearchHit] {
        let o = try json(try await send("api/v2.1/search-file/", query: [.init(name: "repo_id", value: repo.value), .init(name: "q", value: query)])) as? [String: Any]
        return (o?["data"] as? [[String: Any]] ?? []).compactMap { d in
            guard let p = d["path"] as? String else { return nil }
            return SearchHit(repo: repo, path: p, isDirectory: (d["type"] as? String) == "dir" || p.hasSuffix("/"),
                             size: (d["size"] as? NSNumber)?.int64Value ?? 0, mtime: (d["mtime"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// A fresh dirent for one path (after our own writes), or nil when nothing is there.
    public func dirent(_ repo: RepoID, path: String) async throws -> Dirent? {
        let p = nfc(path)
        let parent = String(p[..<p.lastIndex(of: "/")!])
        let name = String(p[p.index(after: p.lastIndex(of: "/")!)...])
        let o: [String: Any]?
        do {
            o = try json(try await send("api/v2.1/repos/\(repo.value)/dir/", query: [.init(name: "p", value: parent.isEmpty ? "/" : parent)])) as? [String: Any]
        } catch SeafileError.notFound { return nil }
        guard let d = (o?["dirent_list"] as? [[String: Any]])?.first(where: { ($0["name"] as? String).map(nfc) == name }),
              let id = (d["id"] as? String).flatMap(ObjectID.init) else { return nil }
        let isDir = (d["type"] as? String) == "dir"
        return Dirent(id: id, mode: isDir ? Dirent.directoryMode : Dirent.fileMode, mtime: (d["mtime"] as? NSNumber)?.int64Value ?? 0,
                      name: name, modifier: d["modifier_email"] as? String, size: isDir ? nil : (d["size"] as? NSNumber)?.int64Value ?? 0)
    }

    // MARK: block-level upload (dedup + resume without re-sending)

    /// Blocks among `ids` the server does not have yet.
    public func missingBlocks(_ repo: RepoID, _ ids: [ObjectID]) async throws -> Set<ObjectID> {
        var out = Set<ObjectID>()
        for chunk in stride(from: 0, to: ids.count, by: 1000).map({ Array(ids[$0..<min($0 + 1000, ids.count)]) }) {
            let body = try JSONSerialization.data(withJSONObject: chunk.map(\.hex))
            let a = try json(try await send("seafhttp/repo/\(repo.value)/check-blocks/", method: "POST", auth: .sync(repo), body: body, idempotent: true)) as? [String] ?? []
            out.formUnion(a.compactMap(ObjectID.init))
        }
        return out
    }

    public func putBlock(_ repo: RepoID, _ id: ObjectID, _ data: Data) async throws {
        guard SHA1.objectID(data) == id else { throw SeafileError.corrupt("block bytes do not match \(id)") }
        _ = try await send("seafhttp/repo/\(repo.value)/block/\(id.hex)", method: "PUT", auth: .sync(repo), body: data, timeout: 300)
    }

    /// Commits a file from blocks already on the server (`upload-blks-api`, `commitonly`).
    func commitBlocks(_ repo: RepoID, dir: String, name: String, hashed: ContentHasher.Result, replace: Bool, mtime: Date?) async throws -> ObjectID {
        let url = try await link("upload-blks", repo, dir)
        var fields = [("parent_dir", dir), ("file_name", name), ("file_size", String(hashed.size)),
                      ("blockids", String(decoding: try JSONSerialization.data(withJSONObject: hashed.blockIDs.map(\.hex)), as: UTF8.self)),
                      ("commitonly", "1"), ("replace", replace ? "1" : "0")]
        if let mtime { fields.append(("last_modify", ISO8601DateFormatter().string(from: mtime))) }
        let (body, ct) = Multipart.encode(fields: fields, file: nil)
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: "ret-json", value: "1")]
        let r = try await transport.send(HTTPRequest(method: "POST", url: c.url!, headers: ["Content-Type": ct, "User-Agent": userAgent], body: body, timeout: 600))
        guard (200..<300).contains(r.status) else {
            if r.status == 409 || r.status == 412 { throw SeafileError.conflict(serverFileID: nil) }
            throw SeafileError.server(status: r.status, body: String(decoding: r.body.prefix(300), as: UTF8.self))
        }
        let o = try? JSONSerialization.jsonObject(with: r.body, options: [.fragmentsAllowed])
        if let d = o as? [String: Any], let id = (d["id"] as? String).flatMap(ObjectID.init) { return id }
        if let a = o as? [[String: Any]], let id = (a.first?["id"] as? String).flatMap(ObjectID.init) { return id }
        throw SeafileError.corrupt("upload-blks-api answered without an id")
    }

    /// Uploads a file block by block: hash locally, send only the blocks the server lacks (several in
    /// flight), then commit. A re-import or a resumed upload sends nothing it already has.
    /// Creates only (`replace=0`): the server keeps both on a name clash. Updates use `upload(...)` with a
    /// version precondition (or this path on a server with the expected_file_id extension).
    public func uploadByBlocks(_ repo: RepoID, parentDir: String, name: String, source: any UploadSource,
                               mtime: Date? = nil, maxInFlight: Int = 4,
                               progress: (@Sendable (Int64) -> Void)? = nil) async throws -> UploadResult {
        let hashed = try ContentHasher().hash(source)
        let missing = try await missingBlocks(repo, hashed.blockIDs)
        var offsets: [ObjectID: Int64] = [:]
        var off: Int64 = 0
        for (i, id) in hashed.blockIDs.enumerated() { if offsets[id] == nil { offsets[id] = off }; off += Int64(hashed.blockSizes[i]) }
        let todo = hashed.blockIDs.filter { missing.contains($0) }.reduce(into: [ObjectID]()) { if !$0.contains($1) { $0.append($1) } }
        let sizes = Dictionary(zip(hashed.blockIDs, hashed.blockSizes), uniquingKeysWith: { a, _ in a })
        try await withThrowingTaskGroup(of: Int64.self) { g in
            var next = 0
            func launch() {
                let id = todo[next]; next += 1
                let o = offsets[id]!, n = sizes[id]!
                g.addTask {
                    try await self.putBlock(repo, id, try source.read(offset: o, count: n))
                    return Int64(n)
                }
            }
            while next < todo.count && next < maxInFlight { launch() }
            while let n = try await g.next() {
                progress?(n)
                if next < todo.count { launch() }
            }
        }
        let dir = parentDir.hasSuffix("/") && parentDir != "/" ? String(parentDir.dropLast()) : parentDir
        let fid = try await commitBlocks(repo, dir: dir, name: nfc(name), hashed: hashed, replace: false, mtime: mtime)
        guard fid == hashed.fileID else { throw SeafileError.corrupt("server file id \(fid) differs from local \(hashed.fileID)") }
        let stored = try await dirent(repo, path: (dir == "/" ? "" : dir) + "/" + nfc(name))
        let keptBoth = stored?.id != fid
        var finalName = nfc(name)
        if keptBoth, let s = try await findName(repo, dir: dir, fileID: fid, like: nfc(name)) { finalName = s }
        return UploadResult(name: finalName, fileID: fid, size: hashed.size, keptBoth: keptBoth)
    }

    func findName(_ repo: RepoID, dir: String, fileID: ObjectID, like: String) async throws -> String? {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/dir/", query: [.init(name: "p", value: dir)])) as? [String: Any]
        let (base, _) = ConflictNamer.split(like)
        return (o?["dirent_list"] as? [[String: Any]])?.first { ($0["id"] as? String) == fileID.hex && (($0["name"] as? String) ?? "").hasPrefix(base) }?["name"] as? String
    }
}
