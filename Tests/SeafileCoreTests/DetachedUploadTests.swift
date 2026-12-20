import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Uploads that outlive the extension (ARCHITECTURE.md; a trial Mac on macOS 27.4, 2026-12-20): once a
/// large create was answered early, the system ended the idle extension about 6 s after every launch, the
/// chunk under way was cancelled with it, and the app's wake started it again 2 minutes later, so a large
/// upload moved 6 s in every 120 and never finished. A write answered early now sends its session chunks
/// detached: staged as files and handed to a transfer (a background URLSession task on the Mac) that goes
/// on when the extension ends. The next launch waits for it and continues from the server's offset.
///
/// `DetachingFake` stands in for the background session: a detached request runs as a task of its own
/// (the transfer daemon), which the caller's cancellation ends only when not detaching.
@Suite(.serialized, .timeLimit(.minutes(2))) struct DetachedUploadTests {
    typealias Fake = LargeUploadTests.FakeSeafile

    final class DetachingFake: DetachableTransport, @unchecked Sendable {
        let inner: Fake
        struct Daemon { var key: String; var item: ItemID?; var task: Task<HTTPResponse, any Error>? }
        struct State { var daemons: [UUID: Daemon] = [:]; var detaching = false; var sent = 0; var items: [ItemID?] = []; var landed: [String] = [] }
        let state = Mutex(State())
        init(_ inner: Fake) { self.inner = inner }

        var detaches: Bool { true }
        var detaching: Bool {
            get { state.withLock { $0.detaching } }
            set { state.withLock { $0.detaching = newValue } }
        }
        var inFlight: Int { state.withLock { $0.daemons.count } }

        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            guard let d = r.detached, let f = r.bodyFile else { return try await inner.send(r) }
            var plain = r
            plain.body = try Data(contentsOf: f); plain.bodyFile = nil; plain.detached = nil
            let id = UUID(), inner = self.inner
            state.withLock { st in st.daemons[id] = Daemon(key: d.key, item: d.itemID, task: nil); st.sent += 1; st.items.append(d.itemID) }
            let t = Task { [weak self] in
                // the transport owns the chunk file: it goes when the transfer ends
                defer { try? FileManager.default.removeItem(at: f); self?.state.withLock { $0.daemons[id] = nil } }
                return try await inner.send(plain)
            }
            state.withLock { st in if st.daemons[id] != nil { st.daemons[id]?.task = t } }
            while state.withLock({ $0.daemons[id] != nil }) && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            if Task.isCancelled {
                if detaching { throw CancellationError() } // the call ends; the transfer doesn't
                t.cancel()
            }
            return try await t.value
        }

        func settleEarlier(key: String) async {
            while state.withLock({ $0.daemons.values.contains { $0.key == key } }) {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }

        func uploadLanded(key: String) { state.withLock { $0.landed.append(key) } }

        func cancelDetached(key: String) async {
            for d in state.withLock({ $0.daemons.values.filter { $0.key == key } }) { d.task?.cancel() }
        }
    }

    struct Env {
        let server: Fake, transport: DetachingFake, dir: URL, chunks: URL, storePath: String
        func stage(_ data: Data) throws -> String {
            let u = dir.appendingPathComponent("staged-\(UUID().uuidString)")
            try data.write(to: u)
            return u.path
        }
        func engine() async throws -> SyncEngine {
            let s = try StateStore(path: storePath)
            try await s.saveLibraries([LargeUploadTests.lib])
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: transport), transport: transport, accountToken: "x", retry: fast)
            let e = try await SyncEngine(client: c, store: s, deviceName: "Test Mac")
            await e.setBackgroundThreshold(4 << 20)
            await e.setChunkDirectory(chunks)
            return e
        }
        func chunkFiles() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: chunks.path)) ?? [] }
        func waitFor(_ what: String, _ cond: @Sendable () async throws -> Bool) async throws {
            for _ in 0..<1000 { if try await cond() { return }; try await Task.sleep(for: .milliseconds(10)) }
            Issue.record("timed out waiting for \(what)")
        }
    }

    static func withEnv(_ body: (Env) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("detached-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = Fake()
        let env = Env(server: server, transport: DetachingFake(server), dir: dir, chunks: dir.appendingPathComponent("chunks"),
                      storePath: dir.appendingPathComponent("state.db").path)
        try await body(env)
        #expect(server.with { $0.unhandled }.isEmpty, "\(server.with { $0.unhandled })")
    }

    static let big = LargeUploadTests.big // 10 MiB

    // the reaping seen on the Mac: the extension goes with a chunk under way. The chunk goes on, lands,
    // and the next launch continues after it (nothing sent twice), then commits; the chunk files go
    @Test func aChunkInFlightOutlivesTheExtension() async throws {
        try await Self.withEnv { env in
            // a server that takes 8 MiB chunks at most: the first chunk is 8 MiB, the second 2 MiB
            env.server.with { $0.holdFrom = 0; $0.maxChunk = 8 << 20 }
            let e = try await env.engine()
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                          mtime: nil, template: "tmpl-reap", background: true)
            try await env.waitFor("the first chunk in flight") { env.server.with { $0.putsStarted } >= 1 && env.transport.inFlight == 1 }
            #expect(env.chunkFiles().count == 1, "staged in the chunk directory")
            #expect(env.transport.state.withLock { $0.items } .last == item.id, "the transfer is the item's")

            // the system ends the extension: detach, then the engine's shutdown cancels the call
            env.transport.detaching = true
            await e.shutdown()
            try await env.waitFor("the entry to be left pending") { try await e.store.journal(states: JournalEntry.State.allCases).first?.state == .pending }
            #expect(env.transport.inFlight == 1, "the chunk is still in flight")
            #expect(env.server.with { $0.putsCancelled } == 0)
            #expect(env.chunkFiles().count == 1, "its file stays while it is read")

            // the chunk lands while no extension runs
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the chunk to land") { env.transport.inFlight == 0 }
            #expect(env.server.with { $0.putBytes } == 8 << 20)
            #expect(env.chunkFiles().isEmpty)

            // the next launch continues from the server's offset
            env.transport.detaching = false
            let again = try await env.engine()
            await again.recoverJournal()
            try await env.waitFor("the upload to land") { try await again.store.journal(states: JournalEntry.State.allCases).first?.state == .done }
            #expect(env.server.with { $0.putBytes } == Self.big.count, "nothing sent twice")
            #expect(env.server.with { $0.commits } == 1)
            #expect(env.server.with { $0.files["/film.mov"]?.id } == (try ContentHasher().hash(DataSource(Self.big)).fileID))
            #expect(env.chunkFiles().isEmpty)
            #expect(env.transport.state.withLock { $0.landed.count } == 1, "told the upload landed (the transfer log's chunk-dir line)")
            let done = try #require(try await again.store.journal(states: JournalEntry.State.allCases).first)
            #expect(done.sends == 2 && done.attempts == 1, "sends counts every launch; the reaped one gave its attempt back")
            let log = await again.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains { $0.contains("createFile sent (attempt 1, send 2)") }, "\(log)")
            #expect(log.contains { $0.contains("createFile continues at \(8 << 20) of \(Self.big.count) bytes") }, "\(log)")
        }
    }

    // reaped with the chunk still in flight at the next launch: the upload waits for it rather than send
    // the same offset beside it
    @Test func theNextLaunchWaitsForTheChunkInFlight() async throws {
        try await Self.withEnv { env in
            env.server.with { $0.holdFrom = 0; $0.maxChunk = 8 << 20 }
            let e = try await env.engine()
            _ = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                   mtime: nil, template: "tmpl-wait", background: true)
            try await env.waitFor("the first chunk in flight") { env.transport.inFlight == 1 }
            env.transport.detaching = true
            await e.shutdown()
            // the ended process's run is over before the next starts (one store, two engines here)
            try await env.waitFor("the entry to be left pending") { try await e.store.journal(states: JournalEntry.State.allCases).first?.state == .pending }
            env.transport.detaching = false
            let again = try await env.engine()
            let recovery = Task { await again.recoverJournal() }
            try await Task.sleep(for: .milliseconds(200))
            #expect(env.server.with { $0.putsStarted } == 1, "no second PUT while the first is in flight")
            env.server.with { $0.holdFrom = nil }
            await recovery.value
            try await env.waitFor("the upload to land") { try await again.store.journal(states: JournalEntry.State.allCases).first?.state == .done }
            #expect(env.server.with { $0.putBytes } == Self.big.count && env.server.with { $0.commits } == 1)
            #expect(env.server.with { $0.putsStarted } == 2)
        }
    }

    // rm of the file after a relaunch, its chunk still in flight from the earlier one: the transfer is
    // cancelled, the session dropped, nothing committed; the chunk file goes
    @Test func deleteStopsAChunkAnEarlierLaunchLeft() async throws {
        try await Self.withEnv { env in
            env.server.with { $0.holdFrom = 0 }
            let e = try await env.engine()
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                          mtime: nil, template: "tmpl-rm", background: true)
            try await env.waitFor("the chunk in flight") { env.transport.inFlight == 1 }
            env.transport.detaching = true
            await e.shutdown()
            // the ended process's run is over before the next starts (one store, two engines here)
            try await env.waitFor("the entry to be left pending") { try await e.store.journal(states: JournalEntry.State.allCases).first?.state == .pending }
            env.transport.detaching = false
            let again = try await env.engine()
            #expect(try await again.delete(item.id, baseContentVersion: item.contentVersion))
            try await env.waitFor("the transfer to stop") { env.transport.inFlight == 0 }
            #expect(env.server.with { $0.putsCancelled } == 1)
            #expect(env.server.with { $0.sessions.isEmpty && $0.deleted.count == 1 && $0.commits == 0 })
            let states = try await again.store.journal(states: JournalEntry.State.allCases).map(\.state)
            #expect(states == [.cancelled], "\(states)")
            #expect(env.chunkFiles().isEmpty)
        }
    }

    // rm while the extension runs: not detaching, the call's cancellation cancels the transfer too
    @Test func deleteDuringADetachedChunkCancelsIt() async throws {
        try await Self.withEnv { env in
            env.server.with { $0.holdFrom = 0 }
            let e = try await env.engine()
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                          mtime: nil, template: "tmpl-rm2", background: true)
            try await env.waitFor("the chunk in flight") { env.transport.inFlight == 1 }
            #expect(try await e.delete(item.id, baseContentVersion: item.contentVersion))
            try await env.waitFor("the transfer to stop") { env.transport.inFlight == 0 }
            #expect(env.server.with { $0.putsCancelled } == 1 && env.server.with { $0.commits } == 0)
            #expect(env.server.with { $0.sessions.isEmpty })
            #expect(env.chunkFiles().isEmpty)
        }
    }

    // detached chunks are as large as the server takes: one 10 MiB PUT on a default server
    @Test func detachedChunksUseTheServersLimit() async throws {
        try await Self.withEnv { env in
            let e = try await env.engine()
            _ = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                   mtime: nil, template: "tmpl-one", background: true)
            try await env.waitFor("the upload to land") { try await e.store.journal(states: JournalEntry.State.allCases).first?.state == .done }
            #expect(env.server.with { $0.putsStarted } == 1 && env.server.with { $0.putBytes } == Self.big.count)
            #expect(env.transport.state.withLock { $0.sent } == 1)
        }
    }

    // a write whose call is open (below the threshold) keeps its chunks in memory, in this process
    @Test func openCallsAreNotDetached() async throws {
        try await Self.withEnv { env in
            let e = try await env.engine()
            await e.setBackgroundThreshold(1 << 40)
            _ = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(Self.big),
                                   mtime: nil, template: "tmpl-open", background: true)
            #expect(env.server.with { $0.commits } == 1)
            #expect(env.transport.state.withLock { $0.sent } == 0)
        }
    }

    // MARK: pieces

    struct Bytes: UploadSource {
        let data: Data
        var size: Int64 { Int64(data.count) }
        func read(offset: Int64, count: Int) throws -> Data { data.subdata(in: Int(offset)..<min(data.count, Int(offset) + count)) }
    }

    @Test func chunkFilesAreWrittenNamedAndSwept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chunks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = Bytes(data: Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0) }))
        let key = DetachedTransfer.key(sessionID: "a-session")
        #expect(key.count == 20 && !key.contains("a-session"))
        let f = try ChunkFiles.write(src, offset: 1 << 20, count: (3 << 20) / 2, key: key, in: dir)
        #expect(try Data(contentsOf: f) == src.data.subdata(in: (1 << 20)..<((1 << 20) + (3 << 20) / 2)))
        let d = DetachedTransfer(key: key, itemID: nil)
        let parsed = try #require(DetachedTransfer.parse(d.taskDescription(file: f)))
        #expect(parsed.key == key && parsed.file == f.lastPathComponent)
        #expect(DetachedTransfer.parse("other") == nil && DetachedTransfer.parse(nil) == nil)
        #expect(DetachedTransfer.parse("sfp-chunk:k:../x.chunk") == nil)
        // a short source leaves no file
        #expect(throws: (any Error).self) { _ = try ChunkFiles.write(src, offset: 3 << 20, count: 10, key: key, in: dir) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
        #expect(ChunkFiles.usage(dir) == (1, Int64((3 << 20) / 2)))
        #expect(ChunkFiles.usage(dir.appendingPathComponent("none")) == (0, 0))
        // the sweep spares files in use and files newer than the process
        #expect(ChunkFiles.sweep(dir, keeping: [], before: Date.distantPast) == 0)
        #expect(ChunkFiles.sweep(dir, keeping: [f.lastPathComponent], before: Date.distantFuture) == 0)
        #expect(ChunkFiles.sweep(dir, keeping: [], before: Date.distantFuture) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func chunksInFlightAreSeenByTheApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("group-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(!ChunkFiles.inFlight(root: root, accountID: "acct"))
        _ = try ChunkFiles.write(Bytes(data: Data(count: 10)), offset: 0, count: 10, key: "k", in: ChunkFiles.directory(root: root, accountID: "acct"))
        #expect(ChunkFiles.inFlight(root: root, accountID: "acct"))
        #expect(!ChunkFiles.inFlight(root: root, accountID: "other"))
    }

    @Test func detachedTasksWaitAndCancel() async {
        let t = DetachedTasks()
        let cancelled = Mutex(0)
        t.track(1, key: "a", file: "a-0-x.chunk", cancel: { cancelled.withLock { $0 += 1 } })
        t.track(2, key: "b", file: "b-0-x.chunk", cancel: {})
        #expect(t.isActive(key: "a") && t.files == ["a-0-x.chunk", "b-0-x.chunk"])
        let start = ContinuousClock.now
        await t.waitUntilIdle(key: "a", timeout: .milliseconds(50), poll: .milliseconds(5))
        #expect(ContinuousClock.now - start >= .milliseconds(50), "bounded wait")
        #expect(t.cancel(key: "a") == 1 && cancelled.withLock { $0 } == 1)
        Task { try? await Task.sleep(for: .milliseconds(20)); _ = t.finished(1) }
        await t.waitUntilIdle(key: "a", timeout: .seconds(10), poll: .milliseconds(5))
        #expect(!t.isActive(key: "a") && t.isActive(key: "b") && t.count == 1)
        #expect(t.finished(2) == "b-0-x.chunk" && t.finished(2) == nil)
    }

    @Test func startupKeepsAnEarlierLaunchsDetachedTasks() {
        let s = StartedTasks()
        _ = s.start({ 1 }, id: { $0 })
        var cancelled: [Int] = []
        let n = s.cancelStale([1, 2, 3], id: { $0 }, adopt: { $0 == 3 }, cancel: { cancelled.append($0) })
        #expect(n == 1 && cancelled == [2])
    }

    // the app wakes the extension sooner while a chunk is in flight (each launch moves it a chunk on)
    @Test func wakeIsSoonerWhileAChunkIsInFlight() {
        let now = Date()
        let s = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 1, updated: now.addingTimeInterval(-25))
        #expect(!ExtensionWake.shouldWake(s, now: now, lastWake: nil))
        #expect(ExtensionWake.shouldWake(s, now: now, lastWake: nil, chunksInFlight: true))
        #expect(!ExtensionWake.shouldWake(s, now: now, lastWake: now.addingTimeInterval(-10), chunksInFlight: true))
        #expect(ExtensionWake.shouldWake(s, now: now, lastWake: now.addingTimeInterval(-31), chunksInFlight: true))
    }

    // the transports a client wraps pass detached chunks on; routing sends them to the background side
    @Test func wrappersPassDetachedChunksOn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("route-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bulk = DetachingFake(Fake())
        final class Plain: HTTPTransport, @unchecked Sendable {
            let n = Mutex(0)
            func send(_ r: HTTPRequest) async throws -> HTTPResponse { n.withLock { $0 += 1 }; return HTTPResponse(status: 200) }
        }
        let primary = Plain()
        let route = RoutingTransport(primary: primary, bulk: bulk)
        GuardedTransport(route, policy: OriginPolicy()).uploadLanded(key: "k")
        #expect(bulk.state.withLock { $0.landed } == ["k"], "wrappers pass it on")
        #expect(route.detaches && !RoutingTransport(primary: primary, bulk: Plain()).detaches)
        let guarded = GuardedTransport(route, policy: OriginPolicy())
        #expect(guarded.detaches)
        let f = try ChunkFiles.write(Bytes(data: Data(count: 10)), offset: 0, count: 10, key: "k", in: dir)
        var r = HTTPRequest(method: "PUT", url: home.appendingPathComponent("seafhttp/upload-session/tok-up"))
        r.bodyFile = f; r.detached = DetachedTransfer(key: "k", itemID: nil)
        _ = try await guarded.send(r)
        #expect(bulk.state.withLock { $0.sent } == 1 && primary.n.withLock { $0 } == 0)
        #expect(!FileManager.default.fileExists(atPath: f.path), "the transport removed the chunk")
        // refused before any transport: the file goes too
        let g = try ChunkFiles.write(Bytes(data: Data(count: 10)), offset: 0, count: 10, key: "k", in: dir)
        r.bodyFile = g; r.url = URL(string: "http://elsewhere.example.org/x")!
        await #expect(throws: (any Error).self) { _ = try await guarded.send(r) }
        #expect(!FileManager.default.fileExists(atPath: g.path))
    }

    @Test func sendsSurviveTheJournalRoundTrip() throws {
        var e = JournalEntry(kind: .createFile, itemID: .library(repo), repo: repo, path: "/x")
        e.sends = 7
        #expect(JournalEntry(row: e.row)?.sends == 7) // schema 11
    }
}
