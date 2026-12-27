import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Findings 72b, 77b, 79b, 81, 82 and 83: the Mac's re-tests of 5d9c149.
@Suite(.timeLimit(.minutes(1))) struct MacRetestTests {
    static func file(_ dir: URL, _ data: Data, _ name: String = "src.bin") throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(name)
        try data.write(to: u)
        return u
    }

    // MARK: 81

    @Test func startupSkipsStagesReleasedAfterSnapshot() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let area = StagingArea(directory: dir.appendingPathComponent("staging"))
        let src = try Self.file(dir, Data("body".utf8))
        let early = try area.stage(src)
        let orphan = try Self.file(area.directory, Data(), "orphan")
        let kept = try Self.file(area.directory, Data(), "pending")
        try await area.removeOrphans {
            let snapshot: Set<String> = [kept.path]
            // Both journal handoffs happen after the read but before its result reaches the sweep.
            area.release(early)
            let late = try area.stage(src)
            area.release(late)
            return snapshot
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: area.directory.path)
        #expect(names.contains(URL(fileURLWithPath: early).lastPathComponent))
        #expect(names.contains(kept.lastPathComponent))
        #expect(!names.contains(orphan.lastPathComponent))
        #expect(names.count == 3)
    }

    @Test func startupPreservesStagesOnJournalFailure() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let area = StagingArea(directory: dir.appendingPathComponent("staging"))
        let body = try Self.file(area.directory, Data("pending".utf8))
        await #expect(throws: CocoaError.self) {
            try await area.removeOrphans { throw CocoaError(.fileReadUnknown) }
        }
        #expect(try Data(contentsOf: body) == Data("pending".utf8))
    }

    /// Finding 81: a copy staged by this process (a createItem the system replays at launch, before the
    /// engine is up) survives the start-up sweep; true orphans still go, and so does ours once released.
    @Test func f81_stagedCopyOutlivesTheStartupSweep() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try Self.file(dir, Data("hello".utf8))
        let staging = StagingArea(directory: dir.appendingPathComponent("staging"))
        let mine = try staging.stage(src)
        let orphan = staging.directory.appendingPathComponent("left-by-a-killed-process").path
        _ = FileManager.default.createFile(atPath: orphan, contents: Data("x".utf8))
        try await staging.removeOrphans { [] }
        #expect(FileManager.default.fileExists(atPath: mine))
        #expect(!FileManager.default.fileExists(atPath: orphan))
        staging.release(mine)
        try await staging.removeOrphans { [] }
        #expect(!FileManager.default.fileExists(atPath: mine))
    }

    /// Finding 81: a staged body that has gone is staged again from the system's URL, never a failed create.
    @Test func f81_missingStagedBodyIsStagedAgain() throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try Self.file(dir, Data("content".utf8))
        let staging = StagingArea(directory: dir.appendingPathComponent("staging"))
        let staged = try staging.stage(src)
        #expect(try staging.ensure(staged, from: src) == staged) // still there: the same copy
        try FileManager.default.removeItem(atPath: staged)
        let again = try staging.ensure(staged, from: src)
        #expect(FileManager.default.fileExists(atPath: again))
        #expect(try Data(contentsOf: URL(fileURLWithPath: again)) == Data("content".utf8))
    }

    // MARK: 82

    /// Finding 82: a domain from before the format check is re-added and re-imported once; one that is
    /// current is left alone; one still reporting trash syncing after that is reset once, never in a loop.
    @Test func f82_olderDomainsAreBroughtUpToDateOnce() {
        typealias P = DomainFormat.Plan
        func plan(_ registered: Bool, _ stored: Int?, _ escalated: Bool, _ trash: Bool?) -> P {
            DomainFormat.plan(registered: registered, stored: stored, escalated: escalated, registeredSyncsTrash: trash, pending: 0)
        }
        // format 3 (finding 151): trash syncing on again, so format 2 domains are brought up once too;
        // format 4 (finding 161): every item re-reported once
        // format 6 (finding 181): every older domain is registered again once, then re-imported and its
        // trash container signalled; once done (escalated), only the steps after it are finished
        let full = P([.removeAndAdd, .reimport, .signalTrash])
        #expect(DomainFormat.current == 6)
        #expect(plan(false, nil, false, nil) == P([]))
        for stored in [nil, 1, 2, 3, 4, 5] as [Int?] { #expect(plan(true, stored, false, true) == full, "\(String(describing: stored))") }
        #expect(plan(true, 6, false, true) == P([]))
        #expect(plan(true, 6, false, nil) == P([]))
        #expect(plan(true, 6, false, false) == full) // still reports the old trash setting
        #expect(plan(true, 5, true, true) == P([.reimport, .signalTrash]))
        #expect(plan(true, 6, true, false) == P([.reimport, .signalTrash]))
        #expect(DomainFormat.key("a") != DomainFormat.escalatedKey("a"))
        // a reset done for an earlier format doesn't stop the one for this one
        #expect(DomainFormat.escalatedKey("a") == "domainFormat.a.reset.6")
    }

    // MARK: 83

    /// Finding 83: files up to the limit are answered whole; a big file gets the aligned blocks covering
    /// the request, never the whole file and never an empty range.
    @Test func f83_partialAnswers() throws {
        let small = try MacBringUpTests.layout([8 << 20, 4 << 20])
        let s = SyncEngine.partialAnswer(small, requested: 0..<65_536, alignment: 16_384)
        #expect(s.served == 0..<(12 << 20) && s.blocks == 0..<2 && s.variant == .wholeSmall)
        let big = try MacBringUpTests.layout([8 << 20, 8 << 20, 8 << 20, 1_000])
        let b = SyncEngine.partialAnswer(big, requested: 0..<65_536, alignment: 16_384)
        #expect(b.served == 0..<(8 << 20) && b.blocks == 0..<1 && b.variant == .range)
        let mid = SyncEngine.partialAnswer(big, requested: (12 << 20)..<((12 << 20) + 10), alignment: 16_384)
        #expect(mid.served == (8 << 20)..<(16 << 20) && mid.blocks == 1..<2)
        let empty = try MacBringUpTests.layout([])
        #expect(SyncEngine.partialAnswer(empty, requested: 0..<10, alignment: 4096).served == 0..<0)
    }

    // MARK: 79b

    /// Finding 79b: the system quarantines what the extension writes (LSFileQuarantineEnabled); the
    /// setxattr that failed with EPERM on every fetch is gone.
    @Test func f79b_extensionFilesAreQuarantinedByTheSystem() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apple")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: apple.appendingPathComponent("Extension/Info.plist")), format: nil) as? [String: Any]
        #expect(plist?["LSFileQuarantineEnabled"] as? Bool == true)
        let ext = apple.appendingPathComponent("Extension")
        for name in try FileManager.default.contentsOfDirectory(atPath: ext.path) where name.hasSuffix(".swift") {
            let src = try String(contentsOf: ext.appendingPathComponent(name), encoding: .utf8)
            #expect(!src.contains("setxattr") && !src.contains("XAttr.set") && !src.contains("Quarantine.mark"), "\(name)")
        }
    }

    // MARK: 72b

    /// Finding 72b: push starts as soon as there is a library to watch, not after `pushRetry` (the app's
    /// watcher started with none and waited five minutes before connecting).
    @Test func f72b_pushStartsWhenLibrariesArrive() async throws {
        let ws = FakeWS(messages: [#"{"type":"repo-update","content":{"repo_id":"\#(repo.value)","commit_id":"\#(String(repeating: "c", count: 40))"}}"#])
        let w = ChangeWatcher(client: LifecycleFixTests.watcherClient(), websockets: ws, pollInterval: .seconds(600), pushRetry: .seconds(300), polls: false)
        let got = Mutex<[ChangeWatcher.Event]>([])
        let stream = await w.start()
        let reader = Task { for await e in stream { got.withLock { $0.append(e) } } }
        try await Task.sleep(for: .milliseconds(200)) // the first attempt finds no library and naps
        await w.setRepos([repo])
        // well before pushRetry (300 s); the suite's 15 s bound, as CI runners stall (a 2 s bound failed on
        // a Linux runner for 4df3e6b with nothing in the watcher changed)
        #expect(await LifecycleFixTests.waitFor({ got.withLock { $0.contains(.changed(repo)) } }))
        await w.stop()
        reader.cancel()
    }

    // MARK: 85, 84, 79c (Mac step 19 on ea94db1)

    /// Finding 85: the whole-domain re-import (and a remove and add) waits while anything is not on the
    /// server yet, or while that is unknown; the re-add alone still runs, and the format stays unrecorded.
    @Test func f85_reimportWaitsForPendingItems() {
        func plan(_ stored: Int?, _ trash: Bool?, _ pending: Int?) -> DomainFormat.Plan {
            DomainFormat.plan(registered: true, stored: stored, escalated: false, registeredSyncsTrash: trash, pending: pending)
        }
        // format 6 (finding 181): nothing is removed while anything is pending or unknown
        #expect(plan(1, nil, 0) == .init([.removeAndAdd, .reimport, .signalTrash]))
        #expect(plan(1, nil, 1) == .init([], deferred: true))
        #expect(plan(nil, nil, nil) == .init([], deferred: true))
        #expect(plan(2, false, 3) == .init([], deferred: true))
        #expect(plan(5, true, 3) == .init([], deferred: true))
        #expect(plan(5, true, 0) == .init([.removeAndAdd, .reimport, .signalTrash]))
        #expect(plan(6, true, 5) == .init([])) // up to date: nothing waits
    }

    /// Finding 85: a re-import with no content is never answered nil (the system then deletes the local
    /// item) for an item the server never had: only for one that was ours and is gone.
    @Test func f85_reimportNeverDropsWhatTheServerNeverHad() {
        let mine = ProviderItem(id: .mint(), parent: .root, filename: "a", kind: .file, size: 1, mtime: Date(), contentVersion: Data(),
                                metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false, repo: repo, path: "/a", fileID: nil)
        #expect(ReimportMatch.noContent(match: mine, template: "anything") == .existing(mine.id))
        #expect(ReimportMatch.noContent(match: nil, template: ItemID.mint().raw) == .drop)
        #expect(ReimportMatch.noContent(match: nil, template: ItemID.library(repo).raw) == .drop)
        #expect(ReimportMatch.noContent(match: nil, template: "NSFileProviderItem-5C1F0B8E-0000-4000-8000-000000000000") == .keep)
        #expect(ProviderErrors.classify(EngineError.keptLocal) != .noSuchItem)
    }

    /// Finding 84: a library change seen by the app is posted to the extension's inbox (which its own
    /// loop drains and signals for), as well as signalled.
    @Test func f84_libraryChangesArePostedToTheExtension() {
        let change = HeadsChange(added: [repo], removed: [], moved: [])
        #expect(String(describing: WatchCommands.commands(for: .libraries(change))).contains("refreshLibraries"))
        #expect(String(describing: WatchCommands.commands(for: .firstLook)).contains("refreshLibraries"))
        #expect(WatchCommands.commands(for: .pushed(repo)) == [.syncLibrary(repo.value)])
    }

    /// Finding 84: the extension's inbox command brings a new library in and asks for a signal.
    @Test func f84_refreshCommandShowsANewLibrary() async throws {
        let t = ProviderFixTests.Logging()
        let store = try StateStore(path: nil)
        let e = try await LifecycleFixTests.engine(t, store: store)
        _ = try await e.refreshLibraries()
        let other = RepoID("0f0e0d0c-0b0a-4908-8706-050403020100")!
        let entry = #"{"id":"\#(other.value)","name":"PhaseC4","type":"repo","permission":"rw","encrypted":false,"version":1}"#
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: "[{", with: "[\(entry),{") }
        #expect(await e.apply([.refreshLibraries]))
        #expect(await e.item(.library(other))?.filename == "PhaseC4")
    }

    /// Finding 79c: the extension declares the quarantine as an attribute the system syncs onto its files
    /// (Apple, NSFileProviderItem.h: NSExtensionFileProviderAdditionalSyncableExtendedAttributes), and every
    /// file item carries it.
    @Test func f79c_quarantineIsADeclaredSyncableAttribute() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apple")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: apple.appendingPathComponent("Extension/Info.plist")), format: nil) as? [String: Any]
        let ext = plist?["NSExtension"] as? [String: Any]
        #expect((ext?["NSExtensionFileProviderAdditionalSyncableExtendedAttributes"] as? [String])?.contains("com.apple.quarantine") == true)
        let f = MacBringUpTests.item(.file)
        #expect(f.extendedAttributes[QuarantineAttribute.name].map { QuarantineAttribute.isWellFormed(String(decoding: $0, as: UTF8.self)) } == true)
    }

    // MARK: 88

    /// Finding 88: "Open in Seafile (Browser)" builds its link from the extension's database opened
    /// read-only; each failure has a public name; a missing database is never created by the actions
    /// process, and a library needs no database at all.
    @Test func f88_webLinkFromTheDatabaseReadOnly() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("state.db").path
        let rec = LifecycleFixTests.record("/Docs/a b.txt")
        do {
            let store = try StateStore(path: path)
            try await store.saveLibraries([LifecycleFixTests.lib])
            try await store.save(upserts: [rec], deletes: [])
        }
        let server = URL(string: "https://seafile.example")!
        guard case .success(let u) = ActionLink.webURL(server: server, stateDB: path, id: rec.id) else { Issue.record("no link"); return }
        #expect(u.absoluteString == "https://seafile.example/lib/\(repo.value)/file/Docs/a%20b.txt")
        #expect(ActionLink.webURL(server: server, stateDB: path, id: .mint()) == .failure(.notFound))
        #expect(ActionLink.webURL(server: nil, stateDB: path, id: rec.id) == .failure(.noAccount))
        #expect(ActionLink.webURL(server: server, stateDB: path, id: nil) == .failure(.noItem))
        let missing = dir.appendingPathComponent("none.db").path
        #expect(ActionLink.webURL(server: server, stateDB: missing, id: rec.id) == .failure(.noState))
        #expect(!FileManager.default.fileExists(atPath: missing))
        guard case .success(let l) = ActionLink.webURL(server: server, stateDB: missing, id: .library(repo)) else { Issue.record("no library link"); return }
        #expect(l.absoluteString.hasPrefix("https://seafile.example/library/\(repo.value)/"))
    }

    /// Finding 72b: a pushed library is synced from the app's inbox command, ahead of the catch-up's limit.
    @Test func f72b_syncLibraryCommandRoundTrips() throws {
        let c = AppCommand.syncLibrary(repo.value)
        #expect(try JSONDecoder().decode(AppCommand.self, from: JSONEncoder().encode(c)) == c)
    }
}

