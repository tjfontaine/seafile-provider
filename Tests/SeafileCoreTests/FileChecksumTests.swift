import Foundation
import Testing
@testable import SeafileCore

import Synchronization

private final class MeteredShoot: UploadSource {
    let size: Int64 = (8 << 20) + 37
    let bytes = Mutex<Int>(0)
    func read(offset: Int64, count: Int) throws -> Data {
        let n = min(count, Int(size - offset))
        bytes.withLock { $0 += n }
        return Data(repeating: 7, count: n)
    }
}

@Suite struct FileChecksumTests {
    @Test func oneStagedPass() async throws {
        let src = MeteredShoot()
        let (id, sha) = try await FileChecksum.staged(src)
        #expect(src.bytes.withLock { $0 } == Int(src.size))
        let reference = DataSource(Data(repeating: 7, count: Int(src.size)))
        let want = try ContentHasher().hash(reference).fileID
        #expect(id == want)
        let digest = try FileChecksum.digest(reference)
        #expect(sha == digest)
    }

    @Test func changedStageCannotStartSession() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        let original = try FileSource(url: url)
        let (id, digest) = try await FileChecksum.staged(original)
        let store = try StateStore(path: nil)
        var op = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/file",
                              stagedFile: url.path, expectedFileID: id)
        op.stagedBinding = digest + ":" + (try original.stamp())
        #expect(digest == Self.abc)
        try await store.journalInsert(op)
        let saved = try #require(try await store.journalEntry(op.opID))
        let executor = OperationExecutor(client: Self.client(FakeTransport { _ in throw Down() }),
                                         namer: ConflictNamer(deviceName: "test"))
        _ = try executor.source(saved)
        try Data("abd".utf8).write(to: url, options: .atomic)
        #expect(throws: ExecutorError.self) { _ = try executor.source(saved) }
    }

    @Test func changedDuringPUTCannotCommit() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let size = (1 << 20) + 1
        try Data(count: size).write(to: url)
        var src = try FileSource(url: url)
        src.stagedBinding = Self.large + ":" + (try src.stamp())
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            switch r.url.lastPathComponent {
            case "server-info": return Self.ok(["features": ["file-sha256-v1", "upload-sessions"]])
            case "file": return HTTPResponse(status: 404)
            case "upload-link": return Self.ok("https://seafile.example.org/seafhttp/upload-api/tok")
            case "commit": return Self.ok(["id": Self.fid])
            case "tok":
                if r.method == "POST" {
                    let json = try JSONSerialization.jsonObject(with: r.body!) as? [String: Any]
                    #expect(json?["sha256"] as? String == Self.large)
                    #expect(json?["replace"] as? Bool == false)
                }
                let off = r.method == "PUT" ? Int(r.headers["Upload-Offset"]!)! + r.body!.count : 0
                if off == size { try Data([1]).write(to: url) }
                return Self.ok(["session_id": "new", "size": size, "offset": off])
            default: throw Down()
            }
        }
        let c = Self.client(t)
        _ = try await c.serverInfo()
        var options = UploadOptions(); options.chunkSize = 1 << 20
        options.session = SessionResume(sessionID: nil) { _ in }
        do {
            _ = try await c.upload(repo, parentDir: "/", name: "file", source: src, precondition: .mustNotExist, options: options)
            Issue.record("committed changed stage")
        } catch ExecutorError.resultMismatch { }
        #expect(!t.requests.contains { $0.url.lastPathComponent == "commit" })
    }

    static let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    static let fid = String(repeating: "a", count: 40)
    static func client(_ t: FakeTransport) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "test", retry: fast)
    }
    static func ok(_ value: Any) -> HTTPResponse { LargeUploadTests.FakeSeafile.ok(value) }

    @Test(arguments: [true, false]) func multipart(capable: Bool) async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            switch r.url.lastPathComponent {
            case "server-info": return Self.ok(["features": capable ? ["file-sha256-v1"] : []])
            case "file": return Self.ok(["obj_id": Self.fid])
            case "upload-link": return Self.ok("https://seafile.example.org/seafhttp/upload-api/tok")
            case "update-link": return Self.ok("https://seafile.example.org/seafhttp/update-api/tok")
            case "tok": return Self.ok([["id": Self.fid, "name": "file"]])
            default: throw Down()
            }
        }
        let c = Self.client(t)
        _ = try await c.serverInfo()
        for condition in [WritePrecondition.mustNotExist, .expectFileID(ObjectID(Self.fid)!)] {
            _ = try await c.upload(repo, parentDir: "/", name: "file", source: DataSource(Data("abc".utf8)), precondition: condition)
            #expect(t.requests.last?.headers["X-Seafile-Content-SHA256"] == (capable ? Self.abc : nil))
        }
        var options = UploadOptions(); options.chunkSize = 1 << 20
        _ = try await c.upload(repo, parentDir: "/", name: "file", source: DataSource(Data(count: (1 << 20) + 1)),
                               precondition: .expectFileID(ObjectID(Self.fid)!), options: options)
        let parts = t.requests.filter { $0.headers["Content-Range"] != nil }
        #expect(parts.count == 2)
        #expect(parts.allSatisfy { $0.headers["X-Seafile-Content-SHA256"] == nil })
    }

    static let large = "2cb74edba754a81d121c9db6833704a8e7d417e5b13d1a19f4a52f007d644264"
    @Test(arguments: [nil, abc, large] as [String?]) func sessionBinding(saved: String?) async throws {
        let size = (1 << 20) + 1
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            switch r.url.lastPathComponent {
            case "server-info": return Self.ok(["features": ["file-sha256-v1", "upload-sessions"]])
            case "file": return HTTPResponse(status: 404)
            case "upload-link": return Self.ok("https://seafile.example.org/seafhttp/upload-api/tok")
            case "commit": return Self.ok(["id": Self.fid])
            case "tok":
                if r.method == "DELETE" { return HTTPResponse(status: 204) }
                let old = r.headers[SeafileClient.sessionHeader] == "old"
                let off = r.method == "PUT" ? Int(r.headers["Upload-Offset"]!)! + r.body!.count : (old ? 1 : 0)
                return Self.ok(["session_id": old ? "old" : "new", "size": size, "offset": off])
            default: throw Down()
            }
        }
        let c = Self.client(t)
        _ = try await c.serverInfo()
        var options = UploadOptions(); options.chunkSize = 1 << 20
        let store = try StateStore(path: nil)
        let op = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/file")
        try await store.journalInsert(op)
        try await store.setUploadSession(op.opID, "old", sha256: saved)
        let entry = try #require(try await store.journalEntry(op.opID))
        options.session = SessionResume(entry: entry) { id, digest in
            if id != nil { #expect(digest == Self.large) }
            try? await store.setUploadSession(op.opID, id, sha256: digest)
        }
        _ = try await c.upload(repo, parentDir: "/", name: "file", source: DataSource(Data(count: size)), precondition: .mustNotExist, options: options)
        #expect(try await store.journalEntry(op.opID)?.sessionSHA256 == nil)
        if saved == Self.large {
            #expect(!t.requests.contains { $0.method == "DELETE" })
            #expect(t.requests.first { $0.method == "PUT" }?.headers["Upload-Offset"] == "1")
            return
        }
        #expect(t.requests.contains { $0.method == "DELETE" })
        #expect(t.requests.first { $0.method == "PUT" }?.headers["Upload-Offset"] == "0")
        let create = try #require(t.requests.first { $0.method == "POST" && $0.url.lastPathComponent == "tok" })
        let json = try JSONSerialization.jsonObject(with: create.body!) as? [String: Any]
        #expect(json?["sha256"] as? String == Self.large)
    }

    struct Download: HTTPTransport {
        let server = PauseAndSpaceTests.Downloads(blocks: 1)
        let stale: Bool
        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            switch r.url.lastPathComponent {
            case "server-info": return FileChecksumTests.ok(["features": ["file-sha256-v1"]])
            case "file-sha256":
                #expect(r.method == "POST")
                #expect(r.headers["Seafile-Repo-Token"] == "synctok")
                #expect(r.headers["Authorization"] == nil)
                #expect(r.url.rawPath == "/seafhttp/repo/\(repo.value)/file-sha256/")
                let body = try JSONDecoder().decode([String: [String]].self, from: r.body!)
                #expect(body == ["paths": ["/file"]])
                let row: [String: Any] = ["path": "/file", "file_id": stale ? FileChecksumTests.fid : server.fileID.hex,
                                          "size": server.file.size, "sha256": FileChecksumTests.abc]
                return FileChecksumTests.ok(["files": [row]])
            default: return try await server.send(r)
            }
        }
    }

    @Test(arguments: [true, false]) func wholeDownload(stale: Bool) async throws {
        let t = Download(stale: stale)
        let rec = ItemRecord(id: .mint(), repo: repo, parent: .library(repo), path: "/file",
                             entry: DirentSnapshot(Dirent(id: t.server.fileID, mode: Dirent.fileMode, mtime: 1, name: "file", size: t.server.file.size)), dirty: false)
        let e = try await LifecycleFixTests.engine(t, records: [rec])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        if stale {
            _ = try await e.fetchContents(rec.id, to: url)
            #expect(try Data(contentsOf: url) == t.server.contents)
        } else {
            await #expect(throws: SeafileError.corrupt("file checksum mismatch")) { _ = try await e.fetchContents(rec.id, to: url) }
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func batchesAndFilters() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) ?? ClientBehaviourTests.syncToken(r) { return p }
            if r.url.lastPathComponent == "server-info" { return Self.ok(["features": ["file-sha256-v1"]]) }
            let batch = try JSONDecoder().decode([String: [String]].self, from: r.body!)["paths"]!
            #expect(batch.count <= 100)
            let rows = batch.filter { $0 != "/0" }.map { p -> [String: Any] in
                ["path": p, "file_id": Self.fid, "size": 3, "sha256": p == "/1" ? String(repeating: "z", count: 64) : Self.abc]
            }
            return Self.ok(["files": rows])
        }
        let c = Self.client(t)
        let wanted = Dictionary(uniqueKeysWithValues: (0...100).map { ("/\($0)", ObjectID(Self.fid)!) })
        #expect(try await c.fileSHA256(repo, expected: wanted).isEmpty)
        _ = try await c.serverInfo()
        let got = try await c.fileSHA256(repo, expected: wanted)
        #expect(got.count == 99 && got["/0"] == nil && got["/1"] == nil)
        #expect(t.requests.filter { $0.method == "POST" }.count == 2)
    }

    @Test func lockedLibraryNeverPostsPlaintext() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            switch r.url.lastPathComponent {
            case "server-info": return Self.ok(["features": ["file-sha256-v1"]])
            case "repos": return Self.ok([["id": repo.value, "encrypted": true]])
            case "file": return HTTPResponse(status: 404)
            case "upload-link": return Self.ok("https://seafile.example.org/seafhttp/upload-api/tok")
            default: return HTTPResponse(status: 400)
            }
        }
        let c = Self.client(t)
        _ = try await c.serverInfo(); _ = try await c.libraries()
        #expect(try await c.fileSHA256(repo, expected: ["/file": ObjectID(Self.fid)!]).isEmpty)
        await #expect(throws: EngineError.encryptedLibrary) {
            _ = try await c.upload(repo, parentDir: "/", name: "file", source: DataSource(Data("abc".utf8)), precondition: .mustNotExist)
        }
        #expect(!t.requests.contains { $0.method == "POST" })
    }

    @Test func padding() throws {
        #expect(try FileChecksum.digest(DataSource(Data())) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(try FileChecksum.digest(DataSource(Data(count: 56))) == "d4817aa5497628e7c77e6b606107042bbba3130888c5f47a375e6179be789fbb")
    }
}
