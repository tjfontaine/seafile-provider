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
        FormEncoding.body(fields)
    }
    static let formHeaders = ["Content-Type": "application/x-www-form-urlencoded"]

    /// Creates a new library via `POST /api2/repos/`. Pass `description` for an optional description
    /// and `password` to create an encrypted library.
    public func createLibrary(name: String, description: String? = nil, password: String? = nil) async throws -> RepoID {
        var fields: [(String, String)] = [("name", name)]
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            fields.append(("desc", desc))
        }
        if let passwd = password, !passwd.isEmpty {
            fields.append(("passwd", passwd))
        }
        let r = try await send("api2/repos/", method: "POST", headers: Self.formHeaders, body: form(fields), idempotent: false)
        guard let id = ((try json(r) as? [String: Any])?["repo_id"] as? String).flatMap(RepoID.init) else { throw SeafileError.corrupt("no repo id") }
        return id
    }

    /// Renames an owned library via `POST /api2/repos/<id>/?op=rename`.
    public func renameLibrary(_ repo: RepoID, name: String) async throws {
        _ = try await send("api2/repos/\(repo.value)/", method: "POST", query: [.init(name: "op", value: "rename")],
                           headers: Self.formHeaders, body: form([("repo_name", name)]), idempotent: false)
    }

    /// Deletes a whole library (it goes to the server's library trash). Only used by tests and by an
    /// explicit person action in the app.
    public func deleteLibrary(_ repo: RepoID) async throws {
        _ = try await send("api2/repos/\(repo.value)/", method: "DELETE")
    }

    public func makeDirectory(_ repo: RepoID, path: String) async throws {
        _ = try await send("api2/repos/\(repo.value)/dir/", method: "POST", query: [.init(name: "p", value: path)],
                           headers: Self.formHeaders, body: form([("operation", "mkdir")]), idempotent: false, redirectMeansDone: true)
    }

    /// `expectedID`: the fork refuses (412, preconditionFailed) unless the item has this id, inside the
    /// commit (finding 245); send it only when server-info lists conditional-ops.
    public func rename(_ repo: RepoID, path: String, to newName: String, isDirectory: Bool, expectedID: ObjectID? = nil) async throws {
        var fields = [("operation", "rename"), ("newname", newName)]
        if let expectedID { fields.append(("expected_id", expectedID.hex)) }
        _ = try await send("api2/repos/\(repo.value)/\(isDirectory ? "dir" : "file")/", method: "POST",
                           query: [.init(name: "p", value: path)], headers: Self.formHeaders,
                           body: form(fields), idempotent: false, redirectMeansDone: true)
    }

    /// Moves one file or folder to another folder (same or another library), keeping its name.
    public func move(_ repo: RepoID, path: String, toRepo: RepoID, toDir: String, expectedID: ObjectID? = nil) async throws {
        let p = path
        let parent = String(p[..<p.lastIndex(of: "/")!])
        let name = String(p[p.index(after: p.lastIndex(of: "/")!)...])
        var o: [String: Any] = [
            "src_repo_id": repo.value, "src_parent_dir": parent.isEmpty ? "/" : parent,
            "src_dirents": [name],
            "dst_repo_id": toRepo.value, "dst_parent_dir": toDir,
        ]
        if let expectedID { o["expected_ids"] = [name: expectedID.hex] } // the source is checked (245)
        let body = try JSONSerialization.data(withJSONObject: o)
        _ = try await send("api/v2.1/repos/sync-batch-move-item/", method: "POST", headers: ["Content-Type": "application/json"],
                           body: body, timeout: 600, idempotent: false)
    }

    /// Deletes to the library trash (restorable from the web UI or `restoreFromTrash`).
    public func delete(_ repo: RepoID, path: String, isDirectory: Bool, expectedID: ObjectID? = nil) async throws {
        var q = [URLQueryItem(name: "p", value: path)]
        if let expectedID { q.append(.init(name: "expected_id", value: expectedID.hex)) } // a folder: its fs id (245)
        _ = try await send("api2/repos/\(repo.value)/\(isDirectory ? "dir" : "file")/", method: "DELETE", query: q)
    }

    /// The library trash for one folder (`path`: what was deleted directly in it; the server lists one
    /// folder at a time, and hides an entry whose name is in use again).
    public func trash(_ repo: RepoID, path: String = "/") async throws -> [TrashEntry] {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/trash/", query: [.init(name: "path", value: path)])) as? [String: Any]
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
        try await send("api2/repos/\(repo.value)/thumbnail/", query: [.init(name: "p", value: path), .init(name: "size", value: String(size))],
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

    /// A fresh dirent for one path (after our own writes), or nil when nothing is there. The path is sent
    /// as given (the server matches bytes); the name matches exactly, else by NFC (a name the server
    /// spells differently). The returned dirent carries the server's own spelling of the name.
    /// `ignoringCase`: in a library set to treat names case-insensitively (the fork, finding 245), the
    /// entry that holds the name in another case counts too.
    public func dirent(_ repo: RepoID, path: String, ignoringCase: Bool = false) async throws -> Dirent? {
        let parent = String(path[..<path.lastIndex(of: "/")!])
        let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
        let list: [Dirent]
        do { list = try await listDirectory(repo, path: parent.isEmpty ? "/" : parent) } catch SeafileError.notFound { return nil }
        return list.first { $0.name.unicodeScalars.elementsEqual(name.unicodeScalars) } ?? list.first { nfc($0.name) == nfc(name) }
            ?? (ignoringCase ? list.first { NameRules.caseKey($0.name) == NameRules.caseKey(name) } : nil)
    }

    /// Whether the fork treats names in this library case-insensitively (repo info; false on stock).
    public func caseInsensitiveNames(_ repo: RepoID) async throws -> Bool {
        let o = try json(try await send("api2/repos/\(repo.value)/")) as? [String: Any]
        return (o?["case_insensitive_names"] as? Bool) ?? false
    }

    /// One folder's entries as the server spells them.
    public func listDirectory(_ repo: RepoID, path: String) async throws -> [Dirent] {
        try await listEntries(repo, path: path).map(\.dirent)
    }

    /// The same as `subtree`, one folder listing at a time: for a folder whose recursive listing is
    /// over the response limit (finding 239). Each listing is bounded on its own.
    public func subtreeByFolders(_ repo: RepoID, path: String) async throws -> [String: Dirent] {
        var out: [String: Dirent] = [:]
        var queue = [""]
        while let rel = queue.popLast() {
            try Task.checkCancellation()
            let dir = rel.isEmpty ? path : (path == "/" ? "" : path) + "/" + rel
            for d in try await listDirectory(repo, path: dir) {
                let r = rel.isEmpty ? d.name : rel + "/" + d.name
                out[r] = d
                if d.isDirectory { queue.append(r) }
            }
        }
        return out
    }

    /// Every entry below a folder, keyed by path relative to it ("a/b.txt"), from one recursive listing.
    public func subtree(_ repo: RepoID, path: String) async throws -> [String: Dirent] {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/dir/", query: [.init(name: "p", value: path), .init(name: "recursive", value: "1")])) as? [String: Any]
        let base = path == "/" ? "" : path
        var out: [String: Dirent] = [:]
        for d in o?["dirent_list"] as? [[String: Any]] ?? [] {
            guard let e = Self.webDirent(d) else { continue }
            var pd = d["parent_dir"] as? String ?? path
            if pd.hasSuffix("/") && pd != "/" { pd.removeLast() }
            guard pd == path || pd.hasPrefix(base + "/") else { continue }
            let rel = String(pd.dropFirst(base.count)).drop { $0 == "/" }
            out[rel.isEmpty ? e.name : rel + "/" + e.name] = e
        }
        return out
    }

    static func webDirent(_ d: [String: Any]) -> Dirent? {
        guard let name = d["name"] as? String, let id = (d["id"] as? String).flatMap(ObjectID.init) else { return nil }
        let isDir = (d["type"] as? String) == "dir"
        return Dirent(id: id, mode: isDir ? Dirent.directoryMode : Dirent.fileMode, mtime: (d["mtime"] as? NSNumber)?.int64Value ?? 0,
                      name: name, modifier: d["modifier_email"] as? String, size: isDir ? nil : (d["size"] as? NSNumber)?.int64Value ?? 0)
    }

    /// File ids of a file's recent versions, newest first (the library's commit history for that path).
    public func fileHistory(_ repo: RepoID, path: String, limit: Int = 20) async throws -> [ObjectID] {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/file/history/", query: [.init(name: "path", value: path), .init(name: "limit", value: String(limit))])) as? [String: Any]
        return (o?["data"] as? [[String: Any]] ?? []).compactMap { ($0["rev_file_id"] as? String).flatMap(ObjectID.init) }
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
    /// Returns the committed file id and the name the server stored (it differs from `name` when the
    /// server kept both on a clash with `replace` off).
    func commitBlocks(_ repo: RepoID, dir: String, name: String, hashed: ContentHasher.Result, replace: Bool, mtime: Date?) async throws -> (id: ObjectID, name: String?) {
        let url = try await link("upload-blks", repo, dir)
        var fields = [("parent_dir", dir), ("file_name", name), ("file_size", String(hashed.size)),
                      ("blockids", String(decoding: try JSONSerialization.data(withJSONObject: hashed.blockIDs.map(\.hex)), as: UTF8.self)),
                      ("commitonly", "1"), ("replace", replace ? "1" : "0")]
        if let mtime { fields.append(("last_modify", ISO8601DateFormatter.seafileFormat(mtime))) }
        let (body, ct) = Multipart.encode(fields: fields, file: nil)
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: "ret-json", value: "1")]
        let r = try await transport.send(HTTPRequest(method: "POST", url: c.url!, headers: ["Content-Type": ct, "User-Agent": userAgent], body: body, timeout: 600))
        guard (200..<300).contains(r.status) else {
            if r.status == 409 || r.status == 412 { throw SeafileError.conflict(serverFileID: nil) }
            throw SeafileError.server(status: r.status, body: Redact.text(String(decoding: r.body.prefix(300), as: UTF8.self)))
        }
        let o = try? JSONSerialization.jsonObject(with: r.body, options: [.fragmentsAllowed])
        if let d = o as? [String: Any], let id = (d["id"] as? String).flatMap(ObjectID.init) { return (id, d["name"] as? String) }
        if let a = o as? [[String: Any]], let id = (a.first?["id"] as? String).flatMap(ObjectID.init) { return (id, a.first?["name"] as? String) }
        throw SeafileError.corrupt("upload-blks-api answered without an id")
    }

    /// Sends the blocks of `hashed` the server lacks (several in flight).
    func pushBlocks(_ repo: RepoID, hashed: ContentHasher.Result, source: any UploadSource, maxInFlight: Int = 4,
                    crypt: SeafileCrypt? = nil, sourceRanges: [ObjectID: Range<Int64>]? = nil,
                    progress: (@Sendable (Int64) -> Void)? = nil) async throws {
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
                if let crypt, let range = sourceRanges?[id] {
                    let length = Int(range.upperBound - range.lowerBound)
                    g.addTask {
                        let cipher = try await ContentHasher.readEncryptedBlock(
                            source: source,
                            offset: range.lowerBound,
                            length: length,
                            crypt: crypt
                        )
                        try await self.putBlock(repo, id, cipher)
                        return Int64(length)
                    }
                } else {
                    let o = offsets[id]!, n = sizes[id]!
                    g.addTask {
                        try await self.putBlock(repo, id, try source.read(offset: o, count: n))
                        return Int64(n)
                    }
                }
            }
            while next < todo.count && next < maxInFlight { launch() }
            while let n = try await g.next() {
                progress?(n)
                if next < todo.count { launch() }
            }
        }
    }

    /// Uploads a file block by block: hash locally, send only the blocks the server lacks (several in
    /// flight), then commit. A re-import or a resumed upload sends nothing it already has.
    /// When `crypt` is provided (encrypted library), each 8 MiB block is encrypted client-side off the
    /// client actor before hashing/uploading; `file_size` remains the plaintext size.
    /// Creates only (`replace=0`): the server keeps both on a name clash. Updates use `upload(...)` with a
    /// version precondition (or this path on a server with the expected_file_id extension).
    public func uploadByBlocks(_ repo: RepoID, parentDir: String, name: String, source: any UploadSource,
                               mtime: Date? = nil, maxInFlight: Int = 4, replace: Bool = false,
                               crypt: SeafileCrypt? = nil,
                               progress: (@Sendable (Int64) -> Void)? = nil) async throws -> UploadResult {
        let activeCrypt = if let crypt { crypt } else { self.repoCrypt(repo) }
        let hashed: ContentHasher.Result
        var sourceRanges: [ObjectID: Range<Int64>]?
        if let activeCrypt {
            let enc = try await ContentHasher().hashEncryptedInBackground(source, crypt: activeCrypt)
            hashed = enc.hashed
            sourceRanges = enc.sourceRanges
        } else {
            try requirePlaintextRepo(repo)
            hashed = try await ContentHasher().hashInBackground(source) // not on the client actor (finding 29)
        }
        try await pushBlocks(repo, hashed: hashed, source: source, maxInFlight: maxInFlight,
                             crypt: activeCrypt, sourceRanges: sourceRanges, progress: progress)
        let dir = parentDir.hasSuffix("/") && parentDir != "/" ? String(parentDir.dropLast()) : parentDir
        let (fid, stored) = try await commitBlocks(repo, dir: dir, name: name, hashed: hashed, replace: replace, mtime: mtime)
        guard fid == hashed.fileID else { throw SeafileError.corrupt("server file id \(fid) differs from local \(hashed.fileID)") }
        // The commit answer names what the server stored. An older server without the name: look for our
        // content under our name, else under a keep-both name (never assume the requested name).
        var finalName = stored
        if finalName == nil {
            let here = try await dirent(repo, path: (dir == "/" ? "" : dir) + "/" + name)
            finalName = here?.id == fid ? here?.name : try await findName(repo, dir: dir, fileID: fid, like: name)
        }
        guard let finalName else { throw SeafileError.corrupt("committed \(name) but can't find it") }
        return UploadResult(name: finalName, fileID: fid, size: hashed.size, keptBoth: UploadResult.isKeptBoth(stored: finalName, requested: name))
    }

    /// Where a write of ours landed under another name: a file with our content whose name is a keep-both
    /// name of `like` (finding 193): the server's "name (n).ext", or ours, "name (device, date).ext" when
    /// `device` is given. A name that merely starts the same ("IMG_1 2.JPG") is someone else's file.
    func findName(_ repo: RepoID, dir: String, fileID: ObjectID, like: String, device: String? = nil) async throws -> String? {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/dir/", query: [.init(name: "p", value: dir)])) as? [String: Any]
        return (o?["dirent_list"] as? [[String: Any]])?.first {
            ($0["id"] as? String) == fileID.hex && ConflictNamer.isKeepBoth(($0["name"] as? String) ?? "", of: like, device: device)
        }?["name"] as? String
    }
}
