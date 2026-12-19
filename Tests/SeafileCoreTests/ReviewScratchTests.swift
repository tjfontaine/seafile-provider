import Foundation
import Testing
import Synchronization
@testable import SeafileCore

/// A transport that lets a test act around chosen requests: run code before a request goes out, after
/// its answer arrives (before the caller sees it), lose the answer, or answer for the server.
final class HookTransport: HTTPTransport, @unchecked Sendable {
    /// `loseResponseIfAccepted`: like loseResponse, but only when the server accepted (2xx); a refusal is
    /// delivered (the fork refuses the first update's feature probe without committing anything).
    enum Action: Sendable { case pass, loseResponse, loseResponseIfAccepted, answer(HTTPResponse), cancelBeforeSending }
    typealias Before = @Sendable (HTTPRequest) async throws -> Action
    typealias After = @Sendable (HTTPRequest, HTTPResponse) async throws -> Void
    let inner: HTTPTransport
    private let hooks = Mutex<(before: Before?, after: After?)>((nil, nil))
    init(inner: HTTPTransport = URLSessionTransport()) { self.inner = inner }
    func set(before: Before? = nil, after: After? = nil) { hooks.withLock { $0 = (before, after) } }
    func clear() { set() }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (before, after) = hooks.withLock { $0 }
        switch try await before?(request) ?? .pass {
        case .pass: break
        case .cancelBeforeSending: throw CancellationError()
        case .answer(let r): return r
        case .loseResponse:
            _ = try await inner.send(request)
            throw SeafileError.transport("simulated: connection dropped after the server answered")
        case .loseResponseIfAccepted:
            let r = try await inner.send(request)
            if (200..<300).contains(r.status) { throw SeafileError.transport("simulated: connection dropped after the server answered") }
            return r
        }
        let r = try await inner.send(request)
        try await after?(request, r)
        return r
    }
}

extension HTTPRequest {
    var isUpload: Bool { method == "POST" && (url.path.contains("/upload-api") || url.path.contains("/update-api") || url.path.contains("/upload-blks-api")) }
    var isUpdate: Bool { method == "POST" && url.path.contains("/update-api") }
    var isBlockCommit: Bool { method == "POST" && url.path.contains("/upload-blks-api") }
    var formText: String { String(decoding: body ?? Data(), as: UTF8.self) }
}

