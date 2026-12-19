import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Second review, P2 findings (214-217, 219, 231, 236; docs: seafile-provider-review-2026-12-18.md, Round 2).
@Suite struct Review2P2Tests {
    // 214: the same name in another Unicode normalization is not a keep-both, and a move records the
    // server's spelling of the name.
    @Test func f214_normalizationIsNotANewName() {
        let nfd = "Cafe\u{301}.txt", nfcName = "Caf\u{E9}.txt"
        #expect(UploadResult.isKeptBoth(stored: nfcName, requested: nfd) == false)
        #expect(UploadResult.isKeptBoth(stored: "Caf\u{E9} (1).txt", requested: nfd) == true)
        let d = Dirent(id: .empty, mode: 0o100644, mtime: 0, name: nfcName)
        #expect(OperationExecutor.landed("/docs/" + nfd, d) == "/docs/" + nfcName)
        #expect(OperationExecutor.landed("/docs/" + nfd, nil) == "/docs/" + nfd)
        let other = Dirent(id: .empty, mode: 0o100644, mtime: 0, name: "else.txt")
        #expect(OperationExecutor.landed("/docs/a.txt", other) == "/docs/a.txt")
    }

    // 216: which changes from an older tree could undo a write of ours that finished since.
    @Test func f216_changesThatTouchOurWrites() {
        let repo = RepoID("11111111-2222-3333-4444-555555555555")!
        var a = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/docs/x.txt")
        a.state = .done
        var m = JournalEntry(kind: .move, itemID: .mint(), repo: repo, path: "/old", targetPath: "/new")
        m.state = .done
        let fresh = SyncEngine.freshPaths([a, m])
        #expect(fresh == ["/docs/x.txt", "/old", "/new"])
        let f = Dirent(id: .empty, mode: 0o100644, mtime: 0, name: "x.txt")
        let dir = Dirent(id: .empty, mode: 0o40000, mtime: 0, name: "docs")
        #expect(SyncEngine.touches(.deleted(path: "/docs/x.txt", entry: f), fresh))
        #expect(SyncEngine.touches(.deleted(path: "/docs", entry: dir), fresh)) // a folder holding it
        #expect(SyncEngine.touches(.modified(path: "/docs/x.txt", old: f, new: f), fresh))
        #expect(SyncEngine.touches(.added(path: "/new/inside.txt", entry: f), fresh)) // inside a folder of ours
        #expect(SyncEngine.touches(.renamed(from: "/docs", to: "/d2", old: dir, new: dir), fresh))
        #expect(!SyncEngine.touches(.modified(path: "/docs", old: dir, new: dir), fresh)) // a folder above, edited
        #expect(!SyncEngine.touches(.added(path: "/docs/y.txt", entry: f), fresh))
        #expect(!SyncEngine.touches(.deleted(path: "/docs/x.txt.bak", entry: f), fresh))
    }

    // 231: signing out reaches the extension, is done locally, and round-trips through the inbox file.
    @Test func f231_signedOutCommand() throws {
        #expect(AppCommand.signedOut.isLocal)
        let data = try JSONEncoder().encode([AppCommand.signedIn, .signedOut])
        #expect(try JSONDecoder().decode([AppCommand].self, from: data) == [.signedIn, .signedOut])
    }

