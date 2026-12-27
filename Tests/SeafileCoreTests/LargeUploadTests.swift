import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Large uploads and cancellation (ARCHITECTURE.md; a trial Mac on macOS 27.4, 2026-12-20): while a
/// createItem stayed open for a 1 GB upload the system fetched nothing new in the domain, and an `rm` of
/// the file left the upload sending for minutes. A large file is now answered as soon as it is journalled,
/// shown as not yet uploaded and sent in the background; a delete of it, or a cancel before the answer,
/// stops the transfer, drops the upload session and closes the entry, and nothing is committed later.
///
/// Against `FakeSeafile`: just enough of the fork's web API and upload sessions for these writes.
@Suite(.serialized, .timeLimit(.minutes(2))) struct LargeUploadTests {
    static let lib = Library(id: repo, name: "Lib", type: "repo", permission: "rw", encrypted: false, headCommitID: nil, version: 1)

    /// The server side: files at the library's top level, upload sessions, and a gate that holds PUTs.
    final class FakeSeafile: HTTPTransport, @unchecked Sendable {
        struct Session { var dir: String; var name: String; var size: Int64; var data = Data(); var expected: String?; var token: String }
        struct State {
            var files: [String: (id: ObjectID, size: Int64)] = [:]
            var sessions: [String: Session] = [:]
            var checksums = false
            var postedDigest: String?
            /// PUTs at or past this offset wait (nil: none wait)
            var holdFrom: Int?
            var putsStarted = 0, putsCancelled = 0, putBytes = 0, commits = 0
            /// The next this many PUTs fail: a server error, or (unreachable) no answer
            var failPuts = 0, failUnreachable = false
            /// Larger PUT bodies are refused with 413 chunk_too_large (the server's upload_session_max_chunk)
            var maxChunk: Int?
            /// The next this many DELETEs get no answer (a launch ended, a connection cut)
            var failDeletes = 0
            /// Sessions with a PUT under way: the server runs a DELETE under the same lock, after it
            var putting: Set<String> = []
            var deleted: [(id: String, token: String)] = []
            var unhandled: [String] = []
        }
        let state = Mutex(State())
        func with<T>(_ f: (inout State) -> T) -> T { state.withLock { f(&$0) } }

        static func ok(_ o: Any) -> HTTPResponse { HTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: o, options: [.fragmentsAllowed])) }
        static func query(_ r: HTTPRequest, _ n: String) -> String? {
            URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == n }?.value
        }
        static func view(_ id: String, _ s: Session) -> [String: Any] { ["session_id": id, "offset": s.data.count, "size": s.size, "state": "open"] }

        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            if let p = pong(r) { return p }
            let path = r.url.rawPath
            if path.hasSuffix("/api2/server-info/") { return Self.ok(["version": "13.0.32", "features": ["seafile-basic", "upload-sessions"] + (with { $0.checksums } ? ["file-sha256-v1"] : [])]) }
            if path.hasSuffix("/api2/repos/") {
                return Self.ok([["id": repo.value, "name": "Lib", "type": "repo", "permission": "rw", "encrypted": false,
                                 "head_commit_id": String(repeating: "a", count: 40), "version": 1, "mtime": 1]])
            }
            if path.hasSuffix("/api/v2.1/repos/\(repo.value)/dir/") {
                guard Self.query(r, "p") == "/" else { return HTTPResponse(status: 404) }
                let list = with { $0.files.map { ["type": "file", "name": String($0.key.dropFirst()), "id": $0.value.id.hex, "mtime": 1, "size": $0.value.size] as [String: Any] } }
                return Self.ok(["dirent_list": list])
            }
            if path.hasSuffix("/api/v2.1/repos/\(repo.value)/file/") {
                guard let p = Self.query(r, "p"), let f = with({ $0.files[p] }) else { return HTTPResponse(status: 404) }
                return Self.ok(["obj_id": f.id.hex])
            }
            if path.hasSuffix("/upload-link/") { return Self.ok("https://seafile.example.org/seafhttp/upload-api/tok-up") }
            if path.hasSuffix("/update-link/") { return Self.ok("https://seafile.example.org/seafhttp/update-api/tok-upd") }
            if path.contains("/seafhttp/upload-session/") { return try await session(r) }
            // the library sync a first listing starts: not served, so the map keeps what the writes made
            if path.hasSuffix("/download-info/") { return HTTPResponse(status: 404) }
            with { $0.unhandled.append("\(r.method) \(path)") }
            return HTTPResponse(status: 404)
        }

        func session(_ r: HTTPRequest) async throws -> HTTPResponse {
            let token = r.url.path.split(separator: "/").map(String.init).first { $0.hasPrefix("tok-") } ?? ""
            let sid = r.headers[SeafileClient.sessionHeader]
            switch r.method {
            case "POST" where r.url.path.hasSuffix("/commit"):
                guard let sid, let s = with({ $0.sessions[sid] }), s.data.count == s.size else { return HTTPResponse(status: 404) }
                let id = try ContentHasher().hash(DataSource(s.data)).fileID
                let path = (s.dir == "/" ? "" : s.dir) + "/" + s.name
                return with {
                    if let x = s.expected, $0.files[path]?.id.hex != x {
                        return HTTPResponse(status: 409, body: Data(#"{"error_code":"file_changed"}"#.utf8))
                    }
                    $0.files[path] = (id, s.size); $0.sessions[sid] = nil; $0.commits += 1
                    return Self.ok(["id": id.hex, "name": s.name])
                }
            case "POST":
                let o = (try JSONSerialization.jsonObject(with: r.body ?? Data())) as? [String: Any] ?? [:]
                let id = UUID().uuidString.lowercased()
                let s = Session(dir: o["parent_dir"] as? String ?? "/", name: o["file_name"] as? String ?? "", size: (o["size"] as? NSNumber)?.int64Value ?? 0,
                                expected: o["expected_file_id"] as? String, token: token)
                with { $0.sessions[id] = s; $0.postedDigest = o["sha256"] as? String }
                return Self.ok(Self.view(id, s))
            case "GET":
                guard let sid, let s = with({ $0.sessions[sid] }) else { return HTTPResponse(status: 404) }
                return Self.ok(Self.view(sid, s))
            case "PUT":
                guard let sid, with({ $0.sessions[sid] }) != nil else { return HTTPResponse(status: 404) }
                let off = Int(r.headers["Upload-Offset"] ?? "0") ?? 0, body = r.body ?? Data()
                if let m = with({ $0.maxChunk }), body.count > m { // refused before any byte is read
                    return HTTPResponse(status: 413, body: Data(#"{"error_code":"chunk_too_large"}"#.utf8))
                }
                with { $0.putsStarted += 1; $0.putting.insert(sid) }
                defer { with { _ = $0.putting.remove(sid) } }
                do {
                    while with({ $0.holdFrom.map { off >= $0 } ?? false }) { try await Task.sleep(for: .milliseconds(10)) } // cancellable, as a real PUT is
                } catch { with { $0.putsCancelled += 1 }; throw error }
                if let unreachable = with({ st -> Bool? in guard st.failPuts > 0 else { return nil }; st.failPuts -= 1; return st.failUnreachable }) {
                    if unreachable { throw SeafileError.unreachable(["seafile.example.org"]) }
                    return HTTPResponse(status: 500, body: Data("simulated".utf8))
                }
                return with { st in
                    guard var s = st.sessions[sid] else { return HTTPResponse(status: 404) }
                    guard off == s.data.count else { return HTTPResponse(status: 409) }
                    s.data.append(body); st.sessions[sid] = s; st.putBytes += body.count
                    return Self.ok(Self.view(sid, s))
                }
            case "DELETE":
                while with({ st in sid.map { st.putting.contains($0) } ?? false }) { try await Task.sleep(for: .milliseconds(5)) }
                if with({ st -> Bool in guard st.failDeletes > 0 else { return false }; st.failDeletes -= 1; return true }) {
                    throw SeafileError.unreachable(["seafile.example.org"])
                }
                guard let sid, with({ $0.sessions[sid] }) != nil else { return HTTPResponse(status: 404) }
                with { $0.deleted.append((sid, token)); $0.sessions[sid] = nil }
                return HTTPResponse(status: 200)
            default: return HTTPResponse(status: 405)
            }
        }
    }

    struct Env {
        let server: FakeSeafile, engine: SyncEngine, dir: URL, storePath: String
        func stage(_ data: Data, mtime: Date? = nil) throws -> String {
            let u = dir.appendingPathComponent("staged-\(UUID().uuidString)")
            try data.write(to: u)
            if let mtime { try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: u.path) }
            return u.path
        }
        func entries() async throws -> [JournalEntry] { try await engine.store.journal(states: JournalEntry.State.allCases) }
        func waitFor(_ what: String, _ cond: @Sendable () async throws -> Bool) async throws {
            for _ in 0..<1000 { if try await cond() { return }; try await Task.sleep(for: .milliseconds(10)) }
            Issue.record("timed out waiting for \(what)")
        }
    }

    static func newEngine(_ server: FakeSeafile, storePath: String, records: [ItemRecord] = []) async throws -> SyncEngine {
        let s = try StateStore(path: storePath)
        try await s.saveLibraries([lib])
        if !records.isEmpty { try await s.save(upserts: records, deletes: []) }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: server), transport: server, accountToken: "x", retry: fast)
        return try await SyncEngine(client: c, store: s, deviceName: "Test Mac")
    }

    static func withEnv(threshold: Int64? = 4 << 20, records: [ItemRecord] = [], files: [String: (ObjectID, Int64)] = [:],
                        _ body: (Env) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("large-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = FakeSeafile()
        server.with { for (p, f) in files { $0.files[p] = (f.0, f.1) } }
        let path = dir.appendingPathComponent("state.db").path
        let e = try await newEngine(server, storePath: path, records: records)
        if let threshold { await e.setBackgroundThreshold(threshold) }
        do { try await body(Env(server: server, engine: e, dir: dir, storePath: path)) } catch {
            Issue.record("requests this fake does not serve: \(server.with { $0.unhandled })")
            throw error
        }
        #expect(server.with { $0.unhandled }.isEmpty, "\(server.with { $0.unhandled })")
    }

    /// 10 MiB: two session PUTs (8 MiB and 2 MiB), over the lowered 4 MiB threshold.
    static let big = Data((0..<(10 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })

    @Test func finderCarriesDigestThroughJournal() async throws {
        try await Self.withEnv(threshold: nil) { env in
            env.server.with { $0.checksums = true }
            _ = await env.engine.fileIDOn()
            _ = try await env.engine.create(in: .library(repo), name: "shoot.mov", isDirectory: false,
                                             stagedFile: try env.stage(Self.big), mtime: nil, template: "shoot", background: true)
            let sha = try FileChecksum.digest(DataSource(Self.big))
            #expect(try await env.entries().first?.stagedBinding?.hasPrefix(sha + ":") == true)
            #expect(env.server.with { $0.postedDigest } == sha)
            #expect(env.server.with { $0.commits } == 1)
        }
    }

    // the threshold: 64 MiB, inclusive
    @Test func thresholdIs64MiB() {
        #expect(UploadPolicy.backgroundThreshold == 64 << 20)
        #expect(UploadPolicy.answersEarly(size: 64 << 20))
        #expect(!UploadPolicy.answersEarly(size: (64 << 20) - 1))
        #expect(!UploadPolicy.answersEarly(size: 0))
        var e = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/a")
        e.answeredEarly = true
        #expect(JournalEntry(row: e.row)?.answeredEarly == true) // schema 10
        #expect(JournalEntry(row: Array(e.row.prefix(20)))?.answeredEarly == false) // a row from schema 9
    }

    // below the threshold the call stays open until the upload ends, as before
    @Test func belowTheThresholdTheCallWaitsForTheUpload() async throws {
        try await Self.withEnv(threshold: nil) { env in
            let item = try await env.engine.create(in: .library(repo), name: "v.bin", isDirectory: false, stagedFile: try env.stage(Self.big),
                                                   mtime: nil, template: "tmpl-small", background: true)
            #expect(!item.hasLocalChanges)
            #expect(try await env.entries().map(\.state) == [.done])
            #expect(try await env.entries().first?.answeredEarly == false)
            #expect(env.server.with { $0.commits } == 1)
        }
    }

    // above it the create is answered while the first PUT is still held: not yet uploaded, listed in its
    // folder and the working set; when it lands the working set reports it uploaded, same version
    @Test func largeCreateIsAnsweredEarlyAndLandsInTheBackground() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let anchor = try await e.currentAnchor()
            let m = Date(timeIntervalSince1970: 1_700_000_000)
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big, mtime: m),
                                          mtime: m, template: "tmpl-early", background: true)
            #expect(item.hasLocalChanges && item.filename == "film.mov" && item.parent == .library(repo) && item.size == Int64(Self.big.count))
            #expect(item.mtime == m)
            let expected = try ContentHasher().hash(DataSource(Self.big)).fileID
            #expect(item.contentVersion == Data(expected.hex.utf8))
            #expect(await e.item(item.id) == item)
            #expect(try await e.children(of: .library(repo)).map(\.id) == [item.id])
            #expect(try await e.workingSetPage(after: "").items.contains { $0.id == item.id })
            #expect(await e.isUploadingInBackground(item.id))
            let open = try #require(try await env.entries().first)
            #expect(open.answeredEarly && [.pending, .sent].contains(open.state))
            #expect(env.server.with { $0.commits } == 0)

            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the upload to land") { try await env.entries().first?.state == .done }
            try await env.waitFor("the background run to end") { await !e.isUploadingInBackground(item.id) }
            let landed = try #require(await e.item(item.id))
            #expect(!landed.hasLocalChanges)
            #expect(landed.contentVersion == item.contentVersion && landed.filename == item.filename && landed.parent == item.parent)
            #expect(env.server.with { $0.files["/film.mov"]?.id } == expected)
            guard case .changes(let up, _, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(up.contains { $0.id == item.id && !$0.hasLocalChanges })
            #expect(env.server.with { $0.putBytes } == Self.big.count)
        }
    }

    // bug 2: rm of the file while it uploads. The delete stops the PUT under way, drops the session, sends
    // nothing more, commits nothing; the entry is closed as cancelled and recovery never sends it again
    @Test func deleteDuringAnEarlyUploadCancelsIt() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let staged = try env.stage(Self.big)
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: staged, mtime: nil,
                                          template: "tmpl-del", background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            let anchor = try await e.currentAnchor()
            #expect(try await e.delete(item.id, baseContentVersion: item.contentVersion))
            #expect(env.server.with { $0.putsCancelled } == 1)
            #expect(env.server.with { $0.deleted.count } == 1 && env.server.with { $0.sessions.isEmpty })
            #expect(try await env.entries().map(\.state) == [.cancelled])
            #expect(await e.item(item.id) == nil)
            #expect(!FileManager.default.fileExists(atPath: staged))
            guard case .changes(_, let del, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(del.contains(item.id))
            env.server.with { $0.holdFrom = nil }
            await e.recoverJournal()
            try await Task.sleep(for: .milliseconds(100))
            #expect(env.server.with { $0.commits } == 0 && env.server.with { $0.files.isEmpty })
            #expect(env.server.with { $0.putsStarted } == 1, "no PUT after the delete")
            let log = await e.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains { $0.contains("stopped: its item was deleted (not sent)") }, "\(log)")
        }
    }

    // the DELETE of the session is lost (no answer): it is recorded and sent again at the next start
    // until the server has the session no more; nothing is left on the server
    @Test func aLostSessionDeleteIsRetried() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0; $0.failDeletes = 1 }
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big), mtime: nil,
                                          template: "tmpl-lost", background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            #expect(try await e.delete(item.id, baseContentVersion: item.contentVersion))
            #expect(env.server.with { $0.sessions.count } == 1, "the DELETE got no answer")
            #expect(try await e.store.abandonedSessions().count == 1)
            await e.recoverJournal() // the next start
            #expect(env.server.with { $0.sessions.isEmpty && $0.deleted.count == 1 })
            #expect(try await e.store.abandonedSessions().isEmpty)
            let log = await e.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains("upload session not dropped yet (try 1); retried later") && log.contains("upload session dropped on the server"), "\(log)")
            await e.recoverJournal()
            #expect(env.server.with { $0.deleted.count } == 1, "once gone, not asked again")
        }
    }

    // a session already gone on the server (expired) counts as dropped
    @Test func aSessionAlreadyGoneIsDropped() async throws {
        try await Self.withEnv { env in
            try await env.engine.store.addAbandonedSession("no-such-session", repo: repo, dir: "/", update: false)
            await env.engine.recoverJournal()
            #expect(try await env.engine.store.abandonedSessions().isEmpty)
        }
    }

    // Move to Trash while it uploads: stopped the same way; the file stays in Finder's Trash on this Mac
    @Test func moveToTrashDuringAnEarlyUploadCancelsIt() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big), mtime: nil,
                                          template: "tmpl-trash", background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            await #expect(throws: EngineError.excludedFromSync) { _ = try await e.move(item.id, toParent: .trash, newName: "film.mov") }
            #expect(try await env.entries().map(\.state) == [.cancelled])
            #expect(env.server.with { $0.commits } == 0 && env.server.with { $0.deleted.count } == 1)
        }
    }

    // a rename while it uploads is not held until the upload ends: the create is aimed at the new name
    // (its session dropped, since a session's name is fixed) and lands there; nothing at the old name
    @Test func renameDuringAnEarlyUploadRetargetsIt() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big), mtime: nil,
                                          template: "tmpl-ren", background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            let renamed = try await e.move(item.id, toParent: .library(repo), newName: "renamed.mov")
            #expect(renamed.id == item.id && renamed.filename == "renamed.mov" && renamed.hasLocalChanges)
            #expect(env.server.with { $0.deleted.count } == 1)
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the upload to land") { try await env.entries().first?.state == .done }
            #expect(env.server.with { Set($0.files.keys) } == ["/renamed.mov"])
            #expect(await e.item(item.id)?.filename == "renamed.mov")
            #expect(await e.item(item.id)?.hasLocalChanges == false)
        }
    }

    // the system does not retry a write it was told is done: the engine does. Server errors use up
    // attempts; an unreachable server does not (a Mac away from its network keeps its upload)
    @Test(arguments: [false, true]) func backgroundUploadIsRetried(unreachable: Bool) async throws {
        try await Self.withEnv { env in
            env.server.with { $0.failPuts = unreachable ? 7 : 2; $0.failUnreachable = unreachable }
            let item = try await env.engine.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                                   mtime: nil, template: "tmpl-retry", background: true)
            #expect(item.hasLocalChanges)
            try await env.waitFor("the upload to land") { try await env.entries().first?.state == .done }
            #expect(env.server.with { $0.files["/film.mov"] } != nil)
        }
    }

    // the extension is killed mid-upload (shutdown): the entry stays open; the next start lists the item
    // as before (not yet uploaded) and its recovery continues from the server's offset, not from 0
    @Test func earlyCreateSurvivesARelaunch() async throws {
        try await Self.withEnv { env in
            env.server.with { $0.holdFrom = 0 }
            let item = try await env.engine.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                                   mtime: nil, template: "tmpl-kill", background: true)
            // the first chunk lands, the second is cut off
            env.server.with { $0.holdFrom = 8 << 20 }
            try await env.waitFor("the second PUT") { env.server.with { $0.putsStarted } >= 2 }
            #expect(env.server.with { $0.putBytes } == 8 << 20)
            await env.engine.shutdown()
            try await env.waitFor("the entry to be left pending") { try await env.entries().first?.state == .pending }
            #expect(try await env.entries().first?.uploadSession != nil)

            let again = try await Self.newEngine(env.server, storePath: env.storePath)
            let listed = try #require(await again.item(item.id))
            #expect(listed.hasLocalChanges && listed.contentVersion == item.contentVersion && listed.filename == "film.mov")
            #expect(try await again.children(of: .library(repo)).map(\.id) == [item.id])
            env.server.with { $0.holdFrom = nil }
            await again.recoverJournal()
            #expect(try await again.store.journal(states: JournalEntry.State.allCases).map(\.state) == [.done])
            #expect(await again.item(item.id)?.hasLocalChanges == false)
            #expect(env.server.with { $0.putBytes } == Self.big.count, "resumed from the server's offset")
            #expect(env.server.with { $0.commits } == 1)
        }
    }

    // (a) the system cancels a create before it was answered (below the threshold, the call is open): the
    // PUT stops, the session goes, the create is closed; recovery sends nothing
    @Test func systemCancelOfAnOpenCreateStopsTheUpload() async throws {
        try await Self.withEnv(threshold: nil) { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let staged = try env.stage(Self.big)
            let call = Task { try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: staged, mtime: nil,
                                                 template: "tmpl-cancel", background: true) }
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            call.cancel()
            await #expect(throws: (any Error).self) { _ = try await call.value }
            #expect(env.server.with { $0.putsCancelled } == 1 && env.server.with { $0.deleted.count } == 1)
            #expect(try await env.entries().map(\.state) == [.cancelled])
            #expect(!FileManager.default.fileExists(atPath: staged))
            env.server.with { $0.holdFrom = nil }
            await e.recoverJournal()
            #expect(env.server.with { $0.commits } == 0)
        }
    }

    static let oldID = ObjectID(String(repeating: "e", count: 40))!
    static func existing() -> ItemRecord {
        ItemRecord(id: .mint(), repo: repo, parent: .library(repo), path: "/v.bin",
                   entry: DirentSnapshot(Dirent(id: oldID, mode: Dirent.fileMode, mtime: 1, name: "v.bin", size: 5)))
    }

    // (a) for an edit: cancelled before it was answered, it is closed (before: left pending, so recovery
    // sent it after the system had given up on it), its session dropped through the update link
    @Test func systemCancelOfAnOpenEditStopsTheUpload() async throws {
        let r = Self.existing()
        try await Self.withEnv(threshold: nil, records: [r], files: ["/v.bin": (Self.oldID, 5)]) { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let call = Task { try await e.modifyContents(r.id, baseContentVersion: r.contentVersion, stagedFile: try env.stage(Self.big), mtime: nil, background: true) }
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            call.cancel()
            await #expect(throws: (any Error).self) { _ = try await call.value }
            #expect(try await env.entries().map(\.state) == [.cancelled])
            #expect(env.server.with { $0.deleted.map(\.token) } == ["tok-upd"])
            env.server.with { $0.holdFrom = nil }
            await e.recoverJournal()
            #expect(env.server.with { $0.commits } == 0 && env.server.with { $0.files["/v.bin"]?.id } == Self.oldID)
            let now = await e.item(r.id)
            #expect(now?.contentVersion == r.contentVersion && now?.hasLocalChanges == false)
        }
    }

    // a large edit is answered early with the new version (never the old one while it uploads, which would
    // make the system fetch the old content over the edit), and lands in the background
    @Test func largeEditIsAnsweredEarlyWithTheNewVersion() async throws {
        let r = Self.existing()
        try await Self.withEnv(records: [r], files: ["/v.bin": (Self.oldID, 5)]) { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let answer = try await e.modifyContents(r.id, baseContentVersion: r.contentVersion, stagedFile: try env.stage(Self.big), mtime: nil, background: true)
            let expected = try ContentHasher().hash(DataSource(Self.big)).fileID
            #expect(answer.hasLocalChanges && answer.contentVersion == Data(expected.hex.utf8) && answer.size == Int64(Self.big.count))
            #expect(try await e.children(of: .library(repo)).first?.contentVersion == answer.contentVersion)
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the edit to land") { try await env.entries().first?.state == .done }
            try await env.waitFor("the background run to end") { await !e.isUploadingInBackground(r.id) }
            let now = await e.item(r.id)
            #expect(now?.contentVersion == answer.contentVersion && now?.hasLocalChanges == false)
            #expect(env.server.with { $0.files["/v.bin"]?.id } == expected)
        }
    }

    // a delete of a file whose large edit is still uploading: the edit stops (nothing committed) and the
    // delete goes against the version the server still has
    @Test func deleteDuringAnEarlyEditStopsItAndDeletesTheServerVersion() async throws {
        let r = Self.existing()
        try await Self.withEnv(records: [r], files: ["/v.bin": (Self.oldID, 5)]) { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let answer = try await e.modifyContents(r.id, baseContentVersion: r.contentVersion, stagedFile: try env.stage(Self.big), mtime: nil, background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } >= 1 }
            // the delete itself goes to an API this fake does not serve: what matters is what it is sent against
            _ = try? await e.delete(r.id, baseContentVersion: answer.contentVersion)
            env.server.with { $0.unhandled.removeAll { $0.contains("/file/") || $0.contains("/repos/\(repo.value)/") } }
            let modify = try #require(try await env.entries().first { $0.kind == .modify })
            #expect(modify.state == .cancelled)
            let del = try #require(try await env.entries().first { $0.kind == .delete })
            #expect(del.baseFileID == Self.oldID, "deleted against the server's version, not the one never sent")
            #expect(env.server.with { $0.commits } == 0)
        }
    }
}