extension MacBringUpScratchTests {
    /// Finding 81 on the scratch server: the first create was journaled and uploaded, then the extension
    /// was killed before its completion. At launch the system replays createItem with the same content
    /// while recovery runs: the existing item comes back, there is no second file and no error. Then the
    /// same content again without a template, inside the replay window: still the same item, one file.
    @Test func f81_replayedCreateGetsTheExistingItem() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f81-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let data = pseudoRandom(3_000_000, seed: 81)
            let src = try MacRetestTests.file(dir, data)
            let store = try StateStore(path: dir.appendingPathComponent("state.db").path)
            let e1 = try await SyncEngine(client: c, store: store, deviceName: "Test Mac")
            _ = try await e1.refreshLibraries()
            // the killed run: journaled and sent, on the server, no completion
            let first = try StagingArea(directory: dir.appendingPathComponent("staging")).stage(src)
            var entry = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/big1g.bin", stagedFile: first,
                                     expectedFileID: try ContentHasher().hash(DataSource(data)).fileID)
            entry.state = .sent; entry.attempts = 1; entry.templateID = "template-81"
            try await store.journalInsert(entry)
            _ = try await c.upload(repo, parentDir: "/", name: "big1g.bin", source: DataSource(data), precondition: .mustNotExist)

            // relaunch: the replayed createItem stages its copy before the engine (and its sweep) is up
            let staging = StagingArea(directory: dir.appendingPathComponent("staging"))
            let replay = try staging.stage(src)
            let e2 = try await SyncEngine(client: c, store: store, deviceName: "Test Mac")
            try await staging.removeOrphans {
                Set(try await store.journal(states: [.pending, .sent, .failed]).compactMap(\.stagedFile))
            }
            _ = try await e2.refreshLibraries()
            async let recovered: Void = e2.recoverJournal()
            let item = try await e2.create(in: .library(repo), name: "big1g.bin", isDirectory: false, stagedFile: replay, mtime: nil,
                                           template: "template-81")
            await recovered
            #expect(item.filename == "big1g.bin" && item.path == "/big1g.bin")
            #expect(try await c.listDirectory(repo, path: "/").map(\.name) == ["big1g.bin"])
            #expect(try await store.journal(states: [.pending, .sent, .failed]).isEmpty)

            let again = try await e2.create(in: .library(repo), name: "big1g.bin", isDirectory: false, stagedFile: try staging.stage(src), mtime: nil)
            #expect(again.id == item.id)
            #expect(try await c.listDirectory(repo, path: "/").map(\.name) == ["big1g.bin"])
        } catch { try? await c.deleteLibrary(repo); throw error }
        try await c.deleteLibrary(repo)
    }

    /// Finding 85: a local-only file whose create failed (here byte-identical to a file the server has
    /// under another name, created moments before) comes back in the upgrade's re-import with its content
    /// and ends up on the server under its own name: never absorbed into the other file, never dropped.
    @Test func f85_localOnlyFileSurvivesTheReimport() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f85-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let data = pseudoRandom(2_000_000, seed: 85)
            let src = try MacRetestTests.file(dir, data)
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            let staging = StagingArea(directory: dir.appendingPathComponent("staging"))
            let original = try await e.create(in: .library(repo), name: "big1g.bin", isDirectory: false, stagedFile: try staging.stage(src),
                                              mtime: nil, template: "NSFileProviderItem-original")
            // the re-import of the stuck duplicate: the system's own identifier, the same bytes, another name
            let dup = try await e.create(in: .library(repo), name: "big1g 2.bin", isDirectory: false, stagedFile: try staging.stage(src),
                                         mtime: nil, template: "NSFileProviderItem-duplicate")
            #expect(dup.id != original.id && dup.filename == "big1g 2.bin")
            #expect(try await c.listDirectory(repo, path: "/").map(\.name).sorted() == ["big1g 2.bin", "big1g.bin"])
            // and the same template again (the system retrying it): still its own file, not a third one
            let again = try await e.create(in: .library(repo), name: "big1g 2.bin", isDirectory: false, stagedFile: try staging.stage(src),
                                           mtime: nil, template: "NSFileProviderItem-duplicate")
            #expect(again.id == dup.id)
            #expect(try await c.listDirectory(repo, path: "/").count == 2)
        } catch { try? await c.deleteLibrary(repo); throw error }
        try await c.deleteLibrary(repo)
    }

    /// Finding 82 (the re-import the upgrade starts): a folder at the top with a library's name is that
    /// library, never a second one; an item re-imported with no content is matched by name, and nothing
    /// is made up for a name the server does not have.
    @Test func f82_reimportMatchesWithoutDuplicating() async throws {
        let c = try await Self.newClient()
        let name = "bringup-f82-\(UInt32.random(in: 0...UInt32.max))"
        let repo = try await c.createLibrary(name: name)
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var made: [RepoID] = []
        do {
            _ = try await c.upload(repo, parentDir: "/", name: "photo.png", source: DataSource(pseudoRandom(1000, seed: 82)), precondition: .mustNotExist)
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            _ = try await e.children(of: .library(repo))
            let lib = try await e.create(in: .root, name: name, isDirectory: true, stagedFile: nil, mtime: nil)
            made = try await c.libraries().filter { $0.name == name }.map(\.id).filter { $0 != repo }
            #expect(lib.id == .library(repo))
            #expect(made.isEmpty)
            #expect(try await e.existing(in: .library(repo), name: "photo.png", isDirectory: false)?.filename == "photo.png")
            #expect(try await e.existing(in: .library(repo), name: "gone.png", isDirectory: false) == nil)
            #expect(try await e.existing(in: .root, name: name, isDirectory: true)?.id == .library(repo))
        } catch { for r in made { try? await c.deleteLibrary(r) }; try? await c.deleteLibrary(repo); throw error }
        for r in made { try? await c.deleteLibrary(r) }
        try await c.deleteLibrary(repo)
    }

    /// Finding 83 on the scratch server: a partial answer's temp file ends where the served range ends
    /// (it was the full size, sparse, and the Mac refused it); the bytes are the file's; a small file is
    /// served whole.
    @Test func f83_partialTempFileEndsWithTheRange() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f83-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let big = pseudoRandom(40 << 20, seed: 83), small = pseudoRandom(600_000, seed: 84)
            _ = try await c.upload(repo, parentDir: "/", name: "big.bin", source: DataSource(big), precondition: .mustNotExist)
            _ = try await c.upload(repo, parentDir: "/", name: "small.jpg", source: DataSource(small), precondition: .mustNotExist)
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            let kids = try await e.children(of: .library(repo))
            let b = try #require(kids.first { $0.filename == "big.bin" }), s = try #require(kids.first { $0.filename == "small.jpg" })
            for (start, n) in [(0, 0), (512 << 10, 1), (20 << 20, 2)] {
                let u = dir.appendingPathComponent("p\(n)")
                let want = Int64(start)..<Int64(start + 65_536)
                let (_, got) = try await e.fetchPartial(b.id, range: want, alignment: 16_384, version: b.contentVersion, to: u)
                #expect(got.lowerBound <= want.lowerBound && got.upperBound >= want.upperBound && got != 0..<Int64(big.count))
                #expect(got.lowerBound % 16_384 == 0 && got.upperBound % 16_384 == 0)
                let part = try Data(contentsOf: u)
                #expect(part.count == Int(got.upperBound))
                #expect(part[Int(got.lowerBound)..<Int(got.upperBound)] == big[Int(got.lowerBound)..<Int(got.upperBound)])
            }
            let u = dir.appendingPathComponent("s")
            let (_, whole) = try await e.fetchPartial(s.id, range: 0..<16_384, alignment: 16_384, to: u)
            #expect(whole == 0..<Int64(small.count))
            #expect(try Data(contentsOf: u) == small)
        } catch { try? await c.deleteLibrary(repo); throw error }
        try await c.deleteLibrary(repo)
    }

    /// Finding 72b on the scratch server (needs scratch.sh up --notify): the app's watcher, started with
    /// nothing subscribed, gets the push for a change within two seconds (polling every ten minutes).
    @Test(.enabled(if: Scratch.env["SEAFILE_TEST_NOTIFICATION"] == "1", "needs scratch.sh up --notify"))
    func f72b_pushReachesTheAppWatcher() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f72b-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let got = Mutex<[ServerWatch.Reason]>([])
        let w = ServerWatch(client: c, file: HeadsFile(url: dir.appendingPathComponent("heads.json")), pollInterval: .seconds(600),
                            pushableRepos: { [repo] }) { r in got.withLock { $0.append(r) } }
        await w.start()
        defer { Task { await w.stop() } }
        do {
            #expect(await LifecycleFixTests.waitFor { !got.withLock { $0 }.isEmpty }) // the first look
            try await Task.sleep(for: .seconds(4)) // connect and subscribe
            _ = try await c.upload(repo, parentDir: "/", name: "a.txt", source: DataSource(Data("x\n".utf8)), precondition: .mustNotExist)
            #expect(await LifecycleFixTests.waitFor({ got.withLock { $0.contains(.pushed(repo)) } }, within: .seconds(2)))
        } catch { try? await c.deleteLibrary(repo); throw error }
        await w.stop()
        try await c.deleteLibrary(repo)
    }
}

