import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Regression tests for the third review of 2026-12-18 (findings 60-69), finding numbers in the names.
/// Each failed on the tree before its fix (see the review document's dispositions).
@Suite(.timeLimit(.minutes(2))) struct ThirdReviewTests {
    typealias L = LifecycleFixTests
    typealias S = SecurityFixTests

    // MARK: 60

    /// Finding 60: the seal made on the first run still opens the accounts file on the next launch (a
    /// fresh seal loaded from the same keychain), and a tampered file still fails.
    @Test func f60_sealSurvivesASecondLaunch() throws {
        let keychain = InMemoryCredentialStore()
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let first = try #require(try ConfigSeal.load(from: keychain, create: true))
        #expect(first.created)
        try AccountStore(directory: dir, seal: first.seal).save([S.account()])
        // second launch: the key comes back from the keychain
        let second = try #require(try ConfigSeal.load(from: keychain, create: false))
        #expect(!second.created)
        #expect(second.seal == first.seal)
        #expect(try AccountStore(directory: dir, seal: second.seal).load().count == 1)
        let store = AccountStore(directory: dir, seal: second.seal)
        let text = try String(contentsOf: store.file, encoding: .utf8).replacingOccurrences(of: "seafile.example.org", with: "evil.example")
        try text.write(to: store.file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try store.load() }
    }

    /// Finding 60: the hex encoder encodes; it does not hash.
    @Test func f60_hexEncodes() {
        #expect(Hex.encode([0x00, 0x0f, 0xa5, 0xff]) == "000fa5ff")
        #expect(Hex.decode("000fA5ff") == [0x00, 0x0f, 0xa5, 0xff])
        #expect(Hex.decode("0g") == nil)
    }

    // MARK: 61

    static let accountA = "0e6f1c2a-1111-2222-3333-444444444444"
    static let accountB = "0e6f1c2a-5555-6666-7777-888888888888"

    /// Finding 61: a send that starts while the startup sweep runs keeps its body; what an earlier process
    /// left is removed.
    @Test func f61_sendDuringTheSweepKeepsItsFile() async throws {
        let root = S.tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let spool = UploadSpool(root: root, accountID: Self.accountA)
        let stale = spool.directory.appendingPathComponent("left-by-an-earlier-process")
        try Data("old".utf8).write(to: stale)
        let sent = Mutex<URL?>(nil)
        await spool.sweep {
            // the first send arrives while the earlier process's tasks are still being listed
            sent.withLock { $0 = try? spool.write(Data("body".utf8)) }
        }
        let f = try #require(sent.withLock { $0 })
        #expect(FileManager.default.fileExists(atPath: f.path))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        spool.release(f)
        #expect(!FileManager.default.fileExists(atPath: f.path))
    }

    /// Finding 61: one account's extension starting does not touch another account's spool.
    @Test func f61_accountsHaveTheirOwnSpools() async throws {
        let root = S.tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let b = UploadSpool(root: root, accountID: Self.accountB)
        let inFlight = try b.write(Data("B's upload".utf8))
        let a = UploadSpool(root: root, accountID: Self.accountA)
        await a.sweep {}
        #expect(FileManager.default.fileExists(atPath: inFlight.path))
        #expect(a.directory != b.directory)
    }

    // MARK: 62

    /// Finding 62: changes whose save failed are saved by the next one, not lost.
    @Test func f62_failedSaveKeepsChanges() async throws {
        struct Injected: Error {}
        let store = try StateStore(path: nil)
        let e = try await L.engine(ProviderFixTests.Logging(), store: store)
        let rec = L.record("/a.txt")
        await e.setPersistGate { throw Injected() }
        await e.mutateMap { $0.adopt(rec.id, repo: repo, path: rec.path, entry: Dirent(id: ObjectID(String(repeating: "f", count: 40))!, mode: Dirent.fileMode, mtime: 1, name: "a.txt", size: 5)) }
        await #expect(throws: Injected.self) { try await e.persist() }
        await e.setPersistGate(nil)
        try await e.persist() // nothing new changed: what failed before is saved now
        #expect(try await store.loadIdentity().record(rec.id)?.path == "/a.txt")
    }

    /// Finding 63 (schema): a version-2 journal gains `target_repo`; its open rows still load, and a move
    /// into another library is stored with its target library.
    @Test func f63_journalMigratesAndKeepsTheTargetLibrary() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("v2.db").path
        let old = JournalEntry(kind: .move, itemID: .mint(), repo: repo, path: "/a", targetPath: "/b")
        do {
            let db = try SQLiteDB(path: path)
            try db.exec("""
            CREATE TABLE journal(op_id TEXT PRIMARY KEY, kind TEXT NOT NULL, item_id TEXT NOT NULL,
                repo TEXT NOT NULL, path TEXT NOT NULL, target_path TEXT, base_fs_id TEXT, staged_file TEXT,
                expected_fs_id TEXT, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
                created REAL NOT NULL, updated REAL NOT NULL, last_error TEXT, result_fs_id TEXT, result_name TEXT);
            """)
            try db.query("INSERT INTO journal VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", Array(old.row.prefix(16)))
        }
        let store = try StateStore(path: path)
        #expect(try await store.journal(states: [.pending]).map(\.opID) == [old.opID])
        let other = RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!
        let e = JournalEntry(kind: .moveAcross, itemID: .mint(), repo: repo, path: "/a", targetPath: "/b", targetRepo: other)
        try await store.journalInsert(e)
        #expect(try await store.journalEntry(e.opID)?.targetRepo == other)
    }

    // MARK: 64

    /// Finding 64: when the move of a modify went through and the upload after it failed, the moved item
    /// is reported (the extension signals the working set) and the error still reaches the system.
    @Test func f64_movedItemIsReportedWhenUploadFails() async throws {
        struct Upload: Error {}
        let before = ProviderItem(id: .mint(), parent: .library(repo), filename: "a.txt", kind: .file, size: 1, mtime: Date(),
                                  contentVersion: Data(), metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false,
                                  repo: repo, path: "/a.txt", fileID: nil)
        var after = before; after.filename = "b.txt"; after.path = "/b.txt"
        let reported = Mutex<[String]>([])
        await #expect(throws: Upload.self) {
            _ = try await ModifySteps.run(current: before, move: { after }, upload: { throw Upload() },
                                          movedButFailed: { i in reported.withLock { $0.append(i.path) } })
        }
        #expect(reported.withLock { $0 } == ["/b.txt"])
    }

    // MARK: 65

    /// Finding 65: an import hashing a large file does not hold its runner (and so the app's view of it).
    @Test func f65_importHashDoesNotHoldTheRunner() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let size = Int64(8 << 20) + 65 // a size no other test hashes
        let big = dir.appendingPathComponent("big.bin")
        try pseudoRandom(Int(size), seed: 65).write(to: big)
        let t = FakeTransport { r in if let p = pong(r) { return p }; throw Down() }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        let runner = ImportRunner(client: c, repo: repo, destination: "/", root: dir, manifest: dir.appendingPathComponent("manifest.json"))
        let plan = ImportPlan(folders: [], files: [.init(relativePath: "big.bin", size: size, mtime: Date())], skipped: [])
        // the hash is held mid-way; the runner must still answer (counted, not timed)
        let hold = HashHold(size: size); defer { hold.finish() }
        let job = Task { try await runner.run(plan) }
        #expect(await L.waitFor { hold.isHolding })
        let answered = Mutex(false)
        Task { _ = await runner.failures; answered.withLock { $0 = true } }
        #expect(await L.waitFor({ answered.withLock { $0 } }, within: .seconds(5)), "runner call waited behind the hash")
        #expect(hold.isHolding)
        hold.finish()
        job.cancel()
        _ = try? await job.value
    }

    // MARK: 66

    /// Finding 66: the push websocket uses the client's session (no cookie store or cache), not the
    /// shared one.
    @Test func f66_websocketUsesTheSecureSession() {
        #expect(URLSessionWebSocketFactory.session === URLSessionTransport.secureSession)
    }

    // MARK: 67

    /// Finding 67: the extensions trust nothing unsealed: before the app has made the seal, a plain
    /// accounts file or command is refused (the domain does not start), and so it is after.
    @Test func f67_extensionsRefuseUnsealedFiles() throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try AccountStore(directory: dir).save([S.account()]) // planted before the app ran
        #expect(throws: (any Error).self) { try ExtensionView.accounts(directory: dir, seal: nil).load() }
        #expect(throws: (any Error).self) { try ExtensionView.accounts(directory: dir, seal: S.seal).load() }
        try CommandInbox(directory: dir, accountID: Self.accountA).post(.resetChangeLog)
        #expect(ExtensionView.inbox(directory: dir, accountID: Self.accountA, seal: nil).drain().isEmpty)
    }

    // MARK: 68

    /// Finding 68: an upload reads one open file throughout (here: the path is replaced mid-upload, and
    /// the blocks still come from the file the upload started with).
    @Test func f68_uploadReadsOneOpenFile() throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("doc")
        try Data("first version".utf8).write(to: f)
        let src = try FileSource(url: f)
        #expect(try src.read(offset: 0, count: 5) == Data("first".utf8))
        try Data("SECOND VERSION".utf8).write(to: f, options: .atomic) // a save replaces the file
        #expect(try src.read(offset: 6, count: 7) == Data("version".utf8))
    }

    // MARK: 69

    /// Finding 69: a burst of progress ticks writes the jobs file once at once and once at the end of the
    /// second; a state change writes at once.
    @Test func f69_progressSavesAreThrottled() {
        var t = SaveThrottle(interval: .seconds(1))
        let t0 = ContinuousClock.now
        var now = 0, later = 0
        for i in 0..<100 {
            switch t.decide(stateChanged: false, now: t0 + .milliseconds(i)) {
            case .now: now += 1
            case .later: later += 1
            case .alreadyScheduled: break
            }
        }
        #expect(now == 1 && later == 1)
        #expect(t.decide(stateChanged: true, now: t0 + .milliseconds(200)) == .now)
    }
}

