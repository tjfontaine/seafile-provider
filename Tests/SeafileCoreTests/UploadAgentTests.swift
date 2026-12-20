import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Uploads run by the app (ARCHITECTURE.md; a trial Mac on macOS 27.4, 2026-12-20): a registered background
/// transfer did not keep the extension running, so writes answered early moved about 1.1 MB/s on a 4 MB/s
/// link. The menu-bar app now uploads them from the shared journal (UploadAgent), under a lease neither
/// process can take from the other while it is live; the extension finishes what the app landed, stops
/// what it is asked to (delete, trash, rename), and uploads them itself when no app is running.
///
/// Two StateStores on one file stand for the two processes, against `LargeUploadTests.FakeSeafile`.
@Suite(.serialized, .timeLimit(.minutes(2))) struct UploadAgentTests {
    typealias Fake = LargeUploadTests.FakeSeafile
    static let big = LargeUploadTests.big // 10 MiB

    struct Env {
        let server: Fake, engine: SyncEngine, agent: UploadAgent, dir: URL, storePath: String
        func stage(_ data: Data) throws -> String {
            let u = dir.appendingPathComponent("staged-\(UUID().uuidString)")
            try data.write(to: u)
            return u.path
        }
        func entries() async throws -> [JournalEntry] { try await engine.store.journal(states: JournalEntry.State.allCases) }
        func waitFor(_ what: String, tick: Bool = true, _ cond: @Sendable () async throws -> Bool) async throws {
            for _ in 0..<1000 {
                if tick { await agent.tick() }
                if try await cond() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("timed out waiting for \(what)")
        }
        func create(_ name: String = "film.mov", template: String) async throws -> ProviderItem {
            try await engine.create(in: .library(repo), name: name, isDirectory: false, stagedFile: try stage(UploadAgentTests.big),
                                    mtime: nil, template: template, background: true)
        }
    }

    static func client(_ server: Fake) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: server), transport: server, accountToken: "x", retry: fast)
    }

    static func withEnv(_ body: (Env) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = Fake()
        let path = dir.appendingPathComponent("state.db").path
        let s = try StateStore(path: path)
        try await s.saveLibraries([LargeUploadTests.lib])
        let engine = try await SyncEngine(client: client(server), store: s, deviceName: "Test Mac")
        await engine.setBackgroundThreshold(4 << 20)
        // the app's own connection to the same file
        let agent = UploadAgent(client: client(server), store: try StateStore(path: path), deviceName: "Test Mac")
        await agent.setTimings(renew: .milliseconds(20), retry: .milliseconds(20))
        do { try await body(Env(server: server, engine: engine, agent: agent, dir: dir, storePath: path)) } catch {
            Issue.record("requests this fake does not serve: \(server.with { $0.unhandled })")
            throw error
        }
        await agent.stop()
        #expect(server.with { $0.unhandled }.isEmpty, "\(server.with { $0.unhandled })")
    }

    // the app is running: the extension answers and leaves the upload to it; the app sends it in one
    // large chunk and commits; the extension's next working-set answer reports the item uploaded
    @Test func theAppUploadsAndTheExtensionFinishes() async throws {
        try await Self.withEnv { env in
            await env.agent.tick() // the app's heartbeat
            #expect(await UploadAgent.appIsRunning(env.engine.store))
            env.server.with { $0.holdFrom = 0 }
            let anchor = try await env.engine.currentAnchor()
            let item = try await env.create(template: "tmpl-app")
            #expect(item.hasLocalChanges)
            try await Task.sleep(for: .milliseconds(100))
            #expect(env.server.with { $0.putsStarted } == 0, "the extension sent nothing")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            #expect(await env.agent.running == 1)
            let p = await env.agent.progress()
            #expect(p.files.count == 1 && p.bytesLeft == Int64(Self.big.count) && p.files[0].running && p.line == "Uploading 1 file, \(ByteCountFormatter.string(fromByteCount: Int64(Self.big.count), countStyle: .file)) left")
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the app's upload to land") { try await env.engine.store.uploadLease(env.entries()[0].opID)?.handoff == "landed" }
            #expect(env.server.with { $0.putsStarted } == 1 && env.server.with { $0.putBytes } == Self.big.count, "one 10 MiB chunk")
            #expect(env.server.with { $0.commits } == 1)
            #expect(await env.agent.progress().files.isEmpty == false, "still open until the extension finishes it")

            guard case .changes(let up, _, _, _) = try await env.engine.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(up.contains { $0.id == item.id && !$0.hasLocalChanges })
            #expect(try await env.entries().map(\.state) == [.done])
            #expect(try await env.engine.store.uploadLeases().isEmpty)
            #expect(await env.agent.progress().files.isEmpty)
            let log = await env.engine.diagnostics.recent().compactMap(\.publicText)
            // "left to the app" only once the extension's 500 ms recheck sees the app's lease, which a slow
            // runner can skip (the write landed first, macOS CI on 4bdf21b); never uploaded here
            #expect(!log.contains { $0.contains("uploading here") }, "\(log)")
            #expect(log.contains { $0.contains("uploaded by the app; finished here") }, "\(log)")
            await env.agent.tick()
            #expect(env.server.with { $0.commits } == 1, "never sent again")
        }
    }

    // rm while the app uploads: the extension asks the app to stop, the app lets go, the session goes,
    // nothing is committed and the entry is closed; the app never reopens it
    @Test func deleteWhileTheAppUploadsStopsIt() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0 }
            let item = try await env.create(template: "tmpl-rm")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            #expect(try await env.engine.delete(item.id, baseContentVersion: item.contentVersion))
            #expect(env.server.with { $0.putsCancelled } == 1)
            #expect(env.server.with { $0.sessions.isEmpty && $0.commits == 0 })
            #expect(try await env.entries().map(\.state) == [.cancelled])
            try await env.waitFor("the app's run to end") { await env.agent.running == 0 }
            #expect(try await env.entries().map(\.state) == [.cancelled], "not brought back")
            env.server.with { $0.holdFrom = nil }
            for _ in 0..<10 { await env.agent.tick() }
            #expect(env.server.with { $0.commits } == 0)
            let log = await env.engine.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains { $0.contains("taken back from the app") }, "\(log)")
        }
    }

    // a rename while the app uploads: the app stops, the create is aimed at the new name, and the app
    // sends it there
    @Test func renameWhileTheAppUploadsRetargetsIt() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0 }
            let item = try await env.create(template: "tmpl-ren")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            let renamed = try await env.engine.move(item.id, toParent: .library(repo), newName: "renamed.mov")
            #expect(renamed.filename == "renamed.mov" && renamed.hasLocalChanges)
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the upload to land") {
                if let id = try await env.entries().first?.opID, try await env.engine.store.uploadLease(id)?.handoff == "landed" {
                    _ = try await env.engine.changes(after: try await env.engine.currentAnchor())
                }
                return try await env.entries().first?.state == .done
            }
            #expect(env.server.with { Set($0.files.keys) } == ["/renamed.mov"])
            #expect(await env.engine.item(item.id)?.hasLocalChanges == false)
        }
    }

    // the app died mid-upload: its lease runs out and its heartbeat goes stale; the extension's recovery
    // finishes the write from the server's offset (the fallback)
    @Test func theExtensionTakesOverWhenTheAppIsGone() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.holdFrom = 8 << 20; $0.maxChunk = 8 << 20 }
            _ = try await env.create(template: "tmpl-dead")
            try await env.waitFor("the app's second PUT") { env.server.with { $0.putsStarted } == 2 }
            await env.agent.stop() // the app process ends: its run stops where it is
            let op = try #require(try await env.entries().first?.opID)
            // and as if it had been killed: an old heartbeat, a lease that ran out
            try await env.engine.store.setMeta(UploadAgent.heartbeatKey, String(Date().addingTimeInterval(-60).timeIntervalSinceReferenceDate))
            #expect(try await env.engine.store.claimUpload(op, owner: "app:dead", until: Date().addingTimeInterval(-1)))
            #expect(await !UploadAgent.appIsRunning(env.engine.store))
            env.server.with { $0.holdFrom = nil }
            await env.engine.recoverJournal()
            try await env.waitFor("the extension to finish it", tick: false) { try await env.entries().first?.state == .done }
            #expect(env.server.with { $0.putBytes } == Self.big.count, "continued from the server's offset")
            #expect(env.server.with { $0.commits } == 1)
        }
    }

    // no app: the extension uploads as before, under its own lease, which the app can't take
    @Test func withoutTheAppTheExtensionUploads() async throws {
        try await Self.withEnv { env in
            env.server.with { $0.holdFrom = 0 }
            _ = try await env.create(template: "tmpl-noapp")
            try await env.waitFor("the extension's PUT", tick: false) { env.server.with { $0.putsStarted } == 1 }
            let op = try #require(try await env.entries().first?.opID)
            #expect(try await env.engine.store.uploadLease(op)?.owner.hasPrefix("ext:") == true)
            await env.agent.tick() // the app starts now: the write is the extension's
            #expect(await env.agent.running == 0)
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the upload to land", tick: false) { try await env.entries().first?.state == .done }
            #expect(env.server.with { $0.commits } == 1 && env.server.with { $0.putsStarted } == 2, "8 MiB chunks in the extension")
            #expect(try await env.engine.store.uploadLeases().isEmpty)
        }
    }

    // a trial Mac (3a1786e): rm of one of two files the app was sending stopped both, resent both, and the
    // take-back came 9-10 s after the delete. Now: only that write stops, within about a second, it is
    // never started again, its session is DELETEd on the server, and the other one goes on to land
    @Test func deleteOfOneOfTwoStopsOnlyThatOnePromptly() async throws {
        try await Self.withEnv { env in
            await env.agent.setTimings(renew: .seconds(2), retry: .milliseconds(20)) // the app's real cadence
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0 }
            let one = try await env.create("one.mov", template: "tmpl-one")
            _ = try await env.create("two.mov", template: "tmpl-two")
            try await env.waitFor("both PUTs") { env.server.with { $0.putsStarted } == 2 }
            let start = ContinuousClock.now
            #expect(try await env.engine.delete(one.id, baseContentVersion: one.contentVersion))
            #expect(ContinuousClock.now - start < .seconds(2), "taken back in \(ContinuousClock.now - start)")
            #expect(env.server.with { $0.putsCancelled } == 1, "the other upload goes on")
            #expect(await env.agent.running == 1)
            #expect(env.server.with { $0.deleted.count } == 1, "the deleted write's session is DELETEd")
            for _ in 0..<5 { await env.agent.tick(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(env.server.with { $0.putsStarted } == 2, "the deleted write is not started again")
            env.server.with { $0.holdFrom = nil }
            try await env.waitFor("the other to land") {
                if let id = try await env.entries().first(where: { $0.path == "/two.mov" })?.opID,
                   try await env.engine.store.uploadLease(id)?.handoff == "landed" {
                    _ = try await env.engine.changes(after: try await env.engine.currentAnchor())
                }
                return try await env.entries().first(where: { $0.path == "/two.mov" })?.state == .done
            }
            #expect(env.server.with { Set($0.files.keys) } == ["/two.mov"])
            #expect(try await env.entries().first(where: { $0.path == "/one.mov" })?.state == .cancelled)
        }
    }

    // a rename while the app sends it: the app lets go at once and takes the write again at its new name
    // at its next tick (it waited ~25 s on the trial Mac)
    @Test func aRenameIsHandedBackToTheAppPromptly() async throws {
        try await Self.withEnv { env in
            await env.agent.setTimings(renew: .seconds(2), retry: .milliseconds(20))
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0 }
            let item = try await env.create(template: "tmpl-ren2")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            let start = ContinuousClock.now
            _ = try await env.engine.move(item.id, toParent: .library(repo), newName: "renamed.mov")
            #expect(ContinuousClock.now - start < .seconds(2))
            let op = try #require(try await env.entries().first?.opID)
            let lease = try await env.engine.store.uploadLease(op)
            #expect(lease?.handoff == nil, "the hold ended")
            try await env.waitFor("the app's PUT at the new name") { env.server.with { $0.putsStarted } == 2 }
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    // the app quit (its heartbeat removed): the extension uploads a new write itself at once
    @Test func afterTheAppQuitsTheExtensionUploads() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            await env.agent.stop()
            #expect(await !UploadAgent.appIsRunning(env.engine.store))
            _ = try await env.create(template: "tmpl-quit")
            try await env.waitFor("the upload to land", tick: false) { try await env.entries().first?.state == .done }
        }
    }

    // a heartbeat still fresh from an app that no longer takes writes (quit without stopping, hung): the
    // extension waits a few seconds for it, then uploads the write itself (3a1786e left it "to the app")
    @Test func aFreshHeartbeatWithNoTakerIsPassedOver() async throws {
        try await Self.withEnv { env in
            await env.engine.setAppTakeWait(.milliseconds(300))
            await env.agent.tick() // a heartbeat, then the app ticks no more
            #expect(await UploadAgent.appIsRunning(env.engine.store))
            _ = try await env.create(template: "tmpl-stale")
            try await env.waitFor("the extension to upload it", tick: false) { try await env.entries().first?.state == .done }
            let log = await env.engine.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains { $0.contains("the app didn't take it") }, "\(log)")
        }
    }

    // failures in the app: retried with backoff, attempts as in the extension
    @Test func theAppRetries() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.failPuts = 2 }
            _ = try await env.create(template: "tmpl-retry")
            try await env.waitFor("the app's upload to land") { env.server.with { $0.commits } == 1 }
            let e = try #require(try await env.entries().first)
            #expect(e.sends == 3 && e.attempts == 3)
        }
    }

    // rm while the app uploads, its DELETE lost: the app's sweep drops the session on the server
    @Test func theAppSweepsSessionsLeftOnTheServer() async throws {
        try await Self.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0; $0.failDeletes = 1 }
            let item = try await env.create(template: "tmpl-sweep")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            #expect(try await env.engine.delete(item.id, baseContentVersion: item.contentVersion))
            #expect(env.server.with { $0.sessions.count } == 1)
            await env.agent.setSweptAt(nil)
            await env.agent.tick()
            #expect(env.server.with { $0.sessions.isEmpty })
            #expect(try await env.engine.store.abandonedSessions().isEmpty)
            #expect(env.server.with { $0.commits } == 0)
        }
    }

    @Test func leasesAreExclusive() async throws {
        let s = try StateStore(path: nil)
        let now = Date()
        #expect(try await s.claimUpload("op", owner: "a", until: now.addingTimeInterval(30), now: now))
        #expect(try await !s.claimUpload("op", owner: "b", until: now.addingTimeInterval(30), now: now), "live: not taken")
        #expect(try await s.claimUpload("op", owner: "a", until: now.addingTimeInterval(60), now: now), "renewed by its holder")
        #expect(try await s.claimUpload("op", owner: "b", until: now.addingTimeInterval(200), now: now.addingTimeInterval(61)), "ran out: taken")
        try await s.markUploadLanded("op", owner: "b", now: now)
        #expect(try await !s.claimUpload("op", owner: "c", until: now.addingTimeInterval(500), now: now.addingTimeInterval(400)), "landed: for the extension")
        try await s.releaseUpload("op", owner: "b")
        #expect(try await s.uploadLease("op")?.handoff == "landed", "release keeps the landed message")
        try await s.dropUploadLease("op")
        #expect(try await s.uploadLease("op") == nil)
        #expect(try await s.claimUpload("op2", owner: "a", until: now.addingTimeInterval(30), now: now))
        try await s.requestUploadCancel("op2")
        #expect(try await s.uploadLease("op2")?.handoff == "cancel")
        try await s.releaseUpload("op2", owner: "a")
        // let go under a cancel: the row stays, held by no one, so neither process starts it again until
        // the extension has settled it (a trial Mac, 3a1786e: the app's next tick resent a deleted write)
        let y = try #require(try await s.uploadLease("op2"))
        #expect(y.owner == StateStore.yieldedOwner && y.handoff == "cancel" && !y.live(at: now))
        #expect(try await !s.claimUpload("op2", owner: "a", until: now.addingTimeInterval(30), now: now), "not restarted by the app")
        #expect(try await !s.claimUpload("op2", owner: "ext", until: now.addingTimeInterval(30), now: now))
        try await s.dropUploadLease("op2")
        #expect(try await s.uploadLease("op2") == nil)
        // the extension's hold: a row made when there is none, and a cancel on a live lease
        try await s.holdUpload("op3")
        #expect(try await s.uploadLease("op3")?.handoff == "cancel")
        #expect(try await !s.claimUpload("op3", owner: "a", until: now.addingTimeInterval(30), now: now))
        #expect(try await s.claimUpload("op4", owner: "a", until: now.addingTimeInterval(30), now: now))
        try await s.holdUpload("op4")
        #expect(try await s.uploadLease("op4").map { $0.owner == "a" && $0.handoff == "cancel" } == true)
        try await s.markUploadLanded("op5", owner: "a", now: now) // no row: nothing
        #expect(try await s.claimUpload("op5", owner: "a", until: now.addingTimeInterval(30), now: now))
        try await s.markUploadLanded("op5", owner: "a", now: now)
        try await s.holdUpload("op5")
        #expect(try await s.uploadLease("op5")?.handoff == "landed", "a landing is never turned into a cancel")
    }

    @Test func runUpdatesNeverReopenAClosedEntry() async throws {
        let s = try StateStore(path: nil)
        var e = JournalEntry(kind: .createFile, itemID: .library(repo), repo: repo, path: "/x")
        try await s.journalInsert(e)
        e.state = .cancelled
        try await s.journalUpdate(e)
        var run = e
        run.state = .pending; run.attempts = 3
        try await s.journalRunUpdate(run)
        #expect(try await s.journalEntry(e.opID)?.state == .cancelled)
    }
}