// MARK: 89-92 (Mac app UI checks on f664054)

extension MacRetestTests {
    static func account(_ server: String, _ user: String, id: String = UUID().uuidString.lowercased(), name: String = "",
                        alternate: String? = nil) -> AccountConfig {
        AccountConfig(id: id, displayName: name, primaryURL: URL(string: server)!, alternateURL: alternate.map { URL(string: $0)! },
                      username: user, deviceName: "Test Mac")
    }

    /// Findings 89, 97, 143: a new account gets a name no other location has: "<host>", or
    /// "<user> (<host>)" when the host is already used (one @ at most: the user's own); the port
    /// only when it is not the default.
    @Test func f89_f97_newAccountsGetDistinctNames() {
        let a = Self.account("https://files.example.org", "ann@example.org", name: "Seafile")
        let b = Self.account("https://files.example.org", "bob@example.org")
        #expect(DomainNaming.nameForNew(b, among: []) == .success("files.example.org"))
        #expect(DomainNaming.nameForNew(b, among: [a]) == .success("bob@example.org (files.example.org)"))
        let local = Self.account("http://127.0.0.1:8090", "user2@example.invalid")
        #expect(DomainNaming.nameForNew(local, among: []) == .success("127.0.0.1:8090"))
        let std = Self.account("https://files.example.org:443", "carl@example.org")
        #expect(DomainNaming.nameForNew(std, among: []) == .success("files.example.org"))
        // the automatic name never collides: a number is added
        let taken: Set<String> = ["files.example.org", "bob@example.org (files.example.org)"]
        #expect(DomainNaming.nameForNew(b, among: [], reserved: taken) == .success("bob@example.org (files.example.org) (2)"))
        #expect(DomainNaming.nameForNew(b, among: [a]).map { $0.filter { $0 == "@" }.count } == .success(1))
    }

