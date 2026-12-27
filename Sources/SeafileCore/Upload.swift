import Foundation

/// What must be true on the server for a write to go ahead. Never silently overwrite.
public enum WritePrecondition: Sendable, Equatable {
    /// Create only: if the name exists, the server keeps both ("name (1).ext") and we report it.
    case mustNotExist
    /// Update only if the server still has the version we edited (its fs object id).
    case expectFileID(ObjectID)
}

/// Bytes to upload: from memory (tests, small files) or a file read in chunks (the Mac: straight from the
/// source folder for imports, so nothing is copied first).
public protocol UploadSource: Sendable {
    var size: Int64 { get }
    func read(offset: Int64, count: Int) throws -> Data
}

public struct DataSource: UploadSource {
    public let data: Data
    public init(_ data: Data) { self.data = data }
    public var size: Int64 { Int64(data.count) }
    public func read(offset: Int64, count: Int) throws -> Data {
        let a = data.startIndex + Int(offset)
        return data[a ..< min(a + count, data.endIndex)]
    }
}

/// A file to upload, opened once: every block is read through the same descriptor with `pread` (no shared
/// offset, so reads from several tasks are safe), not an open and close per block (review finding 68).
/// The upload also reads the file it was given even if the path is replaced meanwhile.
public struct FileSource: UploadSource {
    final class Descriptor: @unchecked Sendable { // fd is only read with pread, and closed once
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }
    public let url: URL
    public let size: Int64
    let file: Descriptor
    // Set only when reopening a journaled Finder stage. Metadata detects
    // replacement; it never replaces server digest and returned-ID checks.
    var stagedBinding: String?

    func stamp() throws -> String {
        var st = stat()
        guard fstat(file.fd, &st) == 0, Int64(st.st_size) == size else {
            throw ExecutorError.resultMismatch("staged size changed")
        }
        #if canImport(Darwin)
        let m = st.st_mtimespec, c = st.st_ctimespec
        #else
        let m = st.st_mtim, c = st.st_ctim
        #endif
        return "\(st.st_dev):\(st.st_ino):\(size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec)"
    }

    func checkedDigest() throws -> String? {
        guard let stagedBinding else { return nil }
        let digest = String(stagedBinding.prefix(64))
        guard digest.utf8.count == 64, digest.allSatisfy({ $0.isHexDigit }),
              stagedBinding == digest + ":" + (try stamp()) else {
            throw ExecutorError.resultMismatch("staged file changed")
        }
        return digest
    }

    /// A file below `root` reached without following any symbolic link on the way, and only a regular file
    /// (finding 236: a folder or the file swapped for a link during an import sent whatever it pointed to).
    public init(root: URL, relativePath: String) throws {
        url = root.appendingPathComponent(relativePath)
        let parts = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: relativePath]) }
        var dir = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard dir >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        for name in parts.dropLast() {
            let next = openat(dir, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            let err = errno
            close(dir)
            guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ELOOP) }
            dir = next
        }
        let fd = openat(dir, parts.last!, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        let err = errno
        close(dir)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ELOOP) }
        file = Descriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSFilePathErrorKey: relativePath]) }
        size = Int64(st.st_size)
    }

    public init(url: URL) throws {
        self.url = url
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        file = Descriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        size = Int64(st.st_size)
    }

    public func read(offset: Int64, count: Int) throws -> Data {
        var out = Data(count: count)
        let got = try out.withUnsafeMutableBytes { try read(offset: offset, into: $0) }
        out.count = got
        return out
    }

    /// Fill caller-owned storage; EOF may leave a suffix untouched.
    func read(offset: Int64, into b: UnsafeMutableRawBufferPointer) throws -> Int {
        var got = 0
        while got < b.count {
            let n = pread(file.fd, b.baseAddress! + got, b.count - got, off_t(offset) + off_t(got))
            if n < 0 { if errno == EINTR { continue }; throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if n == 0 { break }
            got += n
        }
        return got

    }
}

