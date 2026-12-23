import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 245: the fork's conditional rename/move/delete, case-insensitive names and names outside the
/// BMP, and upload sessions (the fork's client contract, tag house-13.0.32-0011).
@Suite struct ForkFeaturesTests {
    @Test func f245_featuresAndRefusals() {
        let info = ServerInfo(version: "13.0.32", features: ["seafile-basic", "file-id", "upload-sessions", "conditional-ops",
                                                            "case-insensitive-names", "non-bmp-names"], fileIDVersion: 1)
        #expect(info.supportsConditionalOps && info.supportsUploadSessions && info.supportsCaseInsensitiveNames && info.supportsNonBMPNames)
        let stock = ServerInfo(version: "13.0.32", features: ["seafile-basic"])
        #expect(!stock.supportsConditionalOps && !stock.supportsNonBMPNames)
        let f = ForkFeatures(); #expect(!f.conditionalOps)
        f.set(info); #expect(f.conditionalOps && f.nonBMPNames)

        let cur = String(repeating: "ab", count: 20)
        let pf = HTTPResponse(status: 412, body: Data(#"{"error_msg":"x","error_code":"precondition_failed","path":"/a","expected_id":"\#(String(repeating: "0", count: 40))","current_id":"\#(cur)"}"#.utf8))
        #expect(SeafileClient.refusal(pf) == .preconditionFailed(currentID: ObjectID(cur)))
        let gone = HTTPResponse(status: 412, body: Data(#"{"error_code":"precondition_failed","current_id":null}"#.utf8))
        #expect(SeafileClient.refusal(gone) == .preconditionFailed(currentID: nil))
        let nc = HTTPResponse(status: 409, body: Data(#"{"error":"x","error_code":"name_collision","name":"a.txt","existing":"A.txt"}"#.utf8))
        #expect(SeafileClient.refusal(nc) == .nameCollision(existing: "A.txt"))
        #expect(SeafileClient.refusal(HTTPResponse(status: 409, body: Data("conflict".utf8))) == .conflict(serverFileID: nil))
        #expect(WriteFailure.of(SeafileError.nameCollision(existing: "A.txt")) == .nameCollision)
        #expect(!WriteFailure.nameCollision.retryHelps)
        #expect(ProviderErrors.classify(SeafileError.nameCollision(existing: nil)) == .filenameCollision)
        #expect(NameRules.emojiRefusedUpstream("party \u{1F389}.txt"))
        #expect(!NameRules.emojiRefusedUpstream("caf\u{E9}.txt"))
        let link = URL(string: "https://h.example/seafhttp/upload-api/abc-123?ret-json=1")!
        #expect(SeafileClient.sessionURL(link)?.absoluteString == "https://h.example/seafhttp/upload-session/abc-123")
        #expect(SeafileClient.sessionURL(URL(string: "https://h.example/seafhttp/update-api/t")!)?.absoluteString == "https://h.example/seafhttp/upload-session/t")
        #expect(SeafileClient.sessionURL(URL(string: "https://h.example/other/t")!) == nil)
        // the journal keeps the session across a restart (schema 9)
        var e = JournalEntry(kind: .modify, itemID: .mint(), repo: RepoID("11111111-2222-3333-4444-555555555555")!, path: "/a")
        e.uploadSession = "s-1"
        #expect(JournalEntry(row: e.row)?.uploadSession == "s-1")
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct ForkFeaturesScratchTests {
    typealias R = ReviewScratchTests

    static func info(_ env: R.Env) async throws -> ServerInfo { try await env.client.serverInfo() }

    // conditional ops on the client: a wrong id refuses (412 with the current id), nothing happens; the
    // right one goes through.
    @Test func f245_conditionalOpsOnTheClient() async throws {
        try await R.withEngine("f245-ops") { env in
            guard try await Self.info(env).supportsConditionalOps else { return } // stock: nothing to test
            let id = try await R.put(env, "/", "c.txt", Data("c".utf8))
            let wrong = ObjectID(String(repeating: "1", count: 40))!
            await #expect(throws: SeafileError.preconditionFailed(currentID: id)) {
                try await env.client.delete(env.repo, path: "/c.txt", isDirectory: false, expectedID: wrong)
            }
            await #expect(throws: SeafileError.preconditionFailed(currentID: id)) {
                try await env.client.rename(env.repo, path: "/c.txt", to: "d.txt", isDirectory: false, expectedID: wrong)
            }
            try await env.other.makeDirectory(env.repo, path: "/sub")
            await #expect(throws: SeafileError.preconditionFailed(currentID: id)) {
                try await env.client.move(env.repo, path: "/c.txt", toRepo: env.repo, toDir: "/sub", expectedID: wrong)
            }
            #expect(try await env.other.dirent(env.repo, path: "/c.txt")?.id == id)
            try await env.client.rename(env.repo, path: "/c.txt", to: "d.txt", isDirectory: false, expectedID: id)
            try await env.client.move(env.repo, path: "/d.txt", toRepo: env.repo, toDir: "/sub", expectedID: id)
            try await env.client.delete(env.repo, path: "/sub/d.txt", isDirectory: false, expectedID: id)
            #expect(try await env.other.dirent(env.repo, path: "/sub/d.txt") == nil)
        }
    }

    // a file edited elsewhere between the engine's check and its delete is not trashed: the fork refuses
    // the delete inside the commit, and the edit stays.
    @Test func f245_deleteRaceKeepsTheEdit() async throws {
        try await R.withEngine("f245-del") { env in
            guard try await Self.info(env).supportsConditionalOps else { return }
            let e = env.engine
            _ = try await R.put(env, "/", "r.txt", Data("1".utf8))
            _ = try await e.sync(env.repo)
            let id = try #require(await e.map.id(repo: env.repo, path: "/r.txt"))
            let base = try #require(await e.item(id)?.contentVersion)
            let theirs = Data("theirs".utf8)
            let other = env.other, repo = env.repo
            let sent = Mutex("")
            env.hooks.set(before: { r in
                guard r.method == "DELETE", r.url.path.hasSuffix("/file") || r.url.path.hasSuffix("/file/") else { return .pass }
                sent.withLock { $0 = r.url.query ?? "" }
                // someone else saves a new version just before our delete reaches the server
                _ = try await other.upload(repo, parentDir: "/", name: "r.txt", source: DataSource(theirs),
                                           precondition: .expectFileID(try #require(try await other.fileID(repo, path: "/r.txt"))))
                return .pass
            })
            let deleted = try await e.delete(id, baseContentVersion: base)
            env.hooks.clear()
            #expect(sent.withLock { $0 }.contains("expected_id="), "\(sent.withLock { $0 })")
            #expect(!deleted, "refused: the file changed on the server")
            #expect(try await R.content(env, "/r.txt") == theirs)
        }
    }

    // a case-insensitive library: a rename to a name held in another case is refused (Finder offers
    // another name), not landed as "REPORT (1).txt" while we record "REPORT.txt"; a new folder whose name
    // is held in another case merges into it; an explicit replace is name_collision.
    @Test func f245_caseInsensitiveNames() async throws {
        try await R.withEngine("f245-case") { env in
            guard try await Self.info(env).supportsCaseInsensitiveNames else { return }
            let e = env.engine
            _ = try await env.other.send("api/v2.1/repos/\(env.repo.value)/name-case/", method: "PUT",
                                         headers: ["Content-Type": "application/json"], body: Data(#"{"case_insensitive": true}"#.utf8))
            #expect(try await env.client.caseInsensitiveNames(env.repo))
            _ = try await R.put(env, "/", "Report.txt", Data("a".utf8))
            _ = try await R.put(env, "/", "b.txt", Data("b".utf8))
            try await env.other.makeDirectory(env.repo, path: "/Docs")
            _ = try await e.sync(env.repo)
            let b = try #require(await e.map.id(repo: env.repo, path: "/b.txt"))
            await #expect(throws: (any Error).self) { _ = try await e.move(b, toParent: env.lib, newName: "REPORT.txt") }
            let names = Set(try await env.other.listDirectory(env.repo, path: "/").map(\.name))
            #expect(names == ["Report.txt", "b.txt", "Docs"], "\(names)")
            // a case-only rename of the item itself is allowed
            _ = try await e.move(b, toParent: env.lib, newName: "B.txt")
            #expect(try await env.other.dirent(env.repo, path: "/B.txt") != nil)
            let docs = try await e.create(in: env.lib, name: "docs", isDirectory: true, stagedFile: nil, mtime: nil)
            #expect(docs.filename == "Docs")
            #expect(Set(try await env.other.listDirectory(env.repo, path: "/").map(\.name)).count == 3)
            // an explicit name (replace=1) is refused with the reason
            let link = try await env.other.link("upload", env.repo, "/")
            let (body, ct) = Multipart.encode(fields: [("parent_dir", "/"), ("replace", "1")], fileName: "report.TXT", content: Data("x".utf8))
            var c = URLComponents(url: link, resolvingAgainstBaseURL: false)!; c.queryItems = [.init(name: "ret-json", value: "1")]
            let r = try await URLSessionTransport().send(HTTPRequest(method: "POST", url: c.url!, headers: ["Content-Type": ct], body: body, timeout: 30))
            #expect(SeafileClient.refusal(r) == .nameCollision(existing: "Report.txt"))
        }
    }

    // names outside the BMP: a file upload takes them everywhere (243); a new folder, rename or move only
    // where the server lists non-bmp-names, refused with a sentence elsewhere (stock answers a bare 400).
    @Test func f245_emojiNames() async throws {
        try await R.withEngine("f245-emoji") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "party \u{1F389}.txt", isDirectory: false, stagedFile: try R.stage(env, Data("e".utf8)), mtime: nil)
            #expect(try await R.content(env, "/party \u{1F389}.txt") == Data("e".utf8))
            if try await Self.info(env).supportsNonBMPNames {
                #expect(try await e.create(in: env.lib, name: "\u{1F389} folder", isDirectory: true, stagedFile: nil, mtime: nil).filename == "\u{1F389} folder")
                #expect(try await e.move(made.id, toParent: env.lib, newName: "\u{1F38A}.txt").filename == "\u{1F38A}.txt")
            } else {
                await #expect(throws: EngineError.notAllowed(NameRules.emojiRefusal)) {
                    _ = try await e.create(in: env.lib, name: "\u{1F389} folder", isDirectory: true, stagedFile: nil, mtime: nil)
                }
                await #expect(throws: EngineError.notAllowed(NameRules.emojiRefusal)) {
                    _ = try await e.move(made.id, toParent: env.lib, newName: "\u{1F38A}.txt")
                }
                // a move keeping the name too: it renames through a parking name, which stock refuses
                try await env.other.makeDirectory(env.repo, path: "/sub")
                _ = try await e.sync(env.repo)
                let sub = try #require(await e.map.id(repo: env.repo, path: "/sub"))
                await #expect(throws: EngineError.notAllowed(NameRules.emojiRefusal)) {
                    _ = try await e.move(made.id, toParent: sub, newName: "party \u{1F389}.txt")
                }
                #expect(try await R.content(env, "/party \u{1F389}.txt") == Data("e".utf8))
            }
        }
    }

    final class Recorded: Sendable {
        let ids = Mutex<[String?]>([])
        let putBytes = Mutex(0)
        let binding = Mutex<String?>(nil)
        var resume: SessionResume { resume(from: nil) }
        func resume(from id: String?) -> SessionResume {
            SessionResume(sessionID: id, sha256: binding.withLock { $0 }) { id, digest in
                self.binding.withLock { $0 = digest }
                self.ids.withLock { $0.append(id) }
            }
        }
    }

    static func random(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

    // upload sessions: a file over one chunk goes through a session (recorded, then cleared), lands with
    // the id we computed; an interrupted one continues from the server's offset with only the rest sent.
    @Test func f245_uploadSessionsResume() async throws {
        try await R.withEngine("f245-sess") { env in
            guard try await Self.info(env).supportsUploadSessions else { return }
            let data = Self.random(20 << 20 + 12345)
            let rec = Recorded()
            env.hooks.set(before: { r in
                if r.method == "PUT", r.url.path.contains("/upload-session/") { rec.putBytes.withLock { $0 += r.body?.count ?? 0 } }
                return .pass
            })
            var opts = UploadOptions(); opts.session = rec.resume
            let r = try await env.client.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(data), precondition: .mustNotExist, options: opts)
            #expect(r.fileID == (try ContentHasher().hash(DataSource(data))).fileID)
            #expect(rec.ids.withLock { $0 }.count == 2 && rec.ids.withLock { $0 }.last! == nil)
            #expect(rec.putBytes.withLock { $0 } == data.count)
            #expect(try await R.content(env, "/big.bin") == data)

            // interrupted after the first chunk: the second attempt sends only what the server lacks
            let rec2 = Recorded()
            let puts = Mutex(0)
            env.hooks.set(before: { r in
                guard r.method == "PUT", r.url.path.contains("/upload-session/") else { return .pass }
                if puts.withLock({ $0 += 1; return $0 }) == 2 { throw SeafileError.transport("simulated: connection lost") }
                rec2.putBytes.withLock { $0 += r.body?.count ?? 0 }
                return .pass
            })
            let v2 = Self.random(18 << 20)
            var o2 = UploadOptions(); o2.session = rec2.resume
            await #expect(throws: (any Error).self) {
                _ = try await env.client.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(v2), precondition: .expectFileID(r.fileID), options: o2)
            }
            let sid = try #require(rec2.ids.withLock { $0 }.last ?? nil)
            let sentBefore = rec2.putBytes.withLock { $0 }
            #expect(sentBefore == UploadOptions.maxChunkSize)
            o2.session = rec2.resume(from: sid)
            let r2 = try await env.client.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(v2), precondition: .expectFileID(r.fileID), options: o2)
            env.hooks.clear()
            #expect(rec2.putBytes.withLock { $0 } == v2.count, "only the rest was sent the second time")
            #expect(r2.fileID == (try ContentHasher().hash(DataSource(v2))).fileID)
            #expect(try await R.content(env, "/big.bin") == v2)

            // an update whose base changed meanwhile is refused at commit; nothing replaced
            let rec3 = Recorded()
            var o3 = UploadOptions(); o3.session = rec3.resume
            o3.beforePost = { _ = try await env.other.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(Data("theirs".utf8)), precondition: .expectFileID(r2.fileID)) }
            await #expect(throws: (any Error).self) {
                _ = try await env.client.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(Self.random(9 << 20)), precondition: .expectFileID(r2.fileID), options: o3)
            }
            #expect(try await R.content(env, "/big.bin") == Data("theirs".utf8))
            #expect(rec3.ids.withLock { $0 }.last! == nil, "the spent session is forgotten")
        }
    }

    // the engine: a large edit goes through a session and the journal ends with none recorded.
    @Test func f245_engineUsesSessions() async throws {
        try await R.withEngine("f245-eng") { env in
            guard try await Self.info(env).supportsUploadSessions else { return }
            let e = env.engine
            let sessions = Mutex(0)
            env.hooks.set(before: { r in
                if r.method == "POST", r.url.path.contains("/upload-session/"), !r.url.path.hasSuffix("/commit") { sessions.withLock { $0 += 1 } }
                return .pass
            })
            let v1 = Self.random(10 << 20), v2 = Self.random(12 << 20)
            let made = try await e.create(in: env.lib, name: "s.bin", isDirectory: false, stagedFile: try R.stage(env, v1), mtime: nil)
            _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, v2), mtime: nil)
            env.hooks.clear()
            #expect(sessions.withLock { $0 } == 2, "\(sessions.withLock { $0 })")
            #expect(try await R.content(env, "/s.bin") == v2)
            #expect(try await e.store.journal(itemID: made.id).allSatisfy { $0.uploadSession == nil })
        }
    }

    // the engine: an edit interrupted mid-upload keeps its session in the journal, and the retry sends only
    // the rest.
    @Test func f245_engineResumesFromTheJournal() async throws {
        try await R.withEngine("f245-res") { env in
            guard try await Self.info(env).supportsUploadSessions else { return }
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "j.bin", isDirectory: false, stagedFile: try R.stage(env, Data("1".utf8)), mtime: nil)
            let v2 = Self.random(17 << 20)
            let puts = Mutex(0), sent = Mutex(0)
            env.hooks.set(before: { r in
                guard r.method == "PUT", r.url.path.contains("/upload-session/") else { return .pass }
                if puts.withLock({ $0 += 1; return $0 }) == 2 { throw SeafileError.transport("simulated: connection lost") }
                sent.withLock { $0 += r.body?.count ?? 0 }
                return .pass
            })
            await #expect(throws: (any Error).self) {
                _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, v2), mtime: nil)
            }
            let open = try #require(try await e.store.journal(states: SyncEngine.openStates).first { $0.itemID == made.id })
            #expect(open.uploadSession != nil, "the session is kept for the retry")
            try await e.retryEntry(open.opID)
            env.hooks.clear()
            #expect(sent.withLock { $0 } == v2.count, "the retry sent only what the server lacked")
            #expect(try await R.content(env, "/j.bin") == v2)
            #expect(try await e.store.journalEntry(open.opID)?.uploadSession == nil)
        }
    }
}