    /// Finding 98: adding an account never renames an existing one, even one with the generic "Seafile".
    @Test func f98_addingAnAccountNeverRenamesAnother() {
        let first = Self.account("https://files.example.org", "ann@example.org", name: "Seafile")
        let second = Self.account("https://files.example.org", "bob@example.org")
        guard case .success(let added) = AddAccount.check(second, among: [first], isSignedOut: { _ in false }) else {
            Issue.record("the second account must be accepted"); return
        }
        #expect(added.displayName != first.displayName)
        #expect(first.displayName == "Seafile")
        // names follow the registered domains (the app never disagrees with Finder)
        var drifted = first; drifted.displayName = "Collide"
        #expect(DomainNaming.followRegistered([drifted], registered: [first.id: "Seafile"]).map(\.displayName) == ["Seafile"])
        #expect(DomainNaming.followRegistered([first], registered: [first.id: "Seafile"]).isEmpty)
    }

    /// Finding 99: Add account for a server and user already in Seafile changes nothing and says so;
    /// a signed-out one is offered Sign In Again. Finding 90: the match ignores case, spaces and which
    /// address was typed. A pre-filled id never makes a different user overwrite a stored account.
    @Test func f99_addingAnExistingAccountChangesNothing() {
        let stored = Self.account("https://files.example.org", "Ann@Example.org", name: "Seafile", alternate: "https://vpn.example.org")
        var typed = Self.account("https://FILES.example.org/", " ann@example.org ", name: "Collide")
        #expect(AddAccount.check(typed, among: [stored], isSignedOut: { _ in false })
                == .failure(.alreadyAdded(name: "Seafile", accountID: stored.id, signedOut: false)))
        #expect(AddAccount.check(typed, among: [stored], isSignedOut: { _ in true })
                == .failure(.alreadyAdded(name: "Seafile", accountID: stored.id, signedOut: true)))
        #expect(AddAccount.Problem.alreadyAdded(name: "Seafile", accountID: stored.id, signedOut: false).description
                == "This account is already in Seafile as “Seafile”.")
        typed = Self.account("https://vpn.example.org", "ann@example.org")
        #expect(AccountMatch.existing(for: typed, among: [stored])?.id == stored.id)
        let other = Self.account("https://files.example.org", "bob@example.org", id: stored.id)
        guard case .success(let made) = AddAccount.check(other, among: [stored], isSignedOut: { _ in false }) else {
            Issue.record("another user is a new account"); return
        }
        #expect(made.id != stored.id)
    }

    /// Finding 93b: a typed name that is taken, by an account, a registered domain or a CloudStorage
    /// folder, is refused with a message, never replaced by another name.
    @Test func f93b_takenTypedNameIsRefused() {
        let stored = Self.account("https://files.example.org", "ann@example.org", name: "Collide")
        let new = Self.account("https://other.example.net", "user3@example.org", name: "collide")
        #expect(AddAccount.check(new, among: [stored], isSignedOut: { _ in false }) == .failure(.nameTaken("collide")))
        let fresh = Self.account("https://other.example.net", "user3@example.org", name: "Scratch")
        #expect(AddAccount.check(fresh, among: [], reserved: ["Scratch"], isSignedOut: { _ in false }) == .failure(.nameTaken("Scratch")))
        let folders = DomainNaming.namesFromFolders(["Seafile-Collide", "OneDrive-Personal", "Seafile-Seafile"])
        #expect(folders == ["Collide", "Seafile"])
        let byFolder = Self.account("https://other.example.net", "user3@example.org", name: "Collide")
        #expect(AddAccount.check(byFolder, among: [], reserved: folders, isSignedOut: { _ in false }) == .failure(.nameTaken("Collide")))
        #expect(AddAccount.Problem.nameTaken("Collide").description.contains("Choose another name"))
        #expect(AddAccount.check(fresh, among: [stored], reserved: folders, isSignedOut: { _ in false }).map(\.displayName) == .success("Scratch"))
    }

    /// Finding 91: after a 401 the keychain could not fix, the state is "Signed out", never "Up to date",
    /// every request answers notAuthenticated, and only a different token (or the app's signedIn
    /// command) opens the gate again.
    @Test func f91_signedOutIsCoherentAndMapsToNotAuthenticated() async throws {
        #expect(StatusSnapshot.State.derive(signedOut: true, online: true, pending: 0, active: 0) == .signedOut)
        #expect(StatusSnapshot.State.derive(signedOut: true, online: false, pending: 3, active: 1) == .signedOut)
        #expect(StatusSnapshot.State.derive(signedOut: false, online: true, pending: 0, active: 0) == .upToDate)
        #expect(StatusSnapshot.State.derive(signedOut: false, online: false, pending: 0, active: 0) == .offline)
        #expect(StatusSnapshot.State.derive(signedOut: false, online: true, pending: 1, active: 0) == .syncing)

        var gate = AuthGate()
        #expect(try gate.check(token: "old") == false) // open: nothing to do
        gate.failed(token: "old")
        #expect(gate.signedOut)
        do { try gate.check(token: "old"); Issue.record("the same token must stay refused") } catch {
            #expect(ProviderErrors.classify(error) == .notAuthenticated)
        }
        do { try gate.check(token: nil); Issue.record("no token must stay refused") } catch {
            #expect(ProviderErrors.classify(error) == .notAuthenticated)
        }
        #expect(try gate.check(token: "new") == true) // signed in again
        #expect(!gate.signedOut)
        gate.failed(token: "new"); gate.succeeded()
        #expect(!gate.signedOut)
        #expect(ProviderErrors.classify(SeafileError.unauthorized) == .notAuthenticated)
        #expect(ProviderErrors.classify(SeafileError.server(status: 401, body: "")) == .notAuthenticated)

        // the extension's status loop: online, nothing pending, gate closed -> "Signed out" with Sign in
        let t = FakeTransport { r in try pong(r) ?? { throw Down() }() }
        let e = try await LifecycleFixTests.engine(t)
        let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: true, path: nil, lastSync: Date(), active: 0, signedOut: true)
        #expect(s.state == .signedOut && s.line() == "Signed out")
        #expect(s.needsALook.first?.kind == .signInNeeded)
        let ok = await e.statusSnapshot(accountID: "a", online: true, pushConnected: true, path: nil, lastSync: Date(), active: 0)
        #expect(ok.state == .upToDate)
        // the app's command after signing in again is understood (and signals)
        #expect(await e.apply([.signedIn]))
    }

    /// Finding 92: "1 item needs a look", "2 items need a look".
    @Test func f92_countsInWords() {
        #expect(Wording.needsALook(1) == "1 item needs a look")
        #expect(Wording.needsALook(2) == "2 items need a look")
        #expect(Wording.needsALook(0) == "0 items need a look")
        #expect(Wording.count(1, "account") == "1 account" && Wording.count(3, "account") == "3 accounts")
    }
}

