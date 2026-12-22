import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Mac results on 37989e7 (findings 260-266).
@Suite struct Round2MacETests {
    /// Finding 261 (VERIFY 137): the Syncing line counted only the transfers running at that moment.
    @Test func f261_syncingLineCountsWhatWaits() {
        let s = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 30, activeTransfers: 1)
        #expect(s.line() == "Syncing 30 items")
        #expect(StatusSnapshot(accountID: "a", state: .syncing).line() == "Syncing")
        #expect(StatusSnapshot(accountID: "a", state: .error, message: "").line() == "Can't sync right now")
    }

    /// Finding 262 (VERIFY 135a): one file over quota gave 3 notifications, each with another item id (a
    /// create the system sends again is a new item each time). One per file and reason.
    @Test func f262_oneNotificationPerFile() {
        var p = NotificationPolicy()
        func snap(_ rows: [NeedsALookItem]) -> StatusSnapshot {
            StatusSnapshot(accountID: "a", state: .error, needsALook: rows)
        }
        func row(_ n: Int) -> NeedsALookItem {
            NeedsALookItem(id: "j\(n)", kind: .uploadFailed, library: "L", path: "/q.bin", itemID: "i:\(n)", detail: "quota", date: Date())
        }
        _ = p.update(accountID: "a", accountName: "A", snapshot: snap([]))
        var notices = 0
        for n in 1...3 { notices += p.update(accountID: "a", accountName: "A", snapshot: snap([row(n)])).filter { $0.kind == .uploadFailed }.count }
        #expect(notices == 1)
        let other = NeedsALookItem(id: "j9", kind: .uploadFailed, library: "L", path: "/r.bin", itemID: "i:9", detail: "quota", date: Date())
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap([other])).filter { $0.kind == .uploadFailed }.count == 1)
    }

    /// Finding 260 (VERIFY 165): rows of refused items deleted on the Mac stayed for good.
    @Test func f260_rowsOfRemovedItemsGo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dom-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Family/docs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Kept"), withIntermediateDirectories: true)
        func row(_ id: String, _ lib: String, _ path: String) -> NeedsALookItem {
            NeedsALookItem(id: id, kind: .refusedHere, library: lib, path: path, detail: "topLevel", date: Date())
        }
        let rows = [row("rgone", "", "/Loose"), row("rkept", "", "/Kept"), row("rlib", "Family", "/docs/\u{1F389} x"),
                    row("rnolib", "Gone Library", "/y"),
                    NeedsALookItem(id: "c1", kind: .keptBoth, library: "Family", path: "/z", date: Date())]
        let gone = RefusalSweep.gone(rows, root: root) { FileManager.default.fileExists(atPath: $0.path) }
        // gone at the top and in a library folder; kept while there; unknown when its folder can't be seen
        #expect(Set(gone) == ["rgone", "rlib"])
        #expect(RefusalSweep.url(rows[2], root: root).path == root.path + "/Family/docs/\u{1F389} x")
    }

    /// Finding 266 (VERIFY 166): after the server came back, recovery waited out the whole backed-off poll
    /// wait. Now the wait ends as soon as the server is known to answer (push connected, or another request
    /// answered), and the count of failed polls starts over.
    @Test func f266_backoffEndsWhenTheServerAnswers() async throws {
        final class Counting: HTTPTransport, @unchecked Sendable {
            let polls = Mutex(0)
            func send(_ r: HTTPRequest) async throws -> HTTPResponse {
                polls.withLock { $0 += 1 }
                throw SeafileError.transport("simulated: server down")
            }
        }
        let t = Counting()
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://a.example")!], transport: t), transport: t,
                              accountToken: "x", retry: fast)
        let w = ChangeWatcher(client: c, websockets: nil, pollInterval: .milliseconds(300))
        let lines = Mutex<[String]>([])
        await w.setPollLog { l in lines.withLock { $0.append(l) } }
        await w.setRepos([RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!])
        _ = await w.start()
        // four failures: the wait is now 16 intervals (4.8 s). 30 s: a loaded two-core CI runner missed 15 s
        // once (e98c7c1)
        #expect(await LifecycleFixTests.waitFor({ lines.withLock { $0.contains { $0.contains("(4 failed") } } }, within: .seconds(30)))
        let before = t.polls.withLock { $0 }
        await w.serverAnswered()
        let polled = await LifecycleFixTests.waitFor({ t.polls.withLock { $0 } > before }, within: .seconds(2))
        #expect(polled, "the backed-off wait was not ended: \(lines.withLock { $0 })")
        // the count started over: the next failure is the first again
        #expect(await LifecycleFixTests.waitFor({ lines.withLock { $0.last?.contains("(1 failed poll(s) in a row)") == true } }, within: .seconds(2)))
        await w.stop()
    }

    /// Finding 265 (VERIFY 165): a file's refused rename said "folder names".
    @Test func f265_theNounFollowsTheKind() {
        let file = NeedsALookItem(id: "r1", kind: .refusedHere, library: "L", path: "/\u{1F38A}.txt", detail: "fileNameRefused", date: Date())
        let folder = NeedsALookItem(id: "r2", kind: .refusedHere, library: "L", path: "/\u{1F389} f", detail: "nameRefused", date: Date())
        #expect(file.headline.contains("emoji in file names") && !file.headline.contains("folder"))
        #expect(folder.headline.contains("emoji in folder names"))
        #expect(SyncEngine.refusedMessage([file, folder]) == "Can't upload 2 items (the server doesn't accept a name)")
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Round2MacEScratchTests {
    typealias R = ReviewScratchTests

    /// Finding 263 (VERIFY 135b): with only a write failed for good (quota) and nothing else waiting, the
    /// extension wrote "Up to date" beside the row, which the app turned into "Can't reach the server".
    @Test func f263_failedForGoodSaysCantUpload() async throws {
        try await R.withEngine("f263") { env in
            let e = env.engine
            var j = JournalEntry(kind: .createFile, itemID: .mint(), repo: env.repo, path: "/q.bin")
            j.state = .failed; j.attempts = 1; j.failReason = .quota; j.lastError = "server(443)"
            try await e.store.journalInsert(j)
            let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
            #expect(s.state == .error && s.message == "Can't upload 1 item (your storage on the server is full)", "\(s.state) \(s.message ?? "-")")
            #expect(s.shown(serverUnreachable: true).line() == "Can't upload 1 item (your storage on the server is full)")
        }
    }

    /// Finding 261 (VERIFY 137): the menu said "Up to date" while 30 uploads ran. The status written
    /// while an upload's PUT is in flight says Syncing, with the count.
    @Test func f261_statusSaysSyncingDuringAnUpload() async throws {
        try await R.withEngine("f261") { env in
            let e = env.engine
            let snaps = Mutex<[StatusSnapshot]>([])
            env.hooks.set(before: { r in
                if r.isUpload {
                    let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
                    snaps.withLock { $0.append(s) }
                }
                return .pass
            })
            _ = try await e.create(in: env.lib, name: "u.bin", isDirectory: false, stagedFile: try R.stage(env, Data(count: 300_000)), mtime: nil)
            env.hooks.clear()
            let during = try #require(snaps.withLock { $0.first })
            #expect(during.state == .syncing && during.pendingUploads == 1, "\(during.state) \(during.pendingUploads)")
            #expect(during.shown(serverUnreachable: false, systemPending: 0).line(now: Date()).hasPrefix("Syncing"))
        }
    }

    /// Finding 264 (VERIFY 134): Mark as Resolved on an encrypted library's row is kept by the library's
    /// id, also when the row is not listed at the moment the command is applied (the library hidden, or
    /// the list not loaded yet); before, the command found no row and was dropped without a word.
    @Test func f264_encryptedMarkIsKeptWithoutTheRow() async throws {
        try await R.withEngine("f264") { env in
            let e = env.engine
            let vault = "99999999-8888-7777-6666-444444444444"
            Review2UXScratchTests.withEncrypted(env, id: vault)
            _ = try await e.refreshLibraries()
            env.hooks.clear()
            await e.setHiddenLibraries([RepoID(vault)!])
            _ = await e.apply([.dismiss(needsALookID: "enc\(vault)")])
            await e.setHiddenLibraries([])
            let rows = try await e.needsALook()
            #expect(rows.contains { $0.kind == .encryptedLibrary && $0.id == "enc\(vault)" } == false)
        }
    }
}