/// Finding 63 needs the server's real move between libraries (scratch server).
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct ThirdReviewScratchTests {
    typealias R = ReviewScratchTests

    /// Finding 63: a move into another library interrupted between the move and the rename (a crash) is
    /// finished by recovery on the next launch, under the same item id.
    @Test func f63_interruptedCrossLibraryMoveIsRecovered() async throws {
        try await R.withEngine("f63") { env in
            let second = try await env.other.createLibrary(name: "review-f63b-\(UInt32.random(in: 0...UInt32.max))")
            do {
                _ = try await R.put(env, "/", "a.txt", Data("a".utf8))
                _ = try await env.engine.refreshLibraries()
                _ = try await env.engine.sync(env.repo)
                _ = try await env.engine.sync(second)
                let a = try #require(try await env.engine.children(of: env.lib).first { $0.filename == "a.txt" })
                // the rename in the target library never gets through: the process "dies" there
                env.hooks.set(before: { r in
                    r.method == "POST" && r.url.rawPath.contains(second.value) ? .answer(HTTPResponse(status: 500)) : .pass
                })
                _ = try? await env.engine.move(a.id, toParent: .library(second), newName: "b.txt")
                env.hooks.clear()
                #expect(try await env.other.dirent(second, path: "/a.txt") != nil) // moved, not renamed
                // relaunch on the same database
                let s2 = try StateStore(path: env.dir.appendingPathComponent("state.db").path)
                let e2 = try await SyncEngine(client: env.client, store: s2, deviceName: "Test Mac")
                _ = try await e2.refreshLibraries()
                await e2.recoverJournal()
                #expect(try await env.other.dirent(second, path: "/b.txt") != nil)
                #expect(try await env.other.dirent(env.repo, path: "/a.txt") == nil)
                let item = await e2.item(a.id)
                #expect(item?.repo == second && item?.path == "/b.txt", "\(String(describing: item))")
                #expect(try await s2.journal(states: [.pending, .sent, .failed]).isEmpty)
            } catch {
                env.hooks.clear(); try? await env.other.deleteLibrary(second); throw error
            }
            try await env.other.deleteLibrary(second)
        }
    }
}