// MARK: 93 (Mac re-sign-in test on 3362777)

extension MacRetestTests {
    struct AddFailed: Error {}

    /// Finding 93: a new account is kept only if its domain is added. A failed add puts the account list
    /// back (no ghost account, renamed accounts restored) and undoes the sign-in; a name already in use,
    /// by an account or by a registered domain, is never given to the new one; 516 reads plainly.
    @Test func f93_failedDomainAddKeepsNoAccount() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir)
        let first = Self.account("https://files.example.org", "ann@example.org", name: "Seafile – files.example.org")
        try store.save([first])
        var second = Self.account("https://files.example.org", "bob@example.org")
        second.displayName = try DomainNaming.nameForNew(second, among: [first]).get()
        let undone = Mutex(false)
        do {
            try await NewAccount.commit(second, store: store,
                                        addDomain: { _ in throw NSError(domain: NSCocoaErrorDomain, code: 516) },
                                        undoSignIn: { undone.withLock { $0 = true } })
            Issue.record("a failed add must throw")
        } catch let f as OnboardingFailure {
            #expect(f.step == .addDomain)
            #expect(f.description.contains("a Finder location with this name already exists"))
        }
        #expect(try store.load() == [first]) // no ghost account
        #expect(undone.withLock { $0 })

        try await NewAccount.commit(second, store: store, addDomain: { _ in }, undoSignIn: { Issue.record("no undo") })
        #expect(try store.load().map(\.id) == [first.id, second.id])
        #expect(Set(try store.load().map(\.displayName)).count == 2)

    }
}

// MARK: 93b (Mac re-test of ba30fae)

extension MacRetestTests {
    /// Mac re-test 93b: an empty ~/Library/CloudStorage/Seafile-Collide and no account named Collide; a
    /// new "Collide" was accepted and its folder got another name. The sandboxed app can't list
    /// CloudStorage, so the commit checks the folder the system made: a different name rolls everything
    /// back (domain removed, account list restored, sign-in undone) and is refused plainly.
    @Test func f93b_folderMadeUnderAnotherNameIsRefused() async throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir)
        let first = Self.account("https://files.example.org", "ann@example.org", name: "Seafile – files.example.org")
        try store.save([first])
        var second = Self.account("https://files.example.org", "bob@example.org")
        second.displayName = "Collide"
        let undone = Mutex(false), removed = Mutex<[String]>([])
        do {
            try await NewAccount.commit(second, store: store, addDomain: { _ in },
                                        undoSignIn: { undone.withLock { $0 = true } },
                                        folder: { _ in "Seafile-Collide 2" },
                                        removeDomain: { a in removed.withLock { $0.append(a.id) } })
            Issue.record("a folder made under another name must be refused")
        } catch let f as OnboardingFailure {
            #expect(f.step == .addDomain)
            #expect(f.description.contains("a Finder location with this name already exists"))
        }
        #expect(try store.load() == [first])
        #expect(undone.withLock { $0 })
        #expect(removed.withLock { $0 } == [second.id])

        // the expected folder (or one the system can't report) is not a collision
        try await NewAccount.commit(second, store: store, addDomain: { _ in }, undoSignIn: { Issue.record("no undo") },
                                    folder: { _ in "Seafile-Collide" }, removeDomain: { _ in Issue.record("no remove") })
        #expect(try store.load().map(\.id) == [first.id, second.id])
        #expect(!DomainNaming.folderCollided(nil, displayName: "Collide"))
        #expect(DomainNaming.folderCollided("Seafile-Collide 2", displayName: "Collide"))
        // 143: the system drops spaces; that is not a collision
        #expect(!DomainNaming.folderCollided("Seafile-MyFiles", displayName: "My Files"))
        #expect(!DomainNaming.folderCollided("Seafile-Odd_Spelling", displayName: "Other"))
        #expect(!DomainNaming.folderCollided("Seafile-Caf\u{65}\u{301}", displayName: "Caf\u{e9}"))
    }
}

// MARK: 142, 143 (Mac re-test of 49606bd)

extension MacRetestTests {
    /// Finding 143: the folder is "Seafile-<name>" without spaces ("Seafile – u on h" became
    /// "Seafile-Seafile–uonh"). The automatic name carries no "Seafile" of its own and still reads as user
    /// and host once the spaces are gone.
    @Test func f143_automaticNameSurvivesTheFolderName() throws {
        let a = Self.account("http://127.0.0.1:8090", "scratch-user4@example.invalid")
        var b = Self.account("http://127.0.0.1:8090", "scratch-user5@example.invalid"); b.displayName = ""
        let first = try DomainNaming.nameForNew(a, among: []).get()
        var named = a; named.displayName = first
        let second = try DomainNaming.nameForNew(b, among: [named]).get()
        #expect(DomainNaming.expectedFolder(first) == "Seafile-127.0.0.1:8090")
        #expect(DomainNaming.expectedFolder(second) == "Seafile-scratch-user5@example.invalid(127.0.0.1:8090)")
        for n in [first, second] { #expect(!n.lowercased().contains("seafile")) }
    }

    /// Finding 142: "Changes that weren't uploaded were saved to …" named a folder that didn't exist. Only
    /// a returned folder that exists and holds something is named; otherwise everything was on the server.
    @Test func f142_removedAccountNamesOnlyARealFolder() throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(RemovedAccount.outcome(nil) == .nothingKept)
        #expect(RemovedAccount.outcome(dir.appendingPathComponent("Seafile-Collide (12-18-26 12:43 PM)")) == .nothingKept)
        let empty = dir.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data().write(to: empty.appendingPathComponent(".DS_Store"))
        #expect(RemovedAccount.outcome(empty) == .nothingKept)
        let kept = dir.appendingPathComponent("Seafile-Collide (kept)")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: kept.appendingPathComponent("notes.txt"))
        let o = RemovedAccount.outcome(kept)
        #expect(o == .kept(kept, files: 1) && o.folder == kept)
        #expect(o.message == "Removed. 1 file that wasn't on the server was kept in “Seafile-Collide (kept)” in \(dir.path).")
        #expect(RemovedAccount.nothingKept.message == "Removed. Everything was already on the server.")
        #expect(RemovedAccount.nothingKept.folder == nil)
    }
}

// MARK: 94-96 (Mac VERIFY 39-43 on 3362777)