    // 237: a file saved into the kept folder between the look through and the removal stays.
    @Test func f237_preservedFolderRaceKeepsTheFile() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2-237-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("a/.DS_Store"))
        defer { try? fm.removeItem(at: root) }
        let late = root.appendingPathComponent("a/b/late.txt")
        let r = PreservedOnUpgrade.handle(root, afterScan: { try? Data("saved".utf8).write(to: late) })
        #expect(fm.fileExists(atPath: late.path), "the late file is never removed")
        #expect(r == .kept(root, files: 1))
        // and with nothing arriving, the empty folders go, bottom-up
        try fm.removeItem(at: late)
        #expect(PreservedOnUpgrade.handle(root) == .emptyRemoved(root))
        #expect(!fm.fileExists(atPath: root.path))
    }

    // 240: requests that need an endpoint at the same time share one probe.
    @Test func f240_oneProbeForConcurrentRequests() async throws {
        final class Pings: HTTPTransport, @unchecked Sendable {
            let n = Mutex(0)
            func send(_ r: HTTPRequest) async throws -> HTTPResponse {
                n.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(100))
                return HTTPResponse(status: 200, body: Data("\"pong\"".utf8))
            }
        }
        let t = Pings()
        let sel = EndpointSelector(candidates: [URL(string: "https://a.example")!], transport: t)
        try await withThrowingTaskGroup(of: URL.self) { g in
            for _ in 0..<20 { g.addTask { try await sel.select() } }
            for try await u in g { #expect(u.host == "a.example") }
        }
        #expect(t.n.withLock { $0 } == 1)
        await sel.invalidate()
        _ = try await sel.select()
        #expect(t.n.withLock { $0 } == 2)
    }

    // 235: a sealed inbox line copied and appended again is not taken a second time.
    @Test func f235_inboxLineTakenOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-235-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = CommandInbox(directory: dir, accountID: "acct", seal: ConfigSeal(key: Array(repeating: 7, count: 32)))
        try inbox.post(.syncNow)
        let line = try Data(contentsOf: inbox.url)
        #expect(inbox.drain() == [.syncNow])
        try line.write(to: inbox.url) // the copied line, replayed
        #expect(inbox.drain().isEmpty)
        try inbox.post(.syncNow) // a new post of the same command is taken
        #expect(inbox.drain() == [.syncNow])
        // and a fresh inbox object (the extension relaunched) still remembers
        try line.write(to: inbox.url)
        #expect(CommandInbox(directory: dir, accountID: "acct", seal: ConfigSeal(key: Array(repeating: 7, count: 32))).drain().isEmpty)
    }

    // 236: an import reads only regular files reached without following a link.
    @Test func f236_importFollowsNoLinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2-236-\(UUID().uuidString)")
        let outside = fm.temporaryDirectory.appendingPathComponent("r2-236-out-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: outside) }
        try Data("ok".utf8).write(to: root.appendingPathComponent("real/a.txt"))
        try Data("secret".utf8).write(to: outside.appendingPathComponent("a.txt"))
        #expect(try FileSource(root: root, relativePath: "real/a.txt").size == 2)
        // a folder swapped for a link, and a file swapped for one
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("real/b.txt"), withDestinationURL: outside.appendingPathComponent("a.txt"))
        #expect(throws: (any Error).self) { _ = try FileSource(root: root, relativePath: "linked/a.txt") }
        #expect(throws: (any Error).self) { _ = try FileSource(root: root, relativePath: "real/b.txt") }
        #expect(throws: (any Error).self) { _ = try FileSource(root: root, relativePath: "real") } // not a file
        #expect(throws: (any Error).self) { _ = try FileSource(root: root, relativePath: "../x") }
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Review2P2ScratchTests {
    typealias R = ReviewScratchTests

    /// Runs `body` once, right after the engine reads the library's head (inside a sync, before the diff).
    final class Once: Sendable {
        let fired = Mutex(false)
        func take() -> Bool { fired.withLock { was in defer { was = true }; return !was } }
        var done: Bool { fired.withLock { $0 } }
    }

    /// Starts `write` and returns once the journal has it done (a write ends by catching up with the
    /// running sync, so waiting for its return inside that sync's request would never end).
    static func whileSyncing(_ e: SyncEngine, path: String, _ write: @escaping @Sendable () async throws -> ItemID?) async throws -> Task<ItemID?, any Error> {
        let t = Task { try await write() }
        let until = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < until {
            if try await e.store.journal(states: [.done]).contains(where: { nfc($0.path) == nfc(path) || $0.targetPath.map(nfc) == nfc(path) }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return t
    }

    static func afterHead(_ env: R.Env, _ body: @escaping @Sendable () async throws -> Void) -> Once {
        let once = Once()
        env.hooks.set(after: { r, resp in
            guard r.url.path.hasSuffix("/commit/HEAD"), resp.status == 200, once.take() else { return }
            try await body()
        })
        return once
    }

    // 216: a file we upload again while a sync runs is not removed by that sync's older delete.
    @Test func f216_freshWriteSurvivesAnOlderDiff() async throws {
        try await R.withEngine("r2-216") { env in
            let e = env.engine
            _ = try await R.put(env, "/", "x.txt", Data("1".utf8))
            _ = try await e.sync(env.repo)
            let old = try #require(await e.map.id(repo: env.repo, path: "/x.txt"))
            try await env.other.delete(env.repo, path: "/x.txt", isDirectory: false) // someone else deletes it
            _ = try? await e.delete(old, baseContentVersion: nil) // the system hears it went
            let made = Mutex<Task<ItemID?, any Error>?>(nil)
            let staged = try R.stage(env, Data("1".utf8)) // the same bytes: the old delete names this very file
            let fired = Self.afterHead(env) {
                // meanwhile it is saved again here (a new file: the old one is gone on the server)
                let t = try await Self.whileSyncing(e, path: "/x.txt") {
                    try await e.create(in: env.lib, name: "x.txt", isDirectory: false, stagedFile: staged, mtime: nil).id
                }
                made.withLock { $0 = t }
            }
            _ = try await e.sync(env.repo)
            env.hooks.clear()
            #expect(fired.done)
            let id = try #require(try await made.withLock { $0 }?.value)
            #expect(await e.item(id) != nil, "the file saved during the sync is still there")
            #expect(try await R.content(env, "/x.txt") == Data("1".utf8))
            _ = try await e.sync(env.repo) // and the next sync settles on the server's state
            #expect(await e.item(id) != nil)
        }
    }

    // 215: a rename made while the first full sync runs does not remove the item (or its subtree).
    @Test func f215_renameDuringTheFirstSync() async throws {
        try await R.withEngine("r2-215") { env in
            try await env.other.makeDirectory(env.repo, path: "/f")
            _ = try await R.put(env, "/f", "in.txt", Data("i".utf8))
            // a second Mac (a new state) lists the library first, then syncs it in full
            let e = try await SyncEngine(client: env.client, store: try StateStore(path: nil), deviceName: "Test Mac 2")
            _ = try await e.refreshLibraries()
            _ = try await e.children(of: env.lib) // the quick listing; a full sync starts behind it
            _ = try await e.sync(env.repo)
            await e.shutdown()
            // again, with a rename of "f" while the full sync runs
            let e2 = try await SyncEngine(client: env.client, store: try StateStore(path: nil), deviceName: "Test Mac 3")
            _ = try await e2.refreshLibraries()
            let kept = Mutex<Task<ItemID?, any Error>?>(nil)
            let fired = Self.afterHead(env) {
                let t = try await Self.whileSyncing(e2, path: "/g") {
                    guard let f = await e2.map.id(repo: env.repo, path: "/f") else { return nil }
                    _ = try await e2.move(f, toParent: env.lib, newName: "g")
                    return f
                }
                kept.withLock { $0 = t }
            }
            _ = try await e2.children(of: env.lib)
            _ = try await e2.sync(env.repo)
            env.hooks.clear()
            #expect(fired.done)
            let f = try #require(try await kept.withLock { $0 }?.value)
            #expect(await e2.item(f)?.filename == "g", "the renamed folder keeps its id")
            await e2.shutdown()
        }
    }

    // 238: a library missing from two lists a moment apart (one hiccup) stays; missing for longer, it goes.
    @Test func f238_libraryGoesOnlyAfterAWhile() async throws {
        try await R.withEngine("r2-238") { env in
            let e = env.engine
            env.hooks.set(before: { r in
                r.method == "GET" && r.url.path.hasSuffix("/api2/repos") ? .answer(HTTPResponse(status: 200, body: Data("[]".utf8))) : .pass
            })
            _ = try await e.refreshLibraries(); _ = try await e.refreshLibraries()
            #expect(await e.libraries[env.repo] != nil, "kept: missing twice within moments")
            await e.setLibraryGoneAfter(0.5)
            try await Task.sleep(for: .milliseconds(600))
            _ = try await e.refreshLibraries()
            env.hooks.clear()
            #expect(await e.libraries[env.repo] == nil, "gone: missing for longer than the grace")
        }
    }

    // 239: a folder whose recursive listing can't be read (too large) is still deleted, checked folder by
    // folder; a file added on the server still refuses the delete.
    @Test func f239_largeFolderDeletesWithoutTheListing() async throws {
        try await R.withEngine("r2-239") { env in
            let e = env.engine
            try await env.other.makeDirectory(env.repo, path: "/big")
            try await env.other.makeDirectory(env.repo, path: "/big/inner")
            for i in 0..<3 { _ = try await R.put(env, "/big/inner", "f\(i).txt", Data("\(i)".utf8)) }
            _ = try await e.sync(env.repo)
            let big = try #require(await e.map.id(repo: env.repo, path: "/big"))
            env.hooks.set(before: { r in
                r.url.query?.contains("recursive=1") == true ? .answer(HTTPResponse(status: 500, body: Data("too large".utf8))) : .pass
            })
            #expect(try await e.delete(big, baseContentVersion: nil))
            env.hooks.clear()
            #expect(try await env.other.dirent(env.repo, path: "/big") == nil)
            // changed on the server since: the listing is read, and the new file refuses the delete
            try await env.other.makeDirectory(env.repo, path: "/two")
            _ = try await R.put(env, "/two", "a.txt", Data("a".utf8))
            _ = try await e.sync(env.repo)
            let two = try #require(await e.map.id(repo: env.repo, path: "/two"))
            _ = try await R.put(env, "/two", "theirs.txt", Data("t".utf8))
            env.hooks.set(before: { r in
                r.url.query?.contains("recursive=1") == true ? .answer(HTTPResponse(status: 500, body: Data("too large".utf8))) : .pass
            })
            #expect(try await e.delete(two, baseContentVersion: nil) == false)
            env.hooks.clear()
            #expect(try await R.content(env, "/two/theirs.txt") == Data("t".utf8))
        }
    }

    // 242: a name with a quote or a backslash is stored as it is, not with "%22".
    @Test func f242_quoteInAFileName() async throws {
        try await R.withEngine("r2-242") { env in
            for name in ["say \"hi\".txt", "back\\slash.txt"] {
                let made = try await env.engine.create(in: env.lib, name: name, isDirectory: false, stagedFile: try R.stage(env, Data("q".utf8)), mtime: nil)
                #expect(made.filename == name)
                #expect(try await env.other.dirent(env.repo, path: "/" + name)?.name == name)
            }
        }
    }

    // 217: a folder deleted with an upload still waiting inside stays deleted; the upload is cancelled.
    @Test func f217_deleteFolderWithAWaitingUpload() async throws {
        try await R.withEngine("r2-217") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "gone", isDirectory: true, stagedFile: nil, mtime: nil)
            env.hooks.set(before: { r in r.isUpload ? .answer(HTTPResponse(status: 500, body: Data())) : .pass })
            _ = try? await e.create(in: folder.id, name: "w.txt", isDirectory: false, stagedFile: try R.stage(env, Data("w".utf8)), mtime: nil)
            env.hooks.clear()
            #expect(try await e.store.journal(states: SyncEngine.openStates).contains { $0.path == "/gone/w.txt" })
            #expect(try await e.delete(folder.id, baseContentVersion: nil))
            await e.recoverJournal() // what a launch or a retry would do
            #expect(try await env.other.dirent(env.repo, path: "/gone") == nil, "the folder was not made again")
            #expect(try await e.store.journal(states: SyncEngine.openStates).contains { $0.path == "/gone/w.txt" } == false)
        }
    }
}