/// Engine-level regression tests for the 2026-12-18 review (finding numbers in the names), on the
/// scratch server, with faults injected through HookTransport.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct ReviewScratchTests {
    struct Env {
        let client: SeafileClient   // through the hooks (the engine's)
        let other: SeafileClient    // someone else (web, another Mac)
        let hooks: HookTransport
        let engine: SyncEngine
        let repo: RepoID
        let lib: ItemID
        let dir: URL
    }

    static func withEngine(_ name: String, _ body: (Env) async throws -> Void) async throws {
        let other = try await Scratch.client()
        let hooks = HookTransport()
        let url = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: hooks, probeTimeout: 2), transport: hooks)
        try await Scratch.signIn(c)
        let repo = try await other.createLibrary(name: "review-\(name)-\(UInt32.random(in: 0...UInt32.max))")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let e = try await SyncEngine(client: c, store: try StateStore(path: dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
            _ = try await e.refreshLibraries()
            _ = try await e.sync(repo)
            try await body(Env(client: c, other: other, hooks: hooks, engine: e, repo: repo, lib: .library(repo), dir: dir))
        } catch {
            hooks.clear()
            try? await other.deleteLibrary(repo)
            throw error
        }
        hooks.clear()
        try await other.deleteLibrary(repo)
    }

    static func stage(_ env: Env, _ data: Data) throws -> String {
        let u = env.dir.appendingPathComponent("staged-\(UUID().uuidString)")
        try data.write(to: u)
        return u.path
    }

    static func put(_ env: Env, _ dir: String, _ name: String, _ data: Data) async throws -> ObjectID {
        try await env.other.upload(env.repo, parentDir: dir, name: name, source: DataSource(data), precondition: .mustNotExist).fileID
    }

    static func overwrite(_ env: Env, _ path: String, _ data: Data) async throws {
        let cur = try #require(try await env.other.fileID(env.repo, path: path))
        let (dir, name) = OperationExecutor.split(path)
        _ = try await env.other.upload(env.repo, parentDir: dir, name: name, source: DataSource(data), precondition: .expectFileID(cur))
    }

    static func content(_ env: Env, _ path: String) async throws -> Data? {
        guard let d = try await env.other.dirent(env.repo, path: path), !d.isDirectory else { return nil }
        let layout = try await BlockReader(client: env.other, repo: env.repo).layout(file: d.id)
        return try await BlockReader(client: env.other, repo: env.repo).read(layout, range: 0..<layout.size)
    }

    static func idsAtPaths(_ env: Env) async -> [String: Int] {
        var n: [String: Int] = [:]
        for i in await env.engine.allItems() where i.repo == env.repo && i.kind != .library { n[nfc(i.path), default: 0] += 1 }
        return n
    }

    static func open(_ env: Env) async throws -> [JournalEntry] { try await env.engine.store.journal(states: [.pending, .sent, .failed]) }

    // MARK: P0

    /// Finding 3: a sync that runs while a create is in flight (after the server committed, before the
    /// create finishes) must not mint a second id for the path.
    @Test func f03_syncDuringCreateKeepsOneIDPerPath() async throws {
        try await Self.withEngine("f03") { env in
            let e = env.engine, repo = env.repo
            env.hooks.set(after: { r, _ in if r.isUpload { _ = try await e.sync(repo) } })
            let made = try await e.create(in: env.lib, name: "new.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("x".utf8)), mtime: nil)
            env.hooks.set(after: { r, _ in if r.method == "POST" && r.url.path.hasSuffix("/dir/") { _ = try await e.sync(repo) } })
            let folder = try await e.create(in: env.lib, name: "Folder", isDirectory: true, stagedFile: nil, mtime: nil)
            env.hooks.clear()
            _ = try await e.sync(repo)
            let counts = await Self.idsAtPaths(env)
            #expect(counts["/new.txt"] == 1 && counts["/Folder"] == 1)
            #expect(await e.item(made.id)?.path == "/new.txt")
            #expect(await e.item(folder.id)?.path == "/Folder")
            // merge into a folder that already exists and is known: the existing id is the created item
            _ = try await env.other.makeDirectory(repo, path: "/Known")
            _ = try await e.sync(repo)
            let known = try #require(try await e.children(of: env.lib).first { $0.filename == "Known" })
            let again = try await e.create(in: env.lib, name: "Known", isDirectory: true, stagedFile: nil, mtime: nil)
            #expect(again.id == known.id)
            #expect(await Self.idsAtPaths(env)["/Known"] == 1)
        }
    }

    /// Finding 4: the server committed but the answer was lost: the write is finished, not reported as a
    /// failure (the system would retry and make a duplicate), and nothing stays open to replay.
    @Test func f04_lostResponseAfterCommitIsFinishedNotRetried() async throws {
        try await Self.withEngine("f04") { env in
            let e = env.engine
            env.hooks.set(before: { r in r.isUpload ? .loseResponseIfAccepted : .pass })
            let made = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("a".utf8)), mtime: nil)
            let edited = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try Self.stage(env, Data("b".utf8)), mtime: nil)
            env.hooks.clear()
            #expect(edited.id == made.id)
            #expect(try await Self.content(env, "/a.txt") == Data("b".utf8))
            #expect(try await Self.open(env).isEmpty)
            #expect(await e.item(made.id)?.hasLocalChanges == false)
            _ = try await e.sync(env.repo)
            #expect(await Self.idsAtPaths(env)["/a.txt"] == 1)
            #expect(try await env.other.listDirectory(env.repo, path: "/").count == 1) // no keep-both copy
        }
    }

    /// Finding 4: a cancellation is not an attempt; a newer write for the same item supersedes an older
    /// open one (cancelled, staged copy removed) instead of both replaying later.
    @Test func f04_cancellationAndSupersede() async throws {
        try await Self.withEngine("f04b") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "doc.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("1".utf8)), mtime: nil)
            env.hooks.set(before: { r in r.isUpload ? .cancelBeforeSending : .pass })
            let staged1 = try Self.stage(env, Data("2".utf8))
            await #expect(throws: (any Error).self) {
                _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: staged1, mtime: nil)
            }
            env.hooks.clear()
            let first = try #require(try await Self.open(env).first)
            #expect(first.attempts == 0 && first.state == .pending)
            #expect(await e.item(made.id)?.hasLocalChanges == true)
            // the system retries with newer content
            _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try Self.stage(env, Data("3".utf8)), mtime: nil)
            #expect(try await Self.open(env).isEmpty)
            #expect(try await e.store.journalEntry(first.opID)?.state == .cancelled)
            #expect(!FileManager.default.fileExists(atPath: staged1))
            await e.recoverJournal() // nothing stale replays
            #expect(try await Self.content(env, "/doc.txt") == Data("3".utf8))
            #expect(await e.item(made.id)?.hasLocalChanges == false)
            #expect(try await e.conflicts().isEmpty)
        }
    }

    /// Finding 5: "Try again" runs only the chosen entry, and never one that is running.
    @Test func f05_retryRunsOnlyTheChosenEntry() async throws {
        try await Self.withEngine("f05") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("a".utf8)), mtime: nil)
            let b = try await e.create(in: env.lib, name: "b.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("b".utf8)), mtime: nil)
            env.hooks.set(before: { r in r.isUpload ? .answer(HTTPResponse(status: 500)) : .pass })
            for (item, v) in [(a, "a2"), (b, "b2")] {
                _ = try? await e.modifyContents(item.id, baseContentVersion: item.contentVersion, stagedFile: try Self.stage(env, Data(v.utf8)), mtime: nil)
            }
            env.hooks.clear()
            let entries = try await Self.open(env)
            #expect(entries.count == 2)
            let ea = try #require(entries.first { $0.itemID == a.id })
            try await e.retryEntry(ea.opID)
            #expect(try await Self.content(env, "/a.txt") == Data("a2".utf8))
            #expect(try await Self.content(env, "/b.txt") == Data("b".utf8)) // untouched
            #expect(try await Self.open(env).map(\.itemID) == [b.id])
        }
    }

    /// Finding 6: a save made elsewhere right after ours is not recorded as ours (the entry comes from
    /// our upload's answer), so the next sync reports it as a server change. Also a >64 MiB update.
    @Test func f06_modifyRecordsOurVersionAndLargeUpdates() async throws {
        try await Self.withEngine("f06") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "m.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("v1".utf8)), mtime: nil)
            let mine = Data("mine".utf8)
            let other = env.other, repo = env.repo
            env.hooks.set(after: { r, resp in
                if r.isUpload, (200..<300).contains(resp.status) { // after the update that landed (not a refused probe)
                    let cur = try await other.fileID(repo, path: "/m.txt")!
                    _ = try await other.upload(repo, parentDir: "/", name: "m.txt", source: DataSource(Data("theirs-after".utf8)), precondition: .expectFileID(cur))
                }
            })
            let edited = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try Self.stage(env, mine), mtime: nil)
            env.hooks.clear()
            #expect(edited.fileID == (try ContentHasher().hash(DataSource(mine)).fileID))
            _ = try await e.sync(env.repo)
            let after = try #require(await e.item(made.id))
            #expect(after.fileID == (try ContentHasher().hash(DataSource(Data("theirs-after".utf8))).fileID))

            // a big update (chunked/blocks): the result must be exactly our content
            let big = pseudoRandom(130 << 20, seed: 21)
            let bigItem = try await e.create(in: env.lib, name: "big.bin", isDirectory: false, stagedFile: try Self.stage(env, Data(big.prefix(1 << 20))), mtime: nil)
            let bigEdit = try await e.modifyContents(bigItem.id, baseContentVersion: bigItem.contentVersion, stagedFile: try Self.stage(env, big), mtime: nil)
            #expect(bigEdit.fileID == (try ContentHasher().hash(DataSource(big)).fileID))
            #expect(try await env.other.fileID(env.repo, path: "/big.bin") == bigEdit.fileID)
            // the update API in chunks (the path a server with the extension uses) also lands whole
            let big2 = pseudoRandom(130 << 20, seed: 22)
            let r = try await env.other.upload(env.repo, parentDir: "/", name: "big.bin", source: DataSource(big2),
                                               precondition: .expectFileID(bigEdit.fileID!))
            #expect(r.fileID == (try ContentHasher().hash(DataSource(big2)).fileID))
            #expect(try await env.other.fileID(env.repo, path: "/big.bin") == r.fileID)
        }
    }

    /// Finding 7, stock server: someone saves in the instant between our version check and our commit.
    /// Their version is put back beside ours, and the probe has learned the server is stock.
    @Test func f07_stockServerRaceKeepsTheirVersion() async throws {
        try await Self.withEngine("f07") { env in
            let e = env.engine
            // a small update first: the probe finds a stock server (scratch runs the stock fileserver)
            let small = try await e.create(in: env.lib, name: "s.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("s1".utf8)), mtime: nil)
            _ = try await e.modifyContents(small.id, baseContentVersion: small.contentVersion, stagedFile: try Self.stage(env, Data("s2".utf8)), mtime: nil)
            // the forked server refuses a stale update itself, so there is no window to race (that refusal is
            // covered by LostUpdateScratchTests and f07 with the extension)
            if await e.executor.precondition.known == true { return }
            #expect(await e.executor.precondition.known == false)

            let made = try await e.create(in: env.lib, name: "r.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("base".utf8)), mtime: nil)
            let other = env.other, repo = env.repo
            let theirs = Data("theirs, saved in the window".utf8)
            env.hooks.set(before: { r in
                if r.isBlockCommit, r.formText.contains("name=\"replace\"\r\n\r\n1") {
                    let cur = try await other.fileID(repo, path: "/r.txt")!
                    _ = try await other.upload(repo, parentDir: "/", name: "r.txt", source: DataSource(theirs), precondition: .expectFileID(cur))
                }
                return .pass
            })
            let mine = Data("mine".utf8)
            _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try Self.stage(env, mine), mtime: nil)
            env.hooks.clear()
            #expect(try await Self.content(env, "/r.txt") == mine)
            let names = try await env.other.listDirectory(env.repo, path: "/").map(\.name)
            let copy = try #require(names.first { $0.hasPrefix("r (") })
            #expect(try await Self.content(env, "/" + copy) == theirs)
            #expect(try await e.conflicts().contains { $0.copyPath == "/" + copy })
        }
    }

    /// Finding 7, server with the extension (answers emulated here: scratch runs the stock fileserver):
    /// the probe update is refused naming our base, the extension is recorded, and the real update goes
    /// out with the version check enforced by the server.
    @Test func f07_extensionIsDetectedByTheProbe() async throws {
        try await Self.withEngine("f07b") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "p.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("p1".utf8)), mtime: nil)
            let base = try #require(made.fileID)
            let probes = Mutex(0)
            env.hooks.set(before: { r in
                guard r.isUpdate, r.formText.contains("0000000000000000000000000000000000000001") else { return .pass }
                probes.withLock { $0 += 1 }
                return .answer(HTTPResponse(status: 409, headers: ["X-Seafile-Current-File-Id": base.hex],
                                            body: Data("file changed on the server; current_file_id=\(base.hex)".utf8)))
            })
            let edited = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try Self.stage(env, Data("p2".utf8)), mtime: nil)
            env.hooks.clear()
            #expect(probes.withLock { $0 } == 1)
            #expect(await e.executor.precondition.known == true)
            #expect(try await Self.content(env, "/p.txt") == Data("p2".utf8))
            #expect(edited.fileID == (try ContentHasher().hash(DataSource(Data("p2".utf8))).fileID))
        }
    }

    /// Finding 8: moving /A/notes.txt to /B/todo.txt while /B/notes.txt exists never touches /B/notes.txt.
    /// Finding 15: a move interrupted between its steps is finished by recovery.
    @Test func f08_moveWithRenameNeverRenamesSomeoneElsesFile() async throws {
        try await Self.withEngine("f08") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "A", isDirectory: true, stagedFile: nil, mtime: nil)
            let b = try await e.create(in: env.lib, name: "B", isDirectory: true, stagedFile: nil, mtime: nil)
            let mine = try await e.create(in: a.id, name: "notes.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("mine".utf8)), mtime: nil)
            _ = try await Self.put(env, "/B", "notes.txt", Data("someone else's".utf8))
            _ = try await e.sync(env.repo)
            let moved = try await e.move(mine.id, toParent: b.id, newName: "todo.txt")
            #expect(moved.path == "/B/todo.txt")
            #expect(try await Self.content(env, "/B/todo.txt") == Data("mine".utf8))
            #expect(try await Self.content(env, "/B/notes.txt") == Data("someone else's".utf8))
            #expect(try await env.other.dirent(env.repo, path: "/A/notes.txt") == nil)

            // interrupted after the first step (parked in the source folder): recovery finishes it
            let second = try await e.create(in: a.id, name: "plan.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("plan".utf8)), mtime: nil)
            var mv = JournalEntry(kind: .move, itemID: second.id, repo: env.repo, path: "/A/plan.txt", targetPath: "/B/later.txt", baseFileID: second.fileID)
            mv.state = .sent
            try await env.other.rename(env.repo, path: "/A/plan.txt", to: OperationExecutor.parkingName(mv), isDirectory: false)
            try await e.store.journalInsert(mv)
            await e.recoverJournal()
            #expect(try await e.store.journalEntry(mv.opID)?.state == .done)
            #expect(try await Self.content(env, "/B/later.txt") == Data("plan".utf8))
            #expect(await e.item(second.id)?.path == "/B/later.txt")
        }
    }

    /// Finding 10: a folder delete refuses when the server holds something below it the person never saw,
    /// and a non-recursive delete of a non-empty folder fails instead of trashing it.
    @Test func f10_folderDeleteChecksTheServerSubtree() async throws {
        try await Self.withEngine("f10") { env in
            let e = env.engine
            let f = try await e.create(in: env.lib, name: "Shared", isDirectory: true, stagedFile: nil, mtime: nil)
            _ = try await e.create(in: f.id, name: "seen.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("s".utf8)), mtime: nil)
            _ = try await Self.put(env, "/Shared", "unseen.txt", Data("added elsewhere".utf8)) // not synced yet
            #expect(try await e.delete(f.id, baseContentVersion: nil, recursive: true) == false)
            #expect(try await env.other.dirent(env.repo, path: "/Shared/unseen.txt") != nil)
            _ = try await e.sync(env.repo)
            await #expect(throws: ExecutorError.directoryNotEmpty) { _ = try await e.delete(f.id, baseContentVersion: nil, recursive: false) }
            #expect(try await env.other.dirent(env.repo, path: "/Shared") != nil)
            #expect(try await e.delete(f.id, baseContentVersion: nil, recursive: true)) // everything seen now
            #expect(try await env.other.dirent(env.repo, path: "/Shared") == nil)
            #expect(try await Self.open(env).isEmpty)
        }
    }

    /// Finding 11: creating over an existing name (mayAlreadyExist re-import, or not synced yet) never
    /// overwrites: same content is the existing item, different content is kept beside it.
    @Test func f11_createOverAnExistingNameNeverOverwrites() async throws {
        try await Self.withEngine("f11") { env in
            let e = env.engine
            _ = try await Self.put(env, "/", "same.txt", Data("same".utf8))
            _ = try await Self.put(env, "/", "differ.txt", Data("server".utf8))
            _ = try await e.sync(env.repo)
            let known = try #require(try await e.children(of: env.lib).first { $0.filename == "same.txt" })
            let same = try await e.create(in: env.lib, name: "same.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("same".utf8)), mtime: nil)
            #expect(same.id == known.id)
            let differ = try await e.create(in: env.lib, name: "differ.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("local".utf8)), mtime: nil)
            #expect(differ.filename != "differ.txt")
            #expect(try await Self.content(env, "/differ.txt") == Data("server".utf8))
            #expect(try await Self.content(env, "/" + differ.filename) == Data("local".utf8))
            #expect(try await env.other.listDirectory(env.repo, path: "/").count == 3)
        }
    }

    /// Finding 12: a file deleted on the server (with its folder) while edited here is put back with the
    /// edit; a library missing from one library list keeps its items.
    @Test func f12_serverDeleteWhileEditedKeepsTheEdit() async throws {
        try await Self.withEngine("f12") { env in
            let e = env.engine
            let d = try await e.create(in: env.lib, name: "Dir", isDirectory: true, stagedFile: nil, mtime: nil)
            let f = try await e.create(in: d.id, name: "f.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("1".utf8)), mtime: nil)
            try await env.other.delete(env.repo, path: "/Dir", isDirectory: true)
            let edited = try await e.modifyContents(f.id, baseContentVersion: f.contentVersion, stagedFile: try Self.stage(env, Data("edit".utf8)), mtime: nil)
            #expect(edited.id == f.id)
            #expect(try await Self.content(env, "/Dir/f.txt") == Data("edit".utf8))

            // the library list briefly leaves the library out
            let repo = env.repo
            let dropped = Mutex(false)
            env.hooks.set(after: { _, _ in })
            env.hooks.set(before: { r in
                guard r.method == "GET", r.url.path.hasSuffix("/api2/repos/"), !dropped.withLock({ $0 }) else { return .pass }
                dropped.withLock { $0 = true }
                return .answer(HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("[]".utf8)))
            })
            _ = try await e.refreshLibraries()
            env.hooks.clear()
            #expect(await e.item(f.id) != nil)
            #expect(await e.libraries[repo] != nil)
            _ = try await e.refreshLibraries()
            #expect(await e.item(f.id) != nil)
        }
    }

    /// Finding 14, the server behaviour that makes it matter: names written through the web API are
    /// stored NFC, but paths in requests are matched byte for byte (an NFD request for an NFC name is
    /// 404, so the reverse holds for NFD names the desktop sync client stores). Our lookups find the
    /// item either way and give back the server's own spelling. (Sending exact bytes: ReviewFixTests.)
    @Test func f14_serverMatchesPathBytes() async throws {
        try await Self.withEngine("f14") { env in
            try await env.other.makeDirectory(env.repo, path: "/D\u{e9}")
            await #expect(throws: SeafileError.notFound) { _ = try await env.other.listDirectory(env.repo, path: "/De\u{301}") }
            #expect(try await env.other.listDirectory(env.repo, path: "/D\u{e9}").isEmpty)
            let d = try #require(try await env.client.dirent(env.repo, path: "/De\u{301}"))
            #expect(d.name.unicodeScalars.elementsEqual("D\u{e9}".unicodeScalars))
        }
    }

    /// Finding 15: a modify interrupted after its keep-both copy landed is recognised by recovery.
    @Test func f15_modifyRecoveryFindsItsKeepBothCopy() async throws {
        try await Self.withEngine("f15") { env in
            let e = env.engine
            let f = try await e.create(in: env.lib, name: "k.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("k".utf8)), mtime: nil)
            try await Self.overwrite(env, "/k.txt", Data("theirs".utf8))
            let ours = Data("ours".utf8)
            _ = try await Self.put(env, "/", "k (Test Mac, landed).txt", ours) // the copy landed, the reply was lost
            var m = JournalEntry(kind: .modify, itemID: f.id, repo: env.repo, path: "/k.txt", baseFileID: f.fileID,
                                 stagedFile: try Self.stage(env, ours), expectedFileID: try ContentHasher().hash(DataSource(ours)).fileID)
            m.state = .sent
            try await e.store.journalInsert(m)
            await e.recoverJournal()
            #expect(try await e.store.journalEntry(m.opID)?.state == .conflict)
            #expect(try await env.other.listDirectory(env.repo, path: "/").count == 2) // no third copy
            #expect(await e.item(f.id)?.path == "/k (Test Mac, landed).txt")
        }
    }

    /// Finding 16: our own save seen by a sync before the write finishes is not "edited on both".
    @Test func f16_ownSaveSeenBySyncIsNotAConflict() async throws {
        try await Self.withEngine("f16") { env in
            let e = env.engine, repo = env.repo
            let f = try await e.create(in: env.lib, name: "o.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("1".utf8)), mtime: nil)
            env.hooks.set(after: { r, _ in if r.isUpload { _ = try await e.sync(repo) } })
            _ = try await e.modifyContents(f.id, baseContentVersion: f.contentVersion, stagedFile: try Self.stage(env, Data("2".utf8)), mtime: nil)
            env.hooks.clear()
            #expect(try await e.conflicts().isEmpty)
            #expect(await e.item(f.id)?.hasLocalChanges == false)
        }
    }

    /// Finding 47: failOnConflict is checked against the server, not just our map: an unsynced server
    /// change is reported, nothing is written, and the staged copy is not left behind (finding 49).
    @Test func f47_failOnConflictChecksTheServer() async throws {
        try await Self.withEngine("f47") { env in
            let e = env.engine
            let f = try await e.create(in: env.lib, name: "c.txt", isDirectory: false, stagedFile: try Self.stage(env, Data("1".utf8)), mtime: nil)
            try await Self.overwrite(env, "/c.txt", Data("server".utf8)) // not synced
            let staged = try Self.stage(env, Data("local".utf8))
            await #expect(throws: ExecutorError.serverVersionConflict) {
                _ = try await e.modifyContents(f.id, baseContentVersion: f.contentVersion, stagedFile: staged, mtime: nil, failOnConflict: true)
            }
            #expect(ProviderErrors.classify(ExecutorError.serverVersionConflict) == .serverVersionConflict)
            #expect(try await Self.content(env, "/c.txt") == Data("server".utf8))
            #expect(try await env.other.listDirectory(env.repo, path: "/").count == 1)
            #expect(!FileManager.default.fileExists(atPath: staged))
            #expect(try await Self.open(env).isEmpty)
        }
    }

    /// Finding 49: a create or modify that fails before the journal holds the staged copy removes it.
    @Test func f49_stagedCopyIsRemovedOnEarlyFailure() async throws {
        try await Self.withEngine("f49") { env in
            let e = env.engine
            let s1 = try Self.stage(env, Data("x".utf8))
            await #expect(throws: (any Error).self) {
                _ = try await e.create(in: ItemID(raw: "i:no-such-parent"), name: "x.txt", isDirectory: false, stagedFile: s1, mtime: nil)
            }
            #expect(!FileManager.default.fileExists(atPath: s1))
            let s2 = try Self.stage(env, Data("y".utf8))
            await #expect(throws: (any Error).self) {
                _ = try await e.modifyContents(ItemID(raw: "i:no-such-item"), baseContentVersion: nil, stagedFile: s2, mtime: nil)
            }
            #expect(!FileManager.default.fileExists(atPath: s2))
        }
    }
}