extension MacRetestTests {
    /// Finding 94: the action sheet is handed the system's ids ("__fp/fs/docID(…)"), not ours; they are
    /// recognised (and mapped through the system on the Mac), logged by shape only, and never read as
    /// "not found". A query that fails is dbError with its SQLite code, not notFound.
    @Test func f94_actionSheetIdentifiers() throws {
        #expect(ActionIdentifier.classify("__fp/fs/docID(6595461)") == .system(docID: "6595461"))
        #expect(ActionIdentifier.classify("__fp/other") == .system(docID: nil))
        #expect(ActionIdentifier.classify("lib:\(repo.value)") == .ours(.library(repo)))
        #expect(ActionIdentifier.classify("i:abc") == .ours(ItemID(raw: "i:abc")))
        #expect(ActionIdentifier.classify("NSFileProviderRootContainerItemIdentifier") == .root)
        #expect(ActionIdentifier.classify("something") == .unknown)
        let shape = ActionIdentifier.shape("__fp/fs/docID(6595461)")
        #expect(shape == "len 22, starts '__fp', prefix no, system-docID")
        #expect(!shape.contains("6595461"))
        #expect(ActionIdentifier.shape("lib:\(repo.value)").hasSuffix("prefix yes, ours"))

        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let server = URL(string: "https://seafile.example")!
        var code: Int32?
        let fp = ItemID(raw: "__fp/fs/docID(6595461)")
        #expect(ActionLink.webURL(server: server, stateDB: dir.appendingPathComponent("none.db").path, id: fp, dbCode: &code) == .failure(.systemID))
        // a database without the items table: the query fails, which is not "not found"
        let path = dir.appendingPathComponent("odd.db").path
        do { let db = try SQLiteDB(path: path); _ = try db.query("CREATE TABLE other (x)") }
        #expect(ActionLink.webURL(server: server, stateDB: path, id: ItemID(raw: "i:abc"), dbCode: &code) == .failure(.dbError))
        #expect(code == 1) // SQLITE_ERROR: no such table
    }

    /// Finding 96: while the system re-imports the domain, working-set signals are held and fire once
    /// at importDidFinish; nothing fires during the hold.
    @Test func f96_signalsHeldDuringReimport() async throws {
        let fired = Mutex(0)
        let d = SignalDebouncer(delay: .milliseconds(10)) { fired.withLock { $0 += 1 } }
        await d.hold()
        #expect(await d.isHeld)
        await d.signal(); await d.signal()
        try await Task.sleep(for: .milliseconds(60))
        #expect(fired.withLock { $0 } == 0)
        await d.release()
        #expect(await LifecycleFixTests.waitFor { fired.withLock { $0 } == 1 })
        try await Task.sleep(for: .milliseconds(40))
        #expect(fired.withLock { $0 } == 1)
        // a hold ends by itself
        await d.hold(for: .milliseconds(1))
        try await Task.sleep(for: .milliseconds(5))
        await d.signal()
        #expect(await LifecycleFixTests.waitFor { fired.withLock { $0 } == 2 })
    }
}

// MARK: HIG review (findings 100-137)

extension MacRetestTests {
    typealias L = LifecycleFixTests

    /// Finding 130: "Why Is There a Copy?" goes by the open conflicts, not by the name. An ordinary file
    /// whose name has ", " and ")" is not a copy; the kept copy is, until its conflict is resolved.
    @Test func f130_keptCopyFlagFollowsOpenConflicts() async throws {
        let original = L.record("/Budget.numbers")
        let copy = L.record("/Budget (Test Mac, 17 Dec 15.04).numbers")
        let lookalike = L.record("/Smith, J (draft).docx")
        let store = try StateStore(path: nil)
        try await store.saveLibraries([L.lib])
        try await store.save(upserts: [original, copy, lookalike], deletes: [])
        try await store.addConflict(ConflictRecord(itemID: original.id, repo: repo, path: original.path, copyPath: copy.path, reason: .editedOnBoth))
        let e = try await L.engine(L.SlowTransport(delay: .milliseconds(1)), store: store)
        #expect(await e.item(copy.id)?.keptCopy == true)
        #expect(await e.item(lookalike.id)?.keptCopy == false)
        #expect(await e.item(original.id)?.keptCopy == false)
        let look = try #require(try await e.needsALook().first { $0.kind == .keptBoth })
        try await e.dismiss(look) // Mark as Resolved
        #expect(await e.item(copy.id)?.keptCopy == false)
    }

