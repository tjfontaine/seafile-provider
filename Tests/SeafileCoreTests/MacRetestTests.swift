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

    /// Finding 81: a copy staged by this process (a createItem the system replays at launch, before the
    /// engine is up) survives the start-up sweep; true orphans still go, and so does ours once released.
    @Test func f81_stagedCopyOutlivesTheStartupSweep() throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try Self.file(dir, Data("hello".utf8))
        let staging = StagingArea(directory: dir.appendingPathComponent("staging"))
        let mine = try staging.stage(src)
        let orphan = staging.directory.appendingPathComponent("left-by-a-killed-process").path
        _ = FileManager.default.createFile(atPath: orphan, contents: Data("x".utf8))
        staging.removeOrphans(keeping: [])
        #expect(FileManager.default.fileExists(atPath: mine))
        #expect(!FileManager.default.fileExists(atPath: orphan))
        staging.release(mine)
        staging.removeOrphans(keeping: [])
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
        #expect(DomainFormat.current == 2)
        #expect(DomainFormat.plan(registered: false, stored: nil, escalated: false, registeredSyncsTrash: nil).isEmpty)
        #expect(DomainFormat.plan(registered: true, stored: nil, escalated: false, registeredSyncsTrash: nil) == [.reAdd, .reimport])
        #expect(DomainFormat.plan(registered: true, stored: 1, escalated: false, registeredSyncsTrash: true) == [.reAdd, .reimport])
        #expect(DomainFormat.plan(registered: true, stored: 2, escalated: false, registeredSyncsTrash: false).isEmpty)
        #expect(DomainFormat.plan(registered: true, stored: 2, escalated: false, registeredSyncsTrash: nil).isEmpty)
        #expect(DomainFormat.plan(registered: true, stored: 2, escalated: false, registeredSyncsTrash: true) == [.removeAndAdd])
        #expect(DomainFormat.plan(registered: true, stored: 2, escalated: true, registeredSyncsTrash: true).isEmpty)
        #expect(DomainFormat.key("a") != DomainFormat.escalatedKey("a"))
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
        #expect(await LifecycleFixTests.waitFor({ got.withLock { $0.contains(.changed(repo)) } }, within: .seconds(2)))
        await w.stop()
        reader.cancel()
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
            let inUse = Set(try await store.journal(states: [.pending, .sent, .failed]).compactMap(\.stagedFile))
            staging.removeOrphans(keeping: inUse) // as ExtensionRuntime.bootstrap does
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
