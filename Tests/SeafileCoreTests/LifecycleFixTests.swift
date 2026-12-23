import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Regression tests for the concurrency and lifecycle findings of the 2026-12-18 review (27-37, 48, 50,
/// 54-56, the sync-token follow-up to 23, and a redirect follow-up to 18), finding numbers in the names.
/// Each failed on the tree before its fix (see the review document's dispositions).
@Suite(.timeLimit(.minutes(2))) struct LifecycleFixTests {
    static let lib = Library(id: repo, name: "Lib", type: "repo", permission: "rw", encrypted: false, headCommitID: nil, version: 1)

    static func record(_ path: String, dir: Bool = false, dirty: Bool = false, parent: ItemID = .library(repo)) -> ItemRecord {
        ItemRecord(id: .mint(), repo: repo, parent: parent, path: path,
                   entry: DirentSnapshot(Dirent(id: ObjectID(String(repeating: dir ? "d" : "f", count: 40))!, mode: dir ? Dirent.directoryMode : Dirent.fileMode,
                                                mtime: 1, name: String(path.split(separator: "/").last ?? ""), size: dir ? nil : 5)),
                   dirty: dirty)
    }

    /// A store with one library and the given records, and an engine on it over `transport`.
    static func engine(_ t: any HTTPTransport, records: [ItemRecord] = [], store: StateStore? = nil, credentials: ClientCredentials? = nil) async throws -> SyncEngine {
        let s = try store ?? StateStore(path: nil)
        try await s.saveLibraries([lib])
        if !records.isEmpty { try await s.save(upserts: records, deletes: []) }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        return try await SyncEngine(client: c, store: s, deviceName: "Test Mac")
    }

    /// Answers pings at once; everything else waits `delay`, then fails.
    final class SlowTransport: HTTPTransport, @unchecked Sendable {
        let delay: Duration
        let log = Mutex<[String]>([])
        init(delay: Duration) { self.delay = delay }
        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            if let p = pong(r) { return p }
            log.withLock { $0.append(r.url.path) }
            try await Task.sleep(for: delay)
            throw Down()
        }
    }

    // MARK: 27

    /// Finding 27: starting the engine does not wait for journal recovery (which may re-upload gigabytes).
    @Test func f27_startRecoveryReturnsAtOnce() async throws {
        // recovery's request takes 20 s; the bound is loose because CI runners are slow under a parallel run
        let t = SlowTransport(delay: .seconds(20))
        let store = try StateStore(path: nil)
        try await store.journalInsert(JournalEntry(kind: .createDirectory, itemID: .mint(), repo: repo, path: "/Slow"))
        let e = try await Self.engine(t, store: store)
        let start = ContinuousClock.now
        await e.startRecovery()
        #expect(await e.item(.library(repo)) != nil)
        #expect(ContinuousClock.now - start < .seconds(10))
        await e.shutdown()
    }

    /// Finding 27: recovery acts on what the journal says now; an entry superseded after recovery listed
    /// it is not replayed.
    @Test func f27_supersededEntryIsNotReplayedByRecovery() async throws {
        let t = SlowTransport(delay: .milliseconds(1))
        let store = try StateStore(path: nil)
        var stale = JournalEntry(kind: .createDirectory, itemID: .mint(), repo: repo, path: "/Old")
        try await store.journalInsert(stale)
        let e = try await Self.engine(t, store: store)
        var now = stale
        now.state = .cancelled
        try await store.journalUpdate(now) // superseded meanwhile
        stale.state = .pending
        try? await e.resume(stale)
        #expect(t.log.withLock { $0 }.isEmpty)
    }

    // MARK: 28 and the sync-token follow-up to 23

    /// Finding 28: a 401 re-reads the token from the keychain (signed in again in the app) and tries once more.
    @Test func f28_tokenIsReloadedAfter401() async throws {
        let creds = InMemoryCredentialStore()
        try creds.write("token:acc", "old")
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            guard r.headers["Authorization"] == "Token new" else { return HTTPResponse(status: 401) }
            return HTTPResponse(status: 200, body: Data("[]".utf8))
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, retry: fast,
                              credentials: ClientCredentials(store: creds, accountKey: "token:acc"))
        try creds.write("token:acc", "new")
        #expect(try await c.libraries().isEmpty)
        // a refused token with nothing newer in the keychain is still "signed out"
        let stale = InMemoryCredentialStore()
        try stale.write("token:acc", "old")
        let c2 = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, retry: fast,
                               credentials: ClientCredentials(store: stale, accountKey: "token:acc"))
        await #expect(throws: SeafileError.unauthorized) { try await c2.libraries() }
    }

    /// Follow-up to finding 23: sync tokens are kept across launches (clients), so the server does not
    /// issue a new one every launch; sign-out forgets them.
    @Test func f28_syncTokensAreKeptAcrossLaunches() async throws {
        let creds = InMemoryCredentialStore()
        try creds.write("token:acc", "tok")
        let t = FakeTransport { r in try pong(r) ?? ClientBehaviourTests.syncToken(r) ?? { throw Down() }() }
        for _ in 0..<3 {
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, retry: fast,
                                  credentials: ClientCredentials(store: creds, accountKey: "token:acc"))
            #expect(try await c.syncToken(repo) == "synctok")
        }
        #expect(t.requests.filter { $0.url.rawPath.hasSuffix("/download-info/") }.count == 1)
        #expect(try creds.read(ClientCredentials.syncKey("token:acc")) != nil)
    }

    // MARK: 29

    /// Finding 29: hashing a staged file does not hold the engine; other calls are served meanwhile.
    @Test func f29_hashingDoesNotHoldTheEngine() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f29-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = Int64(8 << 20) + 29 // a size no other test hashes: the hold applies to this file only
        let staged = dir.appendingPathComponent("staged")
        try pseudoRandom(Int(size), seed: 29).write(to: staged)
        let e = try await Self.engine(SlowTransport(delay: .milliseconds(1)))
        // the hash is held mid-way; a call to the engine must still be answered (counted, not timed)
        let hold = HashHold(size: size); defer { hold.finish() }
        let write = Task { try await e.create(in: .library(repo), name: "big.bin", isDirectory: false, stagedFile: staged.path, mtime: nil) }
        #expect(await Self.waitFor { hold.isHolding })
        let answered = Mutex(false)
        Task { _ = await e.item(.library(repo)); answered.withLock { $0 = true } }
        #expect(await Self.waitFor({ answered.withLock { $0 } }, within: .seconds(5)), "engine call waited behind the hash")
        #expect(hold.isHolding, "the hash was still running when the engine answered")
        hold.finish()
        _ = try? await write.value
    }

    // MARK: 30

    /// Finding 30: a cancelled request is a cancellation, not an outage: the endpoint is kept and the
    /// system is told "cancelled", not "server unreachable".
    @Test func f30_cancellationIsNotAnOutage() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            throw URLError(.cancelled)
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        await #expect(throws: CancellationError.self) { try await c.libraries() }
        #expect(await c.endpoints.current == home)
        #expect(t.requests.filter { $0.url.rawPath.hasSuffix("/api2/repos/") }.count == 1) // not retried
        #expect("\(ProviderErrors.classify(CancellationError()))" == "userCancelled")
        #expect("\(ProviderErrors.classify(URLError(.cancelled)))" == "userCancelled")
    }

    // MARK: 31

    /// Finding 31: the generation never goes backwards when the log is pruned to nothing.
    @Test func f31_anchorNeverGoesBackwards() async throws {
        let s = try StateStore(path: nil)
        for _ in 0..<3 { try await s.logChange(.mint()) }
        let before = try await s.currentGeneration()
        try await s.pruneChangeLog(keep: 0)
        #expect(try await s.currentGeneration() >= before)
    }

    /// Finding 31: an anchor below the pruned log, or ahead of it, has expired.
    @Test func f31_prunedOrFutureAnchorsExpire() async throws {
        let s = try StateStore(path: nil)
        for _ in 0..<10 { try await s.logChange(.mint()) }
        try await s.pruneChangeLog(keep: 0)
        #expect(try await s.changes(after: 2) == .expired)
        #expect(try await s.changes(after: 50) == .expired)
    }

    /// Finding 31: "Re-scan" (resetChangeLog) makes every anchor the system holds expire.
    @Test func f31_resetExpiresEveryAnchor() async throws {
        let e = try await Self.engine(SlowTransport(delay: .milliseconds(1)), records: [Self.record("/a.txt")])
        let anchor = try await e.currentAnchor()
        #expect(await e.apply([.resetChangeLog]))
        #expect(try await e.changes(after: anchor) == .expired)
    }

    /// Finding 31: syncAll keeps the change log bounded.
    @Test func f31_syncAllPrunesTheLog() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/api2/repos/") { return HTTPResponse(status: 200, body: Data("[]".utf8)) }
            throw Down()
        }
        let e = try await Self.engine(t)
        await e.setChangeLogKeep(2)
        for _ in 0..<10 { try await e.store.logChange(.mint()) }
        await e.syncAll()
        #expect(try await e.store.currentGeneration() - e.store.oldestGeneration() < 2)
    }

    // MARK: 32

    /// Finding 32: dismissing a failed write clears the item's "has local changes" mark.
    @Test func f32_dismissClearsDirty() async throws {
        let r = Self.record("/edited.txt", dirty: true)
        let store = try StateStore(path: nil)
        var j = JournalEntry(kind: .modify, itemID: r.id, repo: repo, path: r.path)
        j.state = .failed
        try await store.journalInsert(j)
        let e = try await Self.engine(SlowTransport(delay: .milliseconds(1)), records: [r], store: store)
        #expect(await e.item(r.id)?.hasLocalChanges == true)
        let look = try #require(try await e.needsALook().first { $0.id == "j\(j.opID)" })
        try await e.dismiss(look)
        #expect(await e.item(r.id)?.hasLocalChanges == false)
        #expect(try await store.loadIdentity().record(r.id)?.dirty == false)
    }

    // MARK: 33

    /// Finding 33: posts from many threads while the extension drains: every command arrives exactly once.
    @Test func f33_inboxLosesNothingUnderConcurrency() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f33-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = CommandInbox(directory: dir, accountID: UUID().uuidString)
        let got = Mutex<[String]>([])
        let posting = Mutex(true)
        let drainer = Thread {
            while posting.withLock({ $0 }) {
                let cs = inbox.drain()
                got.withLock { $0 += cs.compactMap { if case .setPinned(let id, _) = $0 { id } else { nil } } }
            }
        }
        drainer.start()
        DispatchQueue.concurrentPerform(iterations: 8) { p in
            for i in 0..<150 { try? inbox.post(.setPinned(itemID: "\(p)-\(i)", pinned: true)) }
        }
        posting.withLock { $0 = false }
        while !drainer.isFinished { try await Task.sleep(for: .milliseconds(5)) }
        got.withLock { $0 += inbox.drain().compactMap { if case .setPinned(let id, _) = $0 { id } else { nil } } }
        let all = got.withLock { $0 }
        #expect(all.count == 1200)
        #expect(Set(all).count == 1200)
    }

    // MARK: 34

    /// A websocket that is connected but silent: receive waits until closed; ping answers or not.
    final class SilentWS: WebSocketConnection, WebSocketFactory, @unchecked Sendable {
        let pings: Bool
        let sent = Mutex<[String]>([])
        let closed = Mutex(false)
        let connects = Mutex(0)
        init(pings: Bool) { self.pings = pings }
        func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
            connects.withLock { $0 += 1 }
            closed.withLock { $0 = false }
            return self
        }
        func send(_ text: String) async throws { sent.withLock { $0.append(text) } }
        func receive() async throws -> String {
            // ignores cancellation on purpose: only close() ends it
            while !closed.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            throw Down()
        }
        func ping() async throws {
            if !pings { try? await Task.sleep(for: .seconds(30)) }
        }
        func close() { closed.withLock { $0 = true } }
    }

    static func watcherClient() -> SeafileClient {
        let t = WatcherTests.transport(heads: WatcherTests.Heads())
        return SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
    }

    // generous bound: macOS CI runners stall under a parallel run
    static func waitFor(_ what: @Sendable () async -> Bool, within: Duration = .seconds(15)) async -> Bool {
        let end = ContinuousClock.now + within
        while ContinuousClock.now < end { if await what() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return await what()
    }

    /// Finding 34: stop() ends a receive that ignores cancellation (the socket is closed).
    @Test func f34_stopEndsAHungReceive() async throws {
        let ws = SilentWS(pings: true)
        let w = ChangeWatcher(client: Self.watcherClient(), websockets: ws, pollInterval: .seconds(60))
        await w.setRepos([repo])
        _ = await w.start()
        #expect(await Self.waitFor { await w.mode == .push })
        await w.stop()
        #expect(await Self.waitFor { ws.closed.withLock { $0 } })
    }

    /// Finding 34: a socket that stops answering pings is closed and polling takes over.
    @Test func f34_deadSocketFallsBackToPolling() async throws {
        let ws = SilentWS(pings: false)
        let w = ChangeWatcher(client: Self.watcherClient(), websockets: ws, pollInterval: .seconds(60), pushRetry: .seconds(60),
                              pingInterval: .milliseconds(50), pingTimeout: .milliseconds(100))
        await w.setRepos([repo])
        _ = await w.start()
        #expect(await Self.waitFor { await w.mode == .push })
        #expect(await Self.waitFor { await w.mode == .polling })
        await w.stop()
    }

    /// Finding 34: a library added while push is connected is subscribed too.
    @Test func f34_newLibrariesAreSubscribed() async throws {
        let ws = SilentWS(pings: true)
        let w = ChangeWatcher(client: Self.watcherClient(), websockets: ws, pollInterval: .seconds(60), pushRetry: .seconds(60))
        let other = RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!
        await w.setRepos([repo])
        _ = await w.start()
        #expect(await Self.waitFor { await w.mode == .push })
        await w.setRepos([repo, other])
        #expect(await Self.waitFor { ws.sent.withLock { $0.contains { $0.contains(other.value) } } })
        await w.stop()
    }

    // MARK: 35

    /// Finding 35: at most ThumbnailPolicy.maxInFlight thumbnail requests at once.
    @Test func f35_thumbnailsAreCapped() async throws {
        final class Counting: HTTPTransport, @unchecked Sendable {
            let inFlight = Mutex((now: 0, peak: 0))
            func send(_ r: HTTPRequest) async throws -> HTTPResponse {
                if let p = pong(r) { return p }
                guard r.url.rawPath.hasSuffix("/thumbnail/") else { throw Down() }
                inFlight.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
                try? await Task.sleep(for: .milliseconds(50))
                inFlight.withLock { $0.now -= 1 }
                return HTTPResponse(status: 200, body: Data([1, 2, 3]))
            }
        }
        let t = Counting()
        let recs = (0..<20).map { Self.record("/p\($0).jpg") }
        let e = try await Self.engine(t, records: recs)
        try await withThrowingTaskGroup(of: Data.self) { g in
            for r in recs { g.addTask { try await e.thumbnail(r.id, size: 256) } }
            for try await d in g { #expect(d == Data([1, 2, 3])) }
        }
        #expect(t.inFlight.withLock { $0.peak } <= ThumbnailPolicy.maxInFlight)
    }

    // MARK: 36, 50

    /// Finding 36: the import scan does not run on the main actor: the main actor keeps running while a
    /// scan is under way (here the scan waits, at its first entry, for a main-actor job to run).
    @MainActor @Test func f36_importScanIsOffTheMainActor() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f36-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<20 { try Data("x".utf8).write(to: dir.appendingPathComponent("sub/f\(i).txt")) }
        let mainRan = Mutex(false), first = Mutex(true), sawMain = Mutex(false)
        let plan = try await ImportPlan.scanInBackground(dir) { _ in
            guard first.withLock({ let f = $0; $0 = false; return f }) else { return }
            Task { @MainActor in mainRan.withLock { $0 = true } }
            let end = Date().addingTimeInterval(2)
            while Date() < end, !mainRan.withLock({ $0 }) { usleep(5_000) }
            sawMain.withLock { $0 = mainRan.withLock { $0 } }
        }
        #expect(plan.files.count == 20)
        #expect(sawMain.withLock { $0 }, "the main actor did not run while the scan was under way")
    }

    /// Findings 36 and 50: a cancelled or failed import has ended (not "in progress", not resumed at launch).
    @Test func f50_failedAndCancelledImportsEnd() {
        let base = ImportJob(accountID: UUID().uuidString, repo: repo.value, libraryName: "Lib", destination: "/", bookmark: Data(), displayName: "Photos")
        #expect(base.needsResume)
        var failed = base
        failed.fail("disk went away")
        #expect(!failed.needsResume && failed.finished != nil && failed.lastError == "disk went away")
        var cancelled = base
        cancelled.cancel()
        #expect(!cancelled.needsResume && cancelled.finished != nil)
    }

    // MARK: 37

    /// Finding 37: saves land in the order their changes were taken: an older snapshot of an item never
    /// overwrites a newer one.
    @Test func f37_savesKeepTheirOrder() async throws {
        let r = Self.record("/x.txt")
        let store = try StateStore(path: nil)
        let e = try await Self.engine(SlowTransport(delay: .milliseconds(1)), records: [r], store: store)
        let first = Mutex(true), entered = Mutex(false), release = Mutex(false)
        await e.setPersistGate {
            guard first.withLock({ let f = $0; $0 = false; return f }) else { return }
            entered.withLock { $0 = true }
            while !release.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        await e.mutateMap { $0.markDirty(r.id, true) }
        let older = Task { try await e.persist() }
        #expect(await Self.waitFor { entered.withLock { $0 } })
        await e.mutateMap { $0.markDirty(r.id, false) }
        let newer = Task { try await e.persist() }
        try await Task.sleep(for: .milliseconds(100))
        release.withLock { $0 = true }
        try await older.value
        try await newer.value
        #expect(try await store.loadIdentity().record(r.id)?.dirty == false)
    }

    /// Finding 37: the state database is opened with synchronous=FULL (a committed journal row survives power loss).
    @Test func f37_journalIsDurable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f37-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDB(path: dir.appendingPathComponent("s.db").path)
        #expect(try db.query("PRAGMA synchronous").first?[0].int == 2)
    }

    // MARK: 48

    /// Finding 48: hiding a library reports it (and its items) deleted; showing it again reports them back.
    @Test func f48_hidingReachesTheSystem() async throws {
        let r = Self.record("/doc.txt")
        let e = try await Self.engine(SlowTransport(delay: .milliseconds(1)), records: [r])
        let a0 = try await e.currentAnchor()
        await e.setHiddenLibraries([repo])
        guard case .changes(_, let del, let a1, _) = try await e.changes(after: a0) else { Issue.record("expired"); return }
        #expect(del.contains(.library(repo)) && del.contains(r.id))
        await e.setHiddenLibraries([])
        guard case .changes(let up, _, _, _) = try await e.changes(after: a1) else { Issue.record("expired"); return }
        #expect(up.contains { $0.id == .library(repo) } && up.contains { $0.id == r.id })
    }

    // MARK: 54

    /// Finding 54: an upload never builds a request body bigger than one 8 MiB chunk (plus the form).
    @Test func f54_uploadBodiesAreBounded() async throws {
        let biggest = Mutex(0)
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            biggest.withLock { $0 = max($0, r.body?.count ?? 0) }
            let path = r.url.rawPath
            // an update: chunked (creates this size go by blocks since finding 188, each block at most 8 MiB)
            if path.hasSuffix("/file/") { return HTTPResponse(status: 200, body: Data(#"{"obj_id":"\#(String(repeating: "d", count: 40))"}"#.utf8)) }
            if path.hasSuffix("/update-link/") { return HTTPResponse(status: 200, body: Data(#""https://seafile.example.org/seafhttp/update-api/u1""#.utf8)) }
            if path.contains("/update-api/") {
                return HTTPResponse(status: 200, body: Data(#"[{"name":"big.bin","id":"\#(String(repeating: "e", count: 40))","size":41943040}]"#.utf8))
            }
            throw Down()
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        _ = try await c.upload(repo, parentDir: "/", name: "big.bin", source: DataSource(Data(count: 40 << 20)),
                               precondition: .expectFileID(ObjectID(String(repeating: "d", count: 40))!))
        #expect(biggest.withLock { $0 } <= (8 << 20) + (64 << 10))
    }

    // MARK: 55

    /// Finding 55: the directory cache stays within its byte budget and keeps what was used last.
    @Test func f55_directoryCacheIsByteBounded() {
        var cache = DirectoryCache(budget: 4 << 20)
        func dir(_ i: Int) -> Directory {
            Directory(entries: (0..<40).map { Dirent(id: ObjectID(String(repeating: "a", count: 40))!, mode: Dirent.fileMode, mtime: 1,
                                                     name: "file-\(i)-\($0)-" + String(repeating: "n", count: 60), size: 1) })
        }
        func id(_ i: Int) -> ObjectID { SHA1.objectID(Data("\(i)".utf8)) }
        for i in 0..<5000 {
            cache.put(id(i), dir(i))
            if i % 10 == 0 { _ = cache.get(id(0)) } // keep using the first one
        }
        #expect(cache.bytes <= 4 << 20)
        #expect(cache.get(id(0)) != nil)
        #expect(cache.get(id(4999)) != nil)
        #expect(cache.get(id(1)) == nil)
    }

    // MARK: 56

    /// Finding 56: removing a large library from the account is linear in its size, not quadratic.
    @Test func f56_libraryRemovalIsLinear() async throws {
        func timeRemoval(_ n: Int) async throws -> Duration {
            var recs: [ItemRecord] = []
            for d in 0..<(n / 100) {
                let dir = Self.record("/d\(d)", dir: true)
                recs.append(dir)
                for f in 0..<99 { recs.append(Self.record("/d\(d)/f\(f)", parent: dir.id)) }
            }
            let t = FakeTransport { r in
                if let p = pong(r) { return p }
                if r.url.rawPath.hasSuffix("/api2/repos/") { return HTTPResponse(status: 200, body: Data("[]".utf8)) }
                throw Down()
            }
            let e = try await Self.engine(t, records: recs)
            await e.setLibraryGoneAfter(0) // 238's time rule is tested on its own
            _ = try await e.refreshLibraries() // missing once: kept
            let start = ContinuousClock.now
            _ = try await e.refreshLibraries() // missing twice: removed with everything in it
            let took = ContinuousClock.now - start
            #expect(await e.allItems().isEmpty)
            return took
        }
        // best of 3 for each size: other tests run in parallel, so one run's wall clock is noise
        let small = try await bestOf(3) { try await timeRemoval(2_000) }, large = try await bestOf(3) { try await timeRemoval(8_000) }
        // 4x the items: linear is ~4x, quadratic ~16x
        #expect(large < small * 9, "2k: \(small), 8k: \(large)")
    }

    // MARK: 18 (follow-up)

    /// Follow-up to finding 18: a redirect is only a success for the calls that say so (mkdir, rename);
    /// anywhere else it is an error, not an empty success.
    @Test func f18_redirectIsNotSuccessUnlessAsked() async throws {
        for status in [301, 302, 303] {
            let t = FakeTransport { r in pong(r) ?? HTTPResponse(status: status, headers: ["location": "https://elsewhere.example/"]) }
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
            await #expect(throws: SeafileError.self) { try await c.deleteLibrary(repo) }
        }
    }
}

extension SyncEngine {
    /// Test seam: change the identity map directly.
    func mutateMap(_ f: (inout IdentityMap) -> Void) { f(&map) }
}

/// The lifecycle findings that need the server's real write and sync paths (scratch server).
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct LifecycleScratchTests {
    struct Injected: Error {}

    /// Finding 32: a crash between "the server has it" and "the item is saved" leaves the journal and the
    /// items consistent: the write is still open and recovery finishes it under the system's id (before,
    /// the journal said done while the item was never saved, so the id was lost).
    @Test func f32_journalAndItemsCommitTogether() async throws {
        try await ReviewScratchTests.withEngine("f32") { env in
            let store = await env.engine.store
            env.hooks.set(after: { r, _ in if r.isUpload { await store.setSaveFault { throw Injected() } } })
            _ = try? await env.engine.create(in: env.lib, name: "f.txt", isDirectory: false,
                                            stagedFile: try ReviewScratchTests.stage(env, Data("hello".utf8)), mtime: nil)
            env.hooks.clear()
            await store.setSaveFault(nil)
            // "relaunch": a new store and engine on the same database
            let s2 = try StateStore(path: env.dir.appendingPathComponent("state.db").path)
            let entry = try #require(try await s2.journal(states: JournalEntry.State.allCases).first { $0.path == "/f.txt" })
            let e2 = try await SyncEngine(client: env.client, store: s2, deviceName: "Test Mac")
            await e2.recoverJournal()
            let item = await e2.item(entry.itemID)
            #expect(item?.path == "/f.txt" && item?.hasLocalChanges == false)
            #expect(try await s2.journal(states: [.pending, .sent, .failed]).isEmpty)
        }
    }

    /// Finding 35: a fetch that fails part-way leaves no partial file behind.
    @Test func f35_failedFetchLeavesNoFile() async throws {
        try await ReviewScratchTests.withEngine("f35") { env in
            _ = try await ReviewScratchTests.put(env, "/", "big.bin", pseudoRandom(3 << 20, seed: 35))
            _ = try await env.engine.sync(env.repo)
            let id = try #require(try await env.engine.children(of: env.lib).first { $0.filename == "big.bin" }).id
            env.hooks.set(before: { r in r.url.path.contains("/block/") ? .answer(HTTPResponse(status: 500)) : .pass })
            let url = env.dir.appendingPathComponent("fetched")
            await #expect(throws: (any Error).self) { _ = try await env.engine.fetchContents(id, to: url) }
            #expect(!FileManager.default.fileExists(atPath: url.path))
            let part = env.dir.appendingPathComponent("partial")
            await #expect(throws: (any Error).self) { _ = try await env.engine.fetchPartial(id, range: 0..<10, to: part) }
            #expect(!FileManager.default.fileExists(atPath: part.path))
        }
    }

    /// Finding 37: a library removed from the account while one of its syncs is in flight stays removed:
    /// the sync does not put its records back.
    @Test func f37_removedLibrarySyncDoesNotReAddRecords() async throws {
        try await ReviewScratchTests.withEngine("f37") { env in
            let e = env.engine
            await e.setLibraryGoneAfter(0) // 238's time rule is tested on its own
            _ = try await ReviewScratchTests.put(env, "/", "a.txt", Data("a".utf8))
            let removed = Mutex(false)
            env.hooks.set(before: { r in
                if r.method == "GET", r.url.rawPath.hasSuffix("/api2/repos/") { return .answer(HTTPResponse(status: 200, body: Data("[]".utf8))) }
                let readingHistory = r.url.path.contains("/provider-journal") || r.url.path.contains("/commit/")
                if readingHistory, !r.url.path.hasSuffix("HEAD"), !removed.withLock({ $0 }) {
                    removed.withLock { $0 = true }
                    _ = try await e.refreshLibraries(); _ = try await e.refreshLibraries() // missing twice: removed
                }
                return .pass
            })
            _ = try? await e.sync(env.repo)
            env.hooks.clear()
            #expect(removed.withLock { $0 })
            #expect(await e.libraries[env.repo] == nil)
            #expect(await e.allItems().filter { $0.repo == env.repo }.isEmpty)
            #expect(try await e.store.loadIdentity().allRecords.filter { $0.repo == env.repo }.isEmpty)
        }
    }
}

/// The fastest of `n` runs: a complexity check compares best cases, which runner load barely moves.
func bestOf(_ n: Int, _ body: () async throws -> Duration) async rethrows -> Duration {
    var best = Duration.seconds(1_000_000)
    for _ in 0..<n { best = min(best, try await body()) }
    return best
}

/// Holds a hash of a source of exactly `size` bytes at its first block until `finish` (at most 20 s).
final class HashHold: Sendable {
    let size: Int64
    private let state = Mutex((holding: false, released: false))
    init(size: Int64) {
        self.size = size
        ContentHasher.testHold.withLock { $0[size] = { [weak self] in self?.hold() } }
    }
    private func hold() {
        guard !state.withLock({ $0.released }) else { return }
        state.withLock { $0.holding = true }
        let end = Date().addingTimeInterval(20)
        while !state.withLock({ $0.released }), Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        state.withLock { $0.holding = false }
    }
    var isHolding: Bool { state.withLock { $0.holding } }
    func finish() {
        state.withLock { $0.released = true }
        _ = ContentHasher.testHold.withLock { $0.removeValue(forKey: size) }
    }
}