    /// Finding 130: the sheet finds the row for the copy it was opened on, and says nothing false otherwise.
    @Test func f130_sheetMatchesTheCopy() async throws {
        let dir = SecurityFixTests.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("state.db").path
        let original = L.record("/Budget.numbers"), copy = L.record("/Budget (Mac, 17 Dec 15.04).numbers"), other = L.record("/Smith, J (draft).docx")
        do {
            let store = try StateStore(path: db)
            try await store.saveLibraries([L.lib])
            try await store.save(upserts: [original, copy, other], deletes: [])
        }
        let look = NeedsALookItem(id: "c1", kind: .keptBoth, library: "Lib", path: original.path, copyPath: copy.path,
                                  itemID: original.id.raw, detail: nil, date: Date())
        #expect(KeptCopies.match([look], stateDB: db, copy: copy.id) == look)
        #expect(KeptCopies.match([look], stateDB: db, copy: other.id) == nil)
        #expect(KeptCopies.explanation(copyName: "Budget (Mac, 17 Dec 15.04).numbers", originalName: "Budget.numbers")
            == "“Budget (Mac, 17 Dec 15.04).numbers” has the changes made on this Mac. “Budget.numbers” has the version from the server. Keep the one you want and delete the other.")
        // an upload the server refused is not a copy in the library
        #expect(KeptCopies.keys([ConflictRecord(itemID: original.id, repo: repo, path: "/a", copyPath: "/staging/x", reason: .uploadRejected)]).isEmpty)
    }

    /// Finding 109: notifications for signed out (once), kept copies (batched), failed uploads (once each)
    /// and imports; nothing for routine sync, and nothing for what was there at launch.
    @Test func f109_notificationsAreSparing() {
        var p = NotificationPolicy()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func snap(_ state: StatusSnapshot.State, _ looks: [NeedsALookItem] = []) -> StatusSnapshot {
            StatusSnapshot(accountID: "a", state: state, needsALook: looks)
        }
        func kept(_ n: Int) -> NeedsALookItem {
            NeedsALookItem(id: "c\(n)", kind: .keptBoth, library: "L", path: "/f\(n).txt", copyPath: "/f\(n) copy.txt", itemID: "i\(n)", detail: nil, date: t0)
        }
        let old = kept(0)
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [old]), now: t0).isEmpty) // baseline
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.syncing, [old]), now: t0).isEmpty)  // routine
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.offline, [old]), now: t0).isEmpty)
        // two copies within the window: one notification at the end of it
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [old, kept(1)]), now: t0.addingTimeInterval(1)).isEmpty)
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [old, kept(1), kept(2)]), now: t0.addingTimeInterval(60)).isEmpty)
        let batch = p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [old, kept(1), kept(2)]),
                             now: t0.addingTimeInterval(1 + NotificationPolicy.batchWindow))
        #expect(batch.map(\.kind) == [.keptBoth])
        #expect(batch.first?.body == "2 files were changed on this Mac and on the server. Both versions of each were kept.")
        // a failed upload: once
        let failed = NeedsALookItem(id: "j9", kind: .uploadFailed, library: "L", path: "/Report.pdf", itemID: "i9", detail: "HTTP 500", date: t0)
        let f1 = p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [failed]), now: t0.addingTimeInterval(400))
        #expect(f1.map(\.kind) == [.uploadFailed] && f1.first?.button == "Try Again" && f1.first?.body.contains("HTTP") == false)
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.upToDate, [failed]), now: t0.addingTimeInterval(401)).isEmpty)
        // signed out: once, again only after signing in and out again
        let s1 = p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.signedOut), now: t0.addingTimeInterval(500))
        #expect(s1.map(\.kind) == [.signedOut] && s1.first?.action == .signIn)
        #expect(p.update(accountID: "a", accountName: "Seafile – h", snapshot: snap(.signedOut), now: t0.addingTimeInterval(501)).isEmpty)
        // kept across launches
        let again = try? JSONDecoder().decode(NotificationPolicy.self, from: JSONEncoder().encode(p))
        #expect(again == p)
        let done = NotificationPolicy.importNotice(accountID: "a", jobID: "j", folder: "Photos", library: "Family", files: 400, stopped: false, reason: nil)
        #expect(done.body == "Imported “Photos” into “Family”: 400 files.")
    }

    /// Finding 118: an invalid alternate address is refused and the saved one kept; only an empty field
    /// removes it.
    @Test func f118_invalidAlternateKeepsTheOldAddress() throws {
        let primary = try AccountConfig.normalize("files.example.org")
        #expect(AlternateAddress.parse("files.example.org:8443/ x", primary: primary, allowInsecureHTTP: false) == .failure(.invalid))
        #expect(AlternateAddress.parse("http://vpn.example.org", primary: primary, allowInsecureHTTP: false) == .failure(.insecure))
        #expect(AlternateAddress.parse("files.example.org", primary: primary, allowInsecureHTTP: false) == .failure(.sameAsPrimary))
        #expect(AlternateAddress.parse("  ", primary: primary, allowInsecureHTTP: false) == .success(nil))
        #expect(AlternateAddress.parse("vpn.example.org", primary: primary, allowInsecureHTTP: false) == .success(URL(string: "https://vpn.example.org")))
        #expect(AlternateAddress.Problem.invalid.description == "Enter a full address, such as https://files.example.org.")
    }

    /// Finding 123: the button that stops a change reaching the server is not "Dismiss": it is
    /// "Don't Upload…", destructive and confirmed; notices are "Mark as Resolved".
    @Test func f123_dontUploadIsDestructiveAndConfirmed() {
        func item(_ k: NeedsALookItem.Kind) -> NeedsALookItem {
            NeedsALookItem(id: "x", kind: k, library: "L", path: "/Report.pdf", itemID: "i", date: Date())
        }
        for k in [NeedsALookItem.Kind.uploadFailed, .readOnlyEdit] {
            #expect(item(k).actions.contains(.dontUpload) && !item(k).actions.contains(.dismiss) && !item(k).actions.contains(.markResolved))
        }
        for k in [NeedsALookItem.Kind.keptBoth, .deleteRefused, .encryptedLibrary] {
            #expect(item(k).actions.contains(.markResolved) && !item(k).actions.contains(.dontUpload) && !item(k).actions.contains(.dismiss))
        }
        let up = item(.uploadFailed)
        #expect(NeedsALookItem.Action.dontUpload.isDestructive && !NeedsALookItem.Action.markResolved.isDestructive)
        #expect(NeedsALookItem.Action.dontUpload.title == "Don't Upload…" && NeedsALookItem.Action.markResolved.title == "Mark as Resolved")
        #expect(up.confirmation(for: .dontUpload) == Confirmation(title: "Stop trying to upload “Report.pdf”?",
                                                                 message: "Your changed file stays on this Mac but won't be uploaded to the server.",
                                                                 confirm: "Don't Upload"))
        #expect(up.confirmation(for: .retry) == nil)
        // every title is title case (finding 105)
        let titles = [NeedsALookItem.Action.openInBrowser, .revealInFinder, .retry, .markResolved, .dontUpload, .signIn].map(\.title)
        #expect(titles == ["Open in Web Browser", "Show in Finder", "Try Again", "Mark as Resolved", "Don't Upload…", "Sign In…"])
        // the kept copy's name is shown (finding 122)
        let k = NeedsALookItem(id: "c", kind: .keptBoth, library: "L", path: "/Budget.numbers", copyPath: "/Budget (Mac, 17 Dec 15.04).numbers", itemID: "i", date: Date())
        #expect(k.detailLine == "Your version: “Budget (Mac, 17 Dec 15.04).numbers”")
    }

    /// Findings 102, 103: our own glyph, a distinct badge per state (signed out is not "needs a look"),
    /// never an iCloud symbol, and a spoken label.
    @Test func f102_f103_menuBarStatesAreDistinct() {
        #expect(MenuBarState.derive(accounts: 0, signedOut: 0, needsALook: 0, states: []) == .notSetUp)
        #expect(MenuBarState.derive(accounts: 2, signedOut: 1, needsALook: 3, states: [.upToDate, nil]) == .signedOut)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 1, states: [.offline]) == .needsALook)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 0, states: [.offline]) == .offline)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 0, states: [.syncing]) == .syncing)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 0, states: [.upToDate]) == .upToDate)
        let badges = MenuBarState.allCases.map(\.badgeSymbol)
        #expect(Set(badges).count == badges.count)
        #expect(!badges.compactMap { $0 }.contains { $0.contains("icloud") })
        #expect(MenuBarState.accessibilityLabel("Up to date") == "Seafile: Up to date")
        #expect(Wording.needsALookButton(1) == "1 Item Needs a Look…" && Wording.needsALookButton(2) == "2 Items Need a Look…") // finding 105
    }

    /// Finding 114: sign-in failures read as sentences, never as the server's raw reply.
    @Test func f114_signInErrorsArePlain() {
        let body = "{\"non_field_errors\":[\"Unable to login with provided credentials.\"]}"
        #expect(SignInProblem.message(SeafileError.server(status: 400, body: body), host: "h") == "The username or password is incorrect.")
        #expect(SignInProblem.message(SeafileError.unauthorized, host: "h") == "The username or password is incorrect.")
        #expect(SignInProblem.message(SeafileError.transport("timed out"), host: "files.example.org")
            == "Seafile couldn't connect to “files.example.org”. Check the address, and that this Mac is online or on your VPN.")
        #expect(SignInProblem.message(SeafileError.notFound, host: "h") == "That address doesn't look like a Seafile server.")
        #expect(SignInProblem.message(NSError(domain: NSURLErrorDomain, code: -1202), host: "h") == "The server's security certificate isn't valid.")
        #expect(SignInProblem.message(OnboardingFailure(.signIn, SeafileError.server(status: 400, body: body)), host: "h") == "The username or password is incorrect.")
        for e: any Error in [SeafileError.server(status: 500, body: body), SeafileError.server(status: 400, body: body)] {
            let m = SignInProblem.message(e, host: "h")
            #expect(!m.contains("status") && !m.contains("non_field_errors"), "\(m)")
        }
    }

    /// Findings 106, 137: plain status words, and "can't reach the server" when the app's watcher gets no
    /// answer for 30 s, whatever the extension last wrote.
    @Test func f137_unreachableServerShowsWithinAMinute() {
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        var r = Reachability()
        r.started(at: t0); r.succeeded(at: t0.addingTimeInterval(1))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(100)))
        // a hung request counts from its start
        r.started(at: t0.addingTimeInterval(200))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(220)))
        #expect(r.isUnreachable(now: t0.addingTimeInterval(231)))
        r.failed(SeafileError.transport("timed out"), at: t0.addingTimeInterval(260))
        #expect(r.isUnreachable(now: t0.addingTimeInterval(261)))
        r.started(at: t0.addingTimeInterval(275)); r.succeeded(at: t0.addingTimeInterval(276))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(277)))
        // a blip that clears on the quick second look never shows
        r.started(at: t0.addingTimeInterval(300)); r.failed(SeafileError.transport("reset"), at: t0.addingTimeInterval(301))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(316)))
        r.started(at: t0.addingTimeInterval(316)); r.succeeded(at: t0.addingTimeInterval(317))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(400)))
        // an answer with an error is an answer
        r.started(at: t0.addingTimeInterval(500)); r.failed(SeafileError.unauthorized, at: t0.addingTimeInterval(501))
        #expect(!r.isUnreachable(now: t0.addingTimeInterval(600)))

        let s = StatusSnapshot(accountID: "a", state: .upToDate, lastSync: t0)
        #expect(s.shown(serverUnreachable: true).state == .offline)
        #expect(s.shown(serverUnreachable: false, systemPending: 0) == s)
        #expect(StatusSnapshot(accountID: "a", state: .signedOut).shown(serverUnreachable: true).state == .signedOut)
        #expect(s.shown(serverUnreachable: true).line(now: t0.addingTimeInterval(3 * 3600)) == "Can't reach the server. Last synced 3 hours ago.")
        #expect(RelativeTime.ago(t0, now: t0.addingTimeInterval(86400 * 2)) == "2 days ago")
        #expect(RelativeTime.ago(t0, now: t0.addingTimeInterval(60)) == "1 minute ago")
    }

    /// Finding 119: the confirmation says what happens, including changes not uploaded yet.
    @Test func f119_removeSaysWhatHappens() {
        #expect(RemoveAccountText.title("Seafile – h") == "Remove “Seafile – h” from this Mac?")
        #expect(RemoveAccountText.message(pending: 0).hasPrefix("Its files will no longer appear in Finder on this Mac. Everything already uploaded stays on the server."))
        #expect(RemoveAccountText.message(pending: 3).contains("3 changes haven't been uploaded yet. They will be saved in a folder on this Mac."))
        #expect(RemoveAccountText.message(pending: 1).contains("1 change hasn't been uploaded yet. It will be saved in a folder on this Mac."))
        #expect(RemoveAccountText.done(folder: "Seafile (Removed)") == "Changes that weren't uploaded were saved to “Seafile (Removed)”.")
    }

    /// Finding 125: running, stopped and finished imports each say one thing; a stopped one can run again.
    @Test func f125_importRows() {
        var j = ImportJob(accountID: "a", repo: repo.value, libraryName: "Family", destination: "/", bookmark: Data(), displayName: "Photos")
        j.filesDone = 120; j.filesTotal = 400
        #expect(j.row == .running && j.runningTitle == "Importing “Photos” into “Family”" && j.progressLine == "120 of 400 files")
        j.fail("the server couldn't be reached")
        #expect(j.row == .stopped && j.stoppedLine == "Import of “Photos” stopped: the server couldn't be reached")
        j.restart()
        #expect(j.row == .running && j.lastError == nil)
        j.complete(ImportRunner.Progress(filesDone: 400, filesTotal: 400, bytesDone: 1, bytesTotal: 1, skippedExisting: 12, failed: 0))
        #expect(j.row == .done && j.doneLine == "Imported “Photos”: 400 files, 12 already there")
        j.restart() // only a stopped import restarts
        #expect(j.row == .done)
        var c = ImportJob(accountID: "a", repo: repo.value, libraryName: "Family", destination: "/", bookmark: Data(), displayName: "X")
        c.cancel()
        #expect(c.row == .hidden)
        #expect(ImportText.reason(SeafileError.transport("x")) == "the server couldn't be reached")
    }

    /// Findings 132, 133, 134: the sheet's words, its Sign In link, the trash link and permission texts.
    @Test func f132_f133_f134_finderTexts() throws {
        let u = try #require(ActionSheetText.signInURL(accountID: "0a1b2c3d-0000-4000-8000-000000000000"))
        #expect(u.absoluteString == "seafile-provider://sign-in/0a1b2c3d-0000-4000-8000-000000000000")
        #expect(AppURL.parse(u) == .signIn(accountID: "0a1b2c3d-0000-4000-8000-000000000000"))
        #expect(AppURL.parse(URL(string: "seafile-provider://")!) == .open)
        #expect(AppURL.parse(URL(string: "https://example.org/sign-in/x")!) == nil)
        let all = [ActionSheetText.signedOutMessage, ActionSheetText.cantSyncMessage, ActionSheetText.unknownAction, ActionSheetText.noDomain]
            + [ActionLink.Failure.noItem, .noAccount, .noState, .notFound, .noURL, .dbError, .systemID].map(ActionSheetText.linkFailure)
        #expect(!all.contains { $0.contains("menu bar") })
        let server = URL(string: "https://files.example.org")!
        #expect(WebLinks.trashURL(server: server, repo: repo)?.absoluteString == "https://files.example.org/repo/\(repo.value)/trash/")
        #expect(WebLinks.trashURL(server: server, repo: repo, path: "/Docs")?.absoluteString == "https://files.example.org/repo/\(repo.value)/trash/?path=/Docs")
        #expect(PermissionText.readOnly.contains("copy it to another folder"))
        #expect(PermissionText.encrypted.contains("Open it on the website"))
    }

    /// Finding 112: plain http is offered only after the secure address failed for want of an answer.
    @Test func f112_plainHTTPOnlyAfterTheSecureAddressFails() {
        #expect(OnboardingText.offerPlainHTTP(typed: "files.example.org", error: SeafileError.transport("refused")))
        #expect(!OnboardingText.offerPlainHTTP(typed: "files.example.org", error: SeafileError.unauthorized))
        #expect(!OnboardingText.offerPlainHTTP(typed: "https://files.example.org", error: SeafileError.transport("refused")))
        #expect(OnboardingText.offerPlainHTTP(typed: "http://files.example.org", error: AccountConfig.Problem.insecure("http://files.example.org")))
    }

    /// Finding 107: a problem in the menu says what to do and offers the fix.
    @Test func f107_problemsOfferTheFix() {
        #expect(AppProblem.loginItem.action == .openLoginItemsSettings && AppProblem.loginItem.button == "Open Login Items Settings")
        for p in [AppProblem.loginItem, .inbox, .accounts, .keychain, .signOut, .importFailed("x")] {
            #expect(!p.message.contains("Error") && !p.message.contains("(") , "\(p.message)")
        }
    }
}