public struct UploadResult: Sendable, Equatable {
    /// The name the server stored. Differs from the requested name when the server kept both.
    public var name: String
    public var fileID: ObjectID
    public var size: Int64
    public var keptBoth: Bool

    /// Kept both only when the stored name is another name, not the same one in another Unicode
    /// normalization (finding 214: an NFD name compared scalar by scalar was a conflict with itself).
    static func isKeptBoth(stored: String, requested: String) -> Bool { nfc(stored) != nfc(requested) }
}

public struct UploadOptions: Sendable {
    /// Above this size the upload goes in resumable `Content-Range` chunks. 8 MiB keeps a request body (and
    /// the chunk it is built from) small enough for the extension's memory limit (review finding 54).
    public static let maxChunkSize = 8 << 20
    public var chunkSize = UploadOptions.maxChunkSize
    /// Set once the server runs the expected_file_id fileserver extension (see docs/ARCHITECTURE.md). Until then the
    /// precondition is checked by the client just before the write, which leaves a short race window.
    public var serverEnforcesPrecondition = false
    /// Feature probe (review finding 7): send this as expected_file_id instead of the real one. The
    /// client-side check still uses the real id. A server with the extension answers 409 naming the
    /// current id (nothing written); a stock server ignores the field and performs the update.
    public var probeExpectedFileID: ObjectID?
    public var mtime: Date?
    /// Called with the bytes of each request body the server accepted (review finding 40).
    public var progress: (@Sendable (Int64) -> Void)?
    /// Test seam (finding 153): runs after the version check, before the update is posted.
    public var beforePost: (@Sendable () async throws -> Void)?
    /// Over one chunk, send through the fork's upload session (finding 245); nil: block path or chunks.
    public var session: SessionResume?
    public init() {}
}

extension SeafileClient {
    /// The fs object id of the file at `path` now, or nil when there is none. From the v2.1 file
    /// endpoint: api2's file/detail answers 500 for names outside the Basic Multilingual Plane (most
    /// emoji), on stock servers too, which made every edit of such a file fail (finding 243).
    public func fileID(_ repo: RepoID, path: String) async throws -> ObjectID? {
        do {
            let o = try json(try await send("api/v2.1/repos/\(repo.value)/file/", query: [.init(name: "p", value: path)])) as? [String: Any]
            return (o?["obj_id"] as? String).flatMap(ObjectID.init)
        } catch SeafileError.notFound { return nil }
    }

