import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Pause, eviction and disk space (ARCHITECTURE.md), from an incident on a trial Mac (macOS 26.6, build
/// 88): one Finder request started a recursive download of a ~300 GB folder at up to 111 MB/s, nothing in
/// the app could stop it, Finder offered no Remove Download and evicting a downloaded file failed.
@Suite(.serialized, .timeLimit(.minutes(2))) struct PauseAndSpaceTests {
    /// A server holding one file of `blocks` blocks of 1 MiB: pack-fs, block-map and the blocks. Block
    /// downloads from `holdFrom` on wait until it is cleared.
    final class Downloads: HTTPTransport, @unchecked Sendable {
        struct State { var holdFrom: Int?; var blocksServed = 0; var unhandled: [String] = [] }
        let state = Mutex(State())
        func with<T>(_ f: (inout State) -> T) -> T { state.withLock { f(&$0) } }
        let blocks: [Data]
        let ids: [String]
        let file: FileObject
        let fileID: ObjectID
        init(blocks n: Int) {
            // one pattern, made once (a 20-block file made per byte was slow enough to delay timing tests on
            // CI), with each block's index in its first bytes so every block differs
            let base = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
            blocks = (0..<n).map { i in var d = base; d[0] = UInt8(truncatingIfNeeded: i); d[1] = UInt8(truncatingIfNeeded: i >> 8); d[2] = 0xB1; return d }
            ids = blocks.map { SHA1.objectID($0).hex }
            file = FileObject(size: Int64(n << 20), blockIDs: blocks.map { SHA1.objectID($0) })
            fileID = SHA1.objectID(FSObject.file(file).canonicalJSON())
        }
        var contents: Data { blocks.reduce(into: Data()) { $0.append($1) } }

        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            if let p = pong(r) ?? ClientBehaviourTests.syncToken(r) { return p }
            let path = r.url.rawPath
            if path.hasSuffix("/pack-fs/") {
                let raw = try Zlib.deflate(FSObject.file(file).canonicalJSON())
                var out = Data(fileID.hex.utf8)
                out.append(contentsOf: withUnsafeBytes(of: UInt32(raw.count).bigEndian, Array.init))
                out.append(raw)
                return HTTPResponse(status: 200, body: out)
            }
            if path.contains("/block-map/") {
                return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: blocks.map { $0.count }))
            }
            if let i = path.range(of: "/block/").map({ String(path[$0.upperBound...]) }), let k = ids.firstIndex(of: i) {
                while let h = with({ $0.holdFrom }), k >= h { try await Task.sleep(for: .milliseconds(5)) }
                with { $0.blocksServed += 1 }
                return HTTPResponse(status: 200, body: blocks[k])
            }
            // a create's name check lists its folder (async, after the call), and the engine may probe the server; this fake serves downloads only
            if r.method == "GET", path.hasSuffix("/dir/") || path.hasSuffix("/server-info/") { throw Down() } // and a capability probe
            with { $0.unhandled.append("\(r.method) \(path)") }
            throw Down()
        }
    }

    struct Env {
        let server: Downloads, engine: SyncEngine, id: ItemID, dir: URL
        func out(_ name: String = "fetched") -> URL { dir.appendingPathComponent(name) }
    }

    static func withEnv(blocks: Int = 4, _ body: (Env) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = Downloads(blocks: blocks)
        let rec = ItemRecord(id: .mint(), repo: repo, parent: .library(repo), path: "/big.bin",
                             entry: DirentSnapshot(Dirent(id: server.fileID, mode: Dirent.fileMode, mtime: 1, name: "big.bin", size: server.file.size)),
                             dirty: false)
        let e = try await LifecycleFixTests.engine(server, records: [rec])
        // a roomy disk unless a test says otherwise
        await e.setDiskReading({ _ in DiskReading(available: 1 << 40, total: 2 << 40) })
        try await body(Env(server: server, engine: e, id: rec.id, dir: dir))
        #expect(server.with { $0.unhandled }.isEmpty, "\(server.with { $0.unhandled })")
    }

    static func waitFor(_ what: String, _ cond: @Sendable () async throws -> Bool) async throws {
        for _ in 0..<1000 { if try await cond() { return }; try await Task.sleep(for: .milliseconds(5)) }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: pause

    @Test func thePauseFlagHoldsAcrossLaunches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!SyncPause(directory: dir).isPaused && SyncPause(directory: dir).since() == nil)
        try SyncPause(directory: dir).set(true, now: now)
        // another process (the extension), or the app after a restart
        #expect(SyncPause(directory: dir).isPaused)
        #expect(SyncPause(directory: dir).since() == now)
        try SyncPause(directory: dir).set(false)
        #expect(!SyncPause(directory: dir).isPaused)
        try SyncPause(directory: dir).set(false) // twice is fine
    }

    @Test func pausedIsReportedAsAnOutageTheSystemWaitsOut() {
        #expect(ProviderErrors.classify(EngineError.paused) == .paused)
        #expect(ProviderErrors.isTransient(.paused))
        #expect(WriteFailure.of(EngineError.paused) == .unreachable) // a paused write keeps its attempts
        #expect(ProviderErrors.classify(EngineError.lowDiskSpace) == .outOfSpace)
        #expect(!ProviderErrors.isTransient(.outOfSpace))
    }

    // Mac results for 081c225: with Pause on, opening a file that wasn't downloaded hung 9 s and timed out.
    // Now, as in iCloud Drive: what the system fetches by itself is refused at once (a plain error, not
    // an outage), a file someone opens comes down, a run of whole files stops after a few, and a write
    // is journalled and answered early, sent after Resume
    @Test func pausedLetsOpenedFilesThroughAndHoldsTheRest() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            await e.setPaused(true)
            await #expect(throws: EngineError.pausedFetch) { _ = try await e.fetchContents(env.id, to: env.out("sys"), asker: .system) }
            #expect(env.server.with { $0.blocksServed } == 0)
            #expect(ProviderErrors.classify(EngineError.pausedFetch) == .pausedFetch)
            #expect(!ProviderErrors.isTransient(.pausedFetch), "an immediate failure, not an outage")
            // opened by a person: downloaded, partial reads too
            _ = try await e.fetchContents(env.id, to: env.out("a"))
            #expect(try Data(contentsOf: env.out("a")) == env.server.contents)
            _ = try await e.fetchPartial(env.id, range: 0..<10, to: env.out("p"))
            // a burst of whole files (a folder downloaded): the fourth in 30 s waits for Resume
            _ = try await e.fetchContents(env.id, to: env.out("b"))
            _ = try await e.fetchContents(env.id, to: env.out("c"))
            await #expect(throws: EngineError.pausedFetch) { _ = try await e.fetchContents(env.id, to: env.out("d")) }
            // a write: answered early, nothing sent while paused
            let staged = env.dir.appendingPathComponent("staged")
            try Data("hello".utf8).write(to: staged)
            let made = try await e.create(in: .library(repo), name: "new.txt", isDirectory: false, stagedFile: staged.path, mtime: nil, background: true)
            #expect(made.hasLocalChanges)
            let open = try await e.store.journal(states: [.pending])
            #expect(open.count == 1 && open[0].answeredEarly)
            let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: nil, active: 0)
            #expect(s.state == .paused)
            #expect(s.pausedRefusals == 2, "the system's fetch and the fourth whole file")
            #expect(!env.server.with { $0.unhandled }.contains { $0.hasPrefix("POST") || $0.contains("upload") }, "nothing sent while paused")
            await e.setPaused(false)
            _ = try await e.fetchContents(env.id, to: env.out("d"))
            #expect(try Data(contentsOf: env.out("d")) == env.server.contents)
            await e.setPaused(true) // the upload isn't served by this fake: held again before it starts
        }
    }

    // Mac results for 5ddf70f: Finder showed only error -36; the person is told once per pause
    @Test func pausedRefusalNotifiesOncePerPause() {
        var p = NotificationPolicy()
        func snap(_ state: StatusSnapshot.State, _ n: Int?) -> StatusSnapshot { StatusSnapshot(accountID: "a", state: state, pausedRefusals: n) }
        _ = p.update(accountID: "a", accountName: "A", snapshot: snap(.upToDate, nil)) // baseline
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap(.paused, nil)).isEmpty)
        let n = p.update(accountID: "a", accountName: "A", snapshot: snap(.paused, 1))
        #expect(n.count == 1 && n[0].kind == .pausedDownloads && n[0].body == "Seafile is paused; some files will download after Resume.")
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap(.paused, 4)).isEmpty, "once per pause")
        _ = p.update(accountID: "a", accountName: "A", snapshot: snap(.upToDate, nil))
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap(.paused, 1)).count == 1, "the next pause tells again")
        // an older saved policy still decodes
        let old = #"{"seen":{},"signedOutNotified":[],"waitingCopies":{},"waitingSince":{},"waitingItem":{}}"#
        #expect((try? JSONDecoder().decode(NotificationPolicy.self, from: Data(old.utf8))) != nil)
    }

    @Test func pausedFetchesAdmitASmallBurstOfPeople() {
        #expect(PausedFetches.admits(asker: .person, startedInWindow: 0, inFlight: 0))
        #expect(!PausedFetches.admits(asker: .system, startedInWindow: 0, inFlight: 0))
        #expect(!PausedFetches.admits(asker: .person, startedInWindow: PausedFetches.burst, inFlight: 0))
        #expect(!PausedFetches.admits(asker: .person, startedInWindow: 0, inFlight: PausedFetches.inFlight))
    }

    // Pause during a download: it stops at its next block, the half-written file goes, nothing is left
    // registered; the menu showed it while it ran
    @Test func pauseStopsARunningDownload() async throws {
        try await Self.withEnv(blocks: 6) { env in
            env.server.with { $0.holdFrom = 2 }
            let e = env.engine, id = env.id, url = env.out()
            let fetch = Task { try await e.fetchContents(id, to: url, maxInFlight: 2) }
            try await Self.waitFor("two blocks") { env.server.with { $0.blocksServed } == 2 }
            try await Self.waitFor("the progress") { await e.downloadProgress()?.bytesLeft == Int64(4 << 20) }
            let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: nil, active: 1)
            #expect(s.downloads == DownloadProgress(files: 1, bytesLeft: Int64(4 << 20)))
            #expect(s.line().contains("Downloading 1 file, \(ByteCountFormatter.string(fromByteCount: Int64(4 << 20), countStyle: .file)) left"))
            await e.setPaused(true)
            env.server.with { $0.holdFrom = nil }
            await #expect(throws: EngineError.pausedFetch) { _ = try await fetch.value }
            #expect(env.server.with { $0.blocksServed } <= 4, "at most the blocks already asked for")
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(await e.downloadProgress() == nil)
        }
    }

    // Pause during a large upload answered early: the PUT under way stops, the write stays open, the
    // session is kept (no DELETE); Resume continues it to the end
    @Test func pauseStopsABackgroundUploadAndResumeFinishesIt() async throws {
        try await LargeUploadTests.withEnv { env in
            let e = env.engine
            env.server.with { $0.holdFrom = 0 }
            let item = try await e.create(in: .library(repo), name: "film.mov", isDirectory: false, stagedFile: try env.stage(LargeUploadTests.big),
                                          mtime: nil, template: "tmpl-pause", background: true)
            try await env.waitFor("the first PUT") { env.server.with { $0.putsStarted } == 1 }
            await e.setPaused(true)
            try await env.waitFor("the PUT to stop") { env.server.with { $0.putsCancelled } == 1 }
            try await env.waitFor("the run to end") { await e.backgroundRuns.isEmpty }
            #expect(try await env.entries().map(\.state).allSatisfy { [.pending, .sent].contains($0) })
            #expect(env.server.with { $0.deleted }.isEmpty, "the session is kept for Resume")
            env.server.with { $0.holdFrom = nil }
            try await Task.sleep(for: .milliseconds(100))
            #expect(env.server.with { $0.commits } == 0, "nothing runs while paused")
            await e.setPaused(false)
            try await env.waitFor("the upload to land") { try await env.entries().first?.state == .done }
            #expect(env.server.with { $0.commits } == 1)
            #expect(await e.item(item.id)?.hasLocalChanges == false)
        }
    }

    // the app's uploads stop on Pause and start again on Resume
    @Test func theAppsUploadsPauseAndResume() async throws {
        try await UploadAgentTests.withEnv { env in
            await env.agent.tick()
            env.server.with { $0.holdFrom = 0 }
            _ = try await env.create(template: "tmpl-app-pause")
            try await env.waitFor("the app's PUT") { env.server.with { $0.putsStarted } == 1 }
            await env.agent.setPaused(true)
            #expect(await env.agent.running == 0)
            #expect(try await env.entries().first.map { [.pending, .sent].contains($0.state) } == true)
            let p = await env.agent.progress()
            #expect(p.line?.hasPrefix("1 file to upload") == true, "\(p.line ?? "nil")")
            env.server.with { $0.holdFrom = nil }
            for _ in 0..<5 { await env.agent.tick() }
            #expect(env.server.with { $0.putsStarted } == 1, "nothing starts while paused")
            await env.agent.setPaused(false)
            try await env.waitFor("the app to land it") { try await env.engine.store.uploadLease(env.entries()[0].opID)?.handoff == "landed" }
        }
    }

    // MARK: disk space

    @Test func theMarginIsATenthAtMost20GB() {
        #expect(DiskGuard.margin(total: 100_000_000_000) == 10_000_000_000)
        #expect(DiskGuard.margin(total: 500_000_000_000) == 20_000_000_000)
        #expect(DiskGuard.margin(total: 2_000_000_000_000) == 20_000_000_000)
        let disk = DiskReading(available: 300_000_000_000, total: 1_000_000_000_000)
        #expect(DiskGuard.check(disk, needed: 270_000_000_000) == nil)
        // the incident: ~300 GB asked for on a disk without it
        #expect(DiskGuard.check(disk, needed: 290_000_000_000)?.margin == 20_000_000_000)
    }

    // a download that would leave less than the margin is refused before a byte comes; the row says so
    // with sizes and offers Free Up Space; once there is room the same download goes and the row clears
    @Test func aDownloadThatWouldFillTheDiskIsRefused() async throws {
        try await Self.withEnv { env in
            let e = env.engine
            // 100 MiB disk: 10 MiB margin; 13 MiB free and 4 MiB asked for leaves 9
            await e.setDiskReading({ _ in DiskReading(available: 13 << 20, total: 100 << 20) })
            await #expect(throws: EngineError.lowDiskSpace) { _ = try await e.fetchContents(env.id, to: env.out()) }
            #expect(env.server.with { $0.blocksServed } == 0)
            let low = try #require(await e.lowDiskSpace())
            #expect(low.available == 13 << 20 && low.needed == 4 << 20 && low.margin == 10 << 20)
            let rows = try await e.needsALook().filter { $0.kind == .lowDiskSpace }
            #expect(rows.count == 1 && rows[0].id == NeedsALookItem.lowDiskID)
            #expect(rows[0].actions == [.freeUpSpace, .markResolved])
            #expect(rows[0].headline.hasPrefix("Downloads stopped: this Mac is low on space."))
            let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: nil, active: 0)
            #expect(s.lowDiskSpace == true && s.line().contains("Downloads stopped: low on space"))
            #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: s.needsALook.count, states: [s.state]) == .needsALook)

            await e.setDiskReading({ _ in DiskReading(available: 50 << 20, total: 100 << 20) })
            _ = try await e.fetchContents(env.id, to: env.out())
            #expect(try Data(contentsOf: env.out()) == env.server.contents)
            #expect(await e.lowDiskSpace() == nil)
            #expect(try await e.needsALook().filter { $0.kind == .lowDiskSpace }.isEmpty)
        }
    }

    // the disk fills while a download runs (another program, or other downloads): it stops at the next
    // look, the half-written file goes; Mark as Resolved clears the row
    @Test func aDownloadStopsWhenTheDiskFillsUp() async throws {
        try await Self.withEnv(blocks: 6) { env in
            let e = env.engine
            let free = Mutex(Int64(60 << 20))
            await e.setDiskReading({ _ in DiskReading(available: free.withLock { $0 }, total: 100 << 20) }, recheckEvery: 1 << 20)
            env.server.with { $0.holdFrom = 2 }
            let id = env.id, url = env.out()
            let fetch = Task { try await e.fetchContents(id, to: url, maxInFlight: 2) }
            try await Self.waitFor("two blocks") { env.server.with { $0.blocksServed } == 2 }
            free.withLock { $0 = 12 << 20 } // 4 MiB still to come: 8 MiB would be left, under the 10 MiB margin
            env.server.with { $0.holdFrom = nil }
            await #expect(throws: EngineError.lowDiskSpace) { _ = try await fetch.value }
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(await e.lowDiskSpace() != nil)
            try await e.dismiss(try #require(try await e.needsALook().first { $0.kind == .lowDiskSpace }))
            #expect(await e.lowDiskSpace() == nil)
        }
    }

    // MARK: eviction

    // Mac results for 081c225: 23 of 24 freed showed as a warning listing three guesses; the 24th said
    // only "NSCocoaErrorDomain 256"
    @Test func freeUpSpaceNamesTheLibraryAndTheOneReason() {
        typealias L = EvictionSummary.Library
        var s = EvictionSummary([L("A", .freed), L("B", .freed)], bytesFreed: 3_200_000_000)
        #expect(s.level == .success)
        #expect(s.sentence == "Freed 3.2 GB in 2 libraries. Freed files stay on the server.")
        // one reason per library, from what applied; unknown said plainly with its code
        s = EvictionSummary([L("A", .freed), L("Work", .busy), L("Old", .failed("NSCocoaErrorDomain 256"))])
        #expect(s.level == .info)
        #expect(s.sentence == "Freed up space in 1 library; Work: busy syncing, try again in a minute; Old: macOS didn't say why (NSCocoaErrorDomain 256). Freed files stay on the server.")
        #expect(!s.sentence.contains("open in an app"), "no list of guesses")
        // nothing freed: the only case that is a problem
        s = EvictionSummary([L("Work", .keptChanges)])
        #expect(s.level == .problem && s.sentence == "Seafile couldn't free up space. Work: has changes not yet uploaded.")
        #expect(s.notice(accountID: "a").kind == .spaceNotFreed)
        #expect(EvictionSummary([L("A", .freed)]).notice(accountID: "a").kind == .spaceFreed)
        #expect(EvictionSummary().sentence == "Nothing to free up.")
        // a measured shrink (eviction finishing later) isn't shown as an amount
        #expect(EvictionSummary([L("A", .freed)], bytesFreed: -5).sentence.hasPrefix("Freed up space in 1 library."))
        #expect(EvictionSummary.progressLine(done: 3, total: 24) == "Freeing up space… 3 of 24 libraries")
    }

    @Test func freeUpSpaceRetriesThenGoesItemByItem() {
        #expect(EvictionPlan.next(after: .freed, attempt: 0) == .done)
        #expect(EvictionPlan.next(after: .keptChanges, attempt: 0) == .done)
        #expect(EvictionPlan.next(after: .failed("x"), attempt: 0) == .retry(afterSeconds: EvictionPlan.retryWait))
        #expect(EvictionPlan.next(after: .busy, attempt: 0) == .retry(afterSeconds: EvictionPlan.retryWait))
        #expect(EvictionPlan.next(after: .failed("x"), attempt: 1) == .itemByItem)
        #expect(EvictionPlan.next(after: .freedKeepingPinned(0), attempt: 0) == .itemByItem, "pinned children: free the rest")
    }

    // Mac results for 41b9352: five items refused with -2008 (one the pinned folder) showed as "4 pinned",
    // one bare NSCocoaErrorDomain 256 wasn't mentioned, and "in 24 libraries" counted the one that kept items
    @Test func freeUpSpaceCountsEveryKeptItemAndOnlyWholeLibraries() {
        typealias L = EvictionSummary.Library
        typealias O = EvictionSummary.Outcome
        // the pass as DomainController builds it: the pinned folder itself, then its items, then the rest
        let items: [O] = [.freedKeepingPinned(1)] + Array(repeating: .freedKeepingPinned(1), count: 4)
            + [.failed("NSCocoaErrorDomain 256")] + Array(repeating: .freed, count: 39)
        let t = EvictionSummary.Tally.of(items)
        #expect(t == EvictionSummary.Tally(freed: 39, pinned: 5, refused: 1))
        #expect(t.reason == "kept 5 items set to Keep Downloaded, 1 item macOS wouldn't free")
        let libs = (1...23).map { L("L\($0)", .freed) } + [L("L144", .failed("NSCocoaErrorDomain 256"), items: t)]
        let s = EvictionSummary(libs)
        #expect(s.fullyFreed == 23 && s.freedCount == 24 && s.level == .info)
        #expect(s.sentence == "Freed up space in 23 libraries; L144: kept 5 items set to Keep Downloaded, 1 item macOS wouldn't free. Freed files stay on the server.")
        // every kind counted, none hidden behind another
        #expect(EvictionSummary.Tally.of([.busy, .keptChanges, .failed("x"), .freedKeepingPinned(0)]).reason
                == "kept 1 item set to Keep Downloaded, 1 item with changes not yet uploaded, 1 item busy syncing, try again in a minute, 1 item macOS wouldn't free")
        // only pins: still freed in part, and said so; nothing freed whole
        let pinsOnly = EvictionSummary([L("P", .freedKeepingPinned(0), items: EvictionSummary.Tally(pinned: 2))])
        #expect(pinsOnly.level == .info && pinsOnly.sentence == "Freed some space; P: kept 2 items set to Keep Downloaded. Freed files stay on the server.")
        #expect(L("P", .freed).reason == nil)
    }

    // Mac results for f3a5357: a folder refused with a bare NSCocoaErrorDomain 256 (keys []) whose items all
    // went was counted as freed: "55 items, Tally(freed: 50, pinned: 5, refused: 0)"
    @Test func aRefusedFolderWhoseItemsWentStillCounts() {
        typealias O = EvictionSummary.Outcome
        // exactly what evictItem's completion handler gave: no userInfo at all
        let bare = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [:])
        let own = EvictionSummary.outcome(of: bare) { _ in nil }
        #expect(own == .failed("NSCocoaErrorDomain 256"))
        let inner: [O] = Array(repeating: .freed, count: 3)
        #expect(EvictionSummary.folderNeedsAgain(own: own, inner: inner))
        // tried again and still refused: one item macOS wouldn't free
        var items = EvictionSummary.folderItems(own: own, inner: inner, again: EvictionSummary.outcome(of: bare) { _ in nil })
        items += Array(repeating: .freed, count: 46) + Array(repeating: .freedKeepingPinned(1), count: 5)
        let t = EvictionSummary.Tally.of(items)
        #expect(t == EvictionSummary.Tally(freed: 49, pinned: 5, refused: 1))
        #expect(t.reason == "kept 5 items set to Keep Downloaded, 1 item macOS wouldn't free")
        // tried again and gone now: freed
        #expect(EvictionSummary.folderItems(own: own, inner: inner, again: .freed) == inner + [.freed])
        // Mac results for 6eac60c: the folder's 256 came with the five pinned items inside it; no second try,
        // the folder counted by its items (freed: 50, pinned: 5 of 55)
        let withPins: [O] = Array(repeating: .freedKeepingPinned(1), count: 5) + Array(repeating: .freed, count: 3)
        #expect(!EvictionSummary.folderNeedsAgain(own: own, inner: withPins))
        #expect(EvictionSummary.Tally.of(EvictionSummary.folderItems(own: own, inner: withPins, again: nil)) == EvictionSummary.Tally(freed: 3, pinned: 5))
        // its items explain the refusal: not counted twice
        #expect(!EvictionSummary.folderNeedsAgain(own: own, inner: [.freed, .busy]))
        #expect(EvictionSummary.folderItems(own: own, inner: [.freed, .busy], again: nil) == [.freed, .busy])
        // a pinned folder counts itself
        #expect(EvictionSummary.folderItems(own: .freedKeepingPinned(1), inner: [.freedKeepingPinned(1)], again: nil).count == 2)
        // the other mappings
        #expect(EvictionSummary.outcome(of: NSError(domain: NSCocoaErrorDomain, code: 513)) { _ in nil } == .keptChanges)
        #expect(EvictionSummary.outcome(of: NSError(domain: NSPOSIXErrorDomain, code: 16)) { _ in nil } == .busy)
        #expect(EvictionSummary.outcome(of: NSError(domain: "NSFileProviderErrorDomain", code: -2008)) { $0 == -2008 ? .freedKeepingPinned(1) : nil } == .freedKeepingPinned(1))
        // the summary log counts as the row does
        let s = EvictionSummary([.init("A", .freed), .init("L144", .failed("x"), items: t)])
        #expect(s.fullyFreed == 1 && s.kept.count == 1)
    }

    @Test func errorCodesCarryTheWholeChain() {
        let inner = NSError(domain: "NSFileProviderErrorDomain", code: -1005)
        let many = NSError(domain: "NSPOSIXErrorDomain", code: 16)
        let e = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: inner, "NSMultipleUnderlyingErrorsKey": [many]])
        #expect(Redact.code(e) == "NSCocoaErrorDomain 256 < NSFileProviderErrorDomain -1005 < [NSPOSIXErrorDomain 16]")
    }

    // the count is exactly the listed accounts' rows (a removed account's status file counted with no row)
    @Test func needsALookCountMatchesTheRows() {
        let item = NeedsALookItem(id: "x", kind: .uploadFailed, library: "L", path: "/a", date: Date())
        let status = ["a": StatusSnapshot(accountID: "a", state: .upToDate, needsALook: [item]),
                      "gone": StatusSnapshot(accountID: "gone", state: .upToDate, needsALook: [item])]
        #expect(NeedsALookCount.count(accounts: ["a"], status: status) == 1)
        #expect(NeedsALookCount.logLine(accounts: ["a"], status: status) == "uploadFailed:x")
        #expect(item.actions.contains(.retry), "each row offers its action")
    }

    // MARK: menu

    @Test func pausedShowsInTheMenuAtOnce() {
        let syncing = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 2, downloads: DownloadProgress(files: 3, bytesLeft: 5_000_000_000))
        #expect(syncing.line().hasPrefix("Syncing 2 items · Downloading 3 files"))
        let shown = syncing.shown(serverUnreachable: true, paused: true)
        #expect(shown.state == .paused && shown.line().hasPrefix("Paused"))
        #expect(!shown.line().contains("Downloading"))
        #expect(StatusSnapshot(accountID: "a", state: .signedOut).shown(serverUnreachable: false, paused: true).state == .signedOut)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 0, states: [shown.state]) == .paused)
        #expect(DownloadProgress(files: 0, bytesLeft: 0).line == nil)
        // a status file from before these fields still reads
        let old = #"{"accountID":"a","state":"upToDate","pendingUploads":0,"activeTransfers":0,"pushConnected":false,"needsALook":[],"updated":"2026-12-01T00:00:00Z"}"#
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let s = try? dec.decode(StatusSnapshot.self, from: Data(old.utf8))
        #expect(s?.downloads == nil && s?.lowDiskSpace == nil)
    }

    @Test func localCacheSizeAndSpaceFreedFeedback() throws {
        #expect(DiskReading.formattedByteCount(-10) == DiskReading.formattedByteCount(0))
        #expect(!DiskReading.formattedByteCount(1_500_000).isEmpty)
        #expect(DiskReading.spaceFreedFeedback(bytesFreed: 5_000_000).contains("files remain safely on Seafile."))
        #expect(DiskReading.spaceFreedFeedback(bytesFreed: 5_000_000).hasPrefix("Freed "))
        #expect(DiskReading.spaceFreedFeedback(bytesFreed: 0) == "Local cache cleared — files remain safely on Seafile.")
        #expect(DiskReading.spaceFreedFeedback(bytesFreed: nil) == "Local cache cleared — files remain safely on Seafile.")

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("seafile-cache-test-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        #expect(DiskReading.directorySize(at: dir) == 0)
        try Data(repeating: 0x41, count: 4096).write(to: dir.appendingPathComponent("a.bin"))
        let sub = dir.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 2048).write(to: sub.appendingPathComponent("b.bin"))
        #expect(DiskReading.directorySize(at: dir) >= 6144)
        #expect(DiskReading.directorySize(at: dir.appendingPathComponent("missing")) == 0)
    }
}