// MARK: 154 (Mac notification test on 50ac55b)

extension MacRetestTests {
    /// Finding 154: a revoked device showed "Signed out" only about 4 minutes later (at Sync Now). The
    /// watcher's poll gets the 401: it signals once at that poll, keeps its normal interval (no back-off:
    /// it is an answer, not an outage), and the shown status is "Signed out" whatever the extension wrote.
    @Test func f154_refusedTokenIsSignedOutWithinOnePoll() async throws {
        let dir = SecurityFixTests.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let refuse = Mutex(true)
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/api2/repos/") {
                return refuse.withLock { $0 } ? HTTPResponse(status: 401, body: Data(#"{"detail":"Invalid token"}"#.utf8))
                                              : HTTPResponse(status: 200, body: Data("[]".utf8))
            }
            return HTTPResponse(status: 404)
        }
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x",
                                   retry: RetryPolicy(maxAttempts: 1, baseDelay: .milliseconds(1), maxDelay: .milliseconds(1)))
        let got = Mutex<[ServerWatch.Reason]>([])
        let w = ServerWatch(client: client, file: HeadsFile(url: dir.appendingPathComponent("h.json")), websockets: nil,
                            pollInterval: .seconds(30)) { r in got.withLock { $0.append(r) } }
        #expect(await w.pollOnce())
        #expect(await w.tokenRefused)
        #expect(got.withLock { $0 } == [.signedOut])
        #expect(await w.delay == .seconds(30))
        #expect(!(await w.reach.isUnreachable(now: Date().addingTimeInterval(120))))
        _ = await w.pollOnce()
        #expect(got.withLock { $0 } == [.signedOut]) // told once
        #expect(await w.delay == .seconds(30))
        #expect(WatchCommands.commands(for: .signedOut).isEmpty)
        let up = StatusSnapshot(accountID: "a", state: .upToDate)
        #expect(up.shown(serverUnreachable: false, tokenRefused: true).state == .signedOut)
        #expect(up.shown(serverUnreachable: false, tokenRefused: true).line() == "Signed out")
        // signed in again: the next poll clears it
        refuse.withLock { $0 = false }
        _ = await w.pollOnce()
        #expect(!(await w.tokenRefused))
    }
}