    func link(_ kind: String, _ repo: RepoID, _ dir: String) async throws -> URL {
        let r = try await send("api2/repos/\(repo.value)/\(kind)-link/", query: [.init(name: "p", value: dir)])
        guard let s = try json(r) as? String, let u = URL(string: s) else { throw SeafileError.corrupt("no \(kind) link") }
        // The server builds the link from its configured name; keep the endpoint we chose (primary or alternate).
        let base = try await endpoints.select()
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)!
        let b = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = b.scheme; c.host = b.host; c.port = b.port
        return c.url!
    }

    /// Bytes of an interrupted chunked upload the server already holds (resume from here).
    public func uploadedBytes(_ repo: RepoID, parentDir: String, name: String) async throws -> Int64 {
        let r = try await send("api/v2.1/repos/\(repo.value)/file-uploaded-bytes/",
                               query: [.init(name: "parent_dir", value: parentDir), .init(name: "file_name", value: name)])
        return ((try json(r) as? [String: Any])?["uploadedBytes"] as? NSNumber)?.int64Value ?? 0
    }

    /// Creates or updates one file through the server-built upload/update APIs (the server makes the
    /// commit; the client never builds commits itself).
    public func upload(_ repo: RepoID, parentDir: String, name: String, source: any UploadSource,
                       precondition: WritePrecondition, options: UploadOptions = .init()) async throws -> UploadResult {
        let dir = parentDir.hasSuffix("/") && parentDir != "/" ? String(parentDir.dropLast()) : parentDir
        let path = (dir == "/" ? "" : dir) + "/" + name
        // Client-side precondition check; a server with the expected_file_id extension re-checks it atomically at commit time.
        let current = try await fileID(repo, path: path)
        var fields: [(String, String)] = []
        let isUpdate: Bool
        switch precondition {
        case .mustNotExist:
            isUpdate = false
            fields = [("parent_dir", dir), ("replace", "0")]
        case .expectFileID(let expected):
            guard current == expected else { throw SeafileError.conflict(serverFileID: current) }
            isUpdate = true
            fields = [("target_file", path)]
            // Read by the expected_file_id extension (409 on mismatch); a stock server ignores unknown form fields.
            fields.append(("expected_file_id", (options.probeExpectedFileID ?? expected).hex))
        }
        if let m = options.mtime { fields.append(("last_modify", ISO8601DateFormatter.seafileFormat(m))) }
        // Encrypted libraries must never send plaintext to the server upload-api: always encrypt client-side
        // and upload through the block protocol.
        if let crypt = repoCrypt(repo) {
            try await options.beforePost?()
            return try await uploadByBlocks(repo, parentDir: dir, name: name, source: source, mtime: options.mtime,
                                            replace: isUpdate, crypt: crypt, progress: options.progress)
        }
        try requirePlaintextRepo(repo)
        let chunkSize = min(max(options.chunkSize, 1 << 20), UploadOptions.maxChunkSize)
        if let resume = options.session, source.size > Int64(chunkSize), options.probeExpectedFileID == nil {
            switch precondition {
            case .expectFileID(let expected):
                return try await uploadInSession(repo, dir: dir, name: name, source: source, expected: expected, options: options, resume: resume)
            case .mustNotExist where current == nil:
                do { return try await uploadInSession(repo, dir: dir, name: name, source: source, expected: nil, options: options, resume: resume) }
                catch UploadSessionError.nameTaken {
                    // taken meanwhile: the block path below keeps both, as an upload with replace=0 does
                }
            case .mustNotExist:
                break // the name is in use: the block path keeps both
            }
        }
        if !isUpdate && source.size > Int64(chunkSize) {
            // Never resume a create from the server's partial upload (finding 188): it is keyed by folder
            // and name only, so it may hold another export's (or another client's) bytes, and resuming
            // committed their prefix with our tail. Blocks are content-addressed: what the server already
            // has is skipped, and nothing of anyone else's partial upload is used or touched.
            try await options.beforePost?()
            return try await uploadByBlocks(repo, parentDir: dir, name: name, source: source, mtime: options.mtime,
                                            replace: false, progress: options.progress)
        }
        let url = try await link(isUpdate ? "update" : "upload", repo, dir)
        try await options.beforePost?()
        try requirePlaintextRepo(repo)
        let q = [URLQueryItem(name: "ret-json", value: "1")]

        var last: HTTPResponse
        if source.size <= Int64(chunkSize) {
            let data = try source.read(offset: 0, count: Int(source.size))
            guard data.count == source.size else { throw SeafileError.corrupt("short upload read") }
            let (body, ct) = Multipart.encode(fields: fields, fileName: name, content: data)
            var headers = ["Content-Type": ct]
            if checksumsEnabled(repo) { headers["X-Seafile-Content-SHA256"] = try FileChecksum.digest(DataSource(data)) }
            last = try await post(url, query: q, headers: headers, body: body)
            options.progress?(source.size)
        } else {
            var off: Int64 = 0 // an update always starts at the beginning; creates take the block path above
            repeat {
                let chunk = try source.read(offset: off, count: chunkSize)
                guard !chunk.isEmpty else { throw SeafileError.corrupt("short read at \(off)") }
                let end = off + Int64(chunk.count) - 1
                let (body, ct) = Multipart.encode(fields: fields, fileName: name, content: chunk)
                let disp = "attachment; filename=\"\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name)\""
                // Legacy ranges have no shared session binding; v1 rejects the digest header here.
                let headers = ["Content-Type": ct, "Content-Range": "bytes \(off)-\(end)/\(source.size)", "Content-Disposition": disp]
                last = try await post(url, query: q, headers: headers, body: body)
                off = end + 1
                options.progress?(Int64(chunk.count))
            } while off < source.size
        }
        return try await parseResult(last, requested: name, size: source.size, isUpdate: isUpdate, repo: repo, path: path)
    }

    private func post(_ url: URL, query: [URLQueryItem], headers: [String: String], body: Data) async throws -> HTTPResponse {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.percentEncodedQueryItems = (c.percentEncodedQueryItems ?? []) + FormEncoding.items(query)
        var h = headers
        h["User-Agent"] = userAgent
        // A POST that fails mid-way may still have landed: no blind retry (RetryPolicy); the caller's
        // journal re-checks the server before trying again.
        let r = try await transport.send(HTTPRequest(method: "POST", url: c.url!, headers: h, body: body, timeout: 600))
        switch r.status {
        case 200..<300: return r
        case 409, 412:
            if case .nameCollision(let existing) = SeafileClient.refusal(r) { throw SeafileError.nameCollision(existing: existing) } // 245
            throw SeafileError.conflict(serverFileID: Self.conflictFileID(r))
        case 403: throw SeafileError.forbidden
        default: throw SeafileError.server(status: r.status, body: Redact.text(String(decoding: r.body.prefix(300), as: UTF8.self)))
        }
    }

    /// The extension's 409 names the server's current file id in the X-Seafile-Current-File-Id header
    /// and at the end of the message ("...; current_file_id=<hex>"). Nil when neither is there.
    static func conflictFileID(_ r: HTTPResponse) -> ObjectID? {
        if let v = r.headers.first(where: { $0.key.lowercased() == "x-seafile-current-file-id" })?.value,
           let id = ObjectID(v.trimmingCharacters(in: .whitespaces)) { return id }
        let text = String(decoding: r.body.prefix(1024), as: UTF8.self)
        guard let range = text.range(of: "current_file_id=") else { return nil }
        return ObjectID(String(text[range.upperBound...].prefix(40)))
    }

    private func parseResult(_ r: HTTPResponse, requested: String, size: Int64, isUpdate: Bool, repo: RepoID, path: String) async throws -> UploadResult {
        // update-api answers with the bare new file id (not JSON); upload-api with a JSON list
        let text = String(decoding: r.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if isUpdate, let id = ObjectID(text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))) {
            return UploadResult(name: requested, fileID: id, size: size, keptBoth: false)
        }
        let body = try? JSONSerialization.jsonObject(with: r.body, options: [.fragmentsAllowed])
        if let a = body as? [[String: Any]], let o = a.first, let n = o["name"] as? String,
           let id = (o["id"] as? String).flatMap(ObjectID.init) {
            return UploadResult(name: n, fileID: id, size: (o["size"] as? NSNumber)?.int64Value ?? size, keptBoth: n != requested)
        }
        // Fall back to asking the server what is there now.
        guard let id = try await fileID(repo, path: path) else { throw SeafileError.corrupt("upload answered without a file id") }
        return UploadResult(name: requested, fileID: id, size: size, keptBoth: false)
    }
}

enum Multipart {
    static func encode(fields: [(String, String)], fileName: String, content: Data) -> (Data, String) {
        encode(fields: fields, file: (fileName, content))
    }

    static func encode(fields: [(String, String)], file: (String, Data)?) -> (Data, String) {
        let b = "SeafileCore-" + UUID().uuidString
        var d = Data()
        func s(_ x: String) { d.append(contentsOf: Array(x.utf8)) }
        for (k, v) in fields { s("--\(b)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n") }
        if let (fileName, content) = file {
            // a quoted-string: backslash and quote escaped (finding 242: "%22" was stored literally)
            let safe = fileName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            s("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: application/octet-stream\r\n\r\n")
            d.append(content)
            s("\r\n")
        }
        s("--\(b)--\r\n")
        return (d, "multipart/form-data; boundary=\(b)")
    }
}
