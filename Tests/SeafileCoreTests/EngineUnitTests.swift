import Foundation
import Synchronization
import Testing
@testable import SeafileCore

@Suite struct StoreTests {
    let repo = RepoID("6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c")!

    @Test func identityPersistsAndChangeLogPages() async throws {
        let store = try StateStore(path: nil)
        let s = MemoryStore()
        var map = IdentityMap()
        _ = map.apply(try await TreeDiff(source: s).diff(old: nil, new: s.build(["a/b.txt": "b", "c.txt": "c"])), repo: repo)
        let (ups, dels) = map.drainChanges()
        let g1 = try await store.save(upserts: ups, deletes: dels)
        #expect(g1 == 3)
        let back = try await store.loadIdentity()
        #expect(back.count == 3)
        #expect(back.id(repo: repo, path: "/a/b.txt") == map.id(repo: repo, path: "/a/b.txt"))
        #expect(back.children(of: map.id(repo: repo, path: "/a")!).map(\.name) == ["b.txt"])

        guard case .changes(let up, let del, let upTo, let more) = try await store.changes(after: 0, limit: 2) else { Issue.record("expired"); return }
        #expect(up.count == 2 && del.isEmpty && upTo == 2 && more)
        let cid = map.id(repo: repo, path: "/c.txt")!
        map.removeLocal(cid)
        let (u2, d2) = map.drainChanges()
        try await store.save(upserts: u2, deletes: d2)
        guard case .changes(_, let del2, _, _) = try await store.changes(after: g1) else { Issue.record("expired"); return }
        #expect(del2 == [cid])
        try await store.pruneChangeLog(keep: 1)
        #expect(try await store.changes(after: 1) == .expired)
    }

    @Test func journalConflictsPinsAnchorsRoundTrip() async throws {
        let store = try StateStore(path: nil)
        var e = JournalEntry(kind: .modify, itemID: .mint(), repo: repo, path: "/Cafe\u{301}.txt", baseFileID: .empty, stagedFile: "/tmp/x")
        try await store.journalInsert(e)
        e.state = .sent; e.attempts = 1
        try await store.journalUpdate(e)
        let open = try await store.journal(states: [.sent])
        #expect(open == [e])
        #expect(open[0].path == "/Caf\u{e9}.txt")
        try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: repo, path: "/a", copyPath: "/a copy", reason: .editedOnBoth))
        let c = try await store.openConflicts()
        #expect(c.count == 1 && c[0].reason == .editedOnBoth)
        try await store.resolveConflict(rowID: c[0].rowID!)
        #expect(try await store.openConflicts().isEmpty)
        try await store.setPinned(e.itemID, true)
        #expect(try await store.pinned() == [e.itemID])
        try await store.setAnchor(repo, .empty)
        #expect(try await store.anchor(repo) == .empty)
        try await store.setMeta("k", "v")
        #expect(try await store.meta("k") == "v")
    }

    @Test func onDiskDatabaseSurvivesReopen() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sc-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        do { let s = try StateStore(path: path); try await s.setMeta("x", "1") }
        #expect(try await StateStore(path: path).meta("x") == "1")
    }
}

@Suite struct NamingHashingDiagnosticsTests {
    @Test func conflictNamesArePlain() {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let n = ConflictNamer(deviceName: "Sam's MacBook", timeZone: la, locale: Locale(identifier: "en_GB"))
        let d = Date(timeIntervalSince1970: 1_797_548_640) // 2026-12-17 15:04 PT
        let now = d.addingTimeInterval(3600)
        #expect(n.copyName(for: "Budget.numbers", at: d, now: now) == "Budget (Sam's MacBook, 17 Dec 15.04).numbers")
        #expect(n.copyName(for: "Notes", at: d, now: now) == "Notes (Sam's MacBook, 17 Dec 15.04)")
        #expect(n.copyName(for: ".profile", at: d, now: now) == ".profile (Sam's MacBook, 17 Dec 15.04)")
        #expect(n.copyName(for: "a.tar.gz", at: d, now: now) == "a.tar (Sam's MacBook, 17 Dec 15.04).gz")
        let taken: Set<String> = ["Budget (Sam's MacBook, 17 Dec 15.04).numbers"]
        #expect(n.copyName(for: "Budget.numbers", at: d, now: now, taken: taken.contains) == "Budget (Sam's MacBook, 17 Dec 15.04 2).numbers")
        #expect(n.copyName(for: String(repeating: "x", count: 300) + ".mov", at: d).utf8.count <= 255)
        #expect(n.copyName(for: String(repeating: "x", count: 300) + ".mov", at: d).hasSuffix(".mov"))
        // finding 135: the person's region and clock, and the year when it isn't this one; never ":" or "/"
        let us = ConflictNamer(deviceName: "Mac", timeZone: la, locale: Locale(identifier: "en_US"))
        let usName = us.copyName(for: "Budget.numbers", at: d, now: now)
        #expect(usName.hasPrefix("Budget (Mac, Dec 17 3.04") && usName.hasSuffix("PM).numbers"))
        let later = d.addingTimeInterval(400 * 86400)
        #expect(n.copyName(for: "Budget.numbers", at: d, now: later) == "Budget (Sam's MacBook, 17 Dec 2026 15.04).numbers")
        #expect(!usName.contains(":") && !usName.contains("/") && !usName.contains("\u{202F}"))
    }

    @Test func hasherPredictsServerIDs() throws {
        // hello.txt from the captured fixture: "hello, seafile\n" -> file object 9b9306c7...
        let r = try ContentHasher().hash(DataSource(Data("hello, seafile\n".utf8)))
        #expect(r.fileID.hex == "9b9306c7599f80e1143162eb1f2818444e2e5317")
        #expect(try ContentHasher().hash(DataSource(Data())).fileID == .empty)
        let r3 = try ContentHasher(blockSize: 4).hash(DataSource(Data("0123456789".utf8)))
        #expect(r3.blockSizes == [4, 4, 2])
    }

    @Test func redactionAndRoutes() async {
        #expect(Diagnostics.redact("Authorization: Token abc123 ok") == "Authorization: Token <redacted> ok")
        #expect(Diagnostics.redact("a token=xyz&b token=q") == "a token=<redacted>&b token=<redacted>")
        let d = Diagnostics(capacity: 3)
        for i in 0..<5 { await d.log(.info, "t", "m\(i)") }
        #expect(await d.recent().map(\.message) == ["m2", "m3", "m4"])
        #expect(PathReport.classify(endpointHost: "h", primaryHost: "h", alternateHost: "t", address: "192.0.2.5", interface: "en0") == .primaryDirect)
        #expect(PathReport.classify(endpointHost: "h", primaryHost: "h", alternateHost: "t", address: "192.0.2.5", interface: "utun4") == .primaryViaVPN)
        #expect(PathReport.classify(endpointHost: "t", primaryHost: "h", alternateHost: "t", address: "100.101.1.2", interface: nil) == .alternate)
        #expect(PathReport.isOverlayVPNAddress("100.64.0.1") && !PathReport.isOverlayVPNAddress("100.128.0.1"))
    }
}

/// A scripted websocket for the watcher tests.
final class FakeWS: WebSocketConnection, WebSocketFactory {
    let inbox = Mutex<[String]>([])
    let sent = Mutex<[String]>([])
    let failConnect: Bool
    init(messages: [String], failConnect: Bool = false) { inbox.withLock { $0 = messages }; self.failConnect = failConnect }
    func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        if failConnect { throw Down() }
        return self
    }
    func send(_ text: String) async throws { sent.withLock { $0.append(text) } }
    func receive() async throws -> String {
        while true {
            if let m = inbox.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return m }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func close() {}
}

@Suite(.timeLimit(.minutes(1))) struct WatcherTests {
    final class Heads: Sendable { let m = Mutex(String(repeating: "a", count: 40)) }
    static func transport(heads: Heads) -> FakeTransport {
        FakeTransport { r in
            if let p = pong(r) ?? ClientBehaviourTests.syncToken(r) { return p }
            if r.url.rawPath.hasSuffix("head-commits-multi/") {
                return HTTPResponse(status: 200, body: Data(#"{"\#(repo.value)":"\#(heads.m.withLock { $0 })"}"#.utf8))
            }
            if r.url.rawPath.hasSuffix("jwt-token") { return HTTPResponse(status: 200, body: Data(#"{"jwt_token":"j"}"#.utf8)) }
            return HTTPResponse(status: 404)
        }
    }

    @Test func messagesParse() {
        #expect(NotificationMessage.parse(#"{"type":"repo-update","content":{"repo_id":"\#(repo.value)","commit_id":"\#(String(repeating: "a", count: 40))"}}"#)
                == .repoUpdate(repo, ObjectID(String(repeating: "a", count: 40))))
        #expect(NotificationMessage.parse(#"{"type":"jwt-expired","content":{"repo_id":"\#(repo.value)"}}"#) == .jwtExpired(repo))
        #expect(NotificationMessage.parse("nonsense") == nil)
        #expect(NotificationMessage.subscribe([(repo, "j")]).contains(#""type":"subscribe""#))
    }

    @Test func pollingSeesChanges() async throws {
        let heads = Heads()
        let t = Self.transport(heads: heads)
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        let w = ChangeWatcher(client: c, websockets: nil, pollInterval: .milliseconds(20))
        await w.setRepos([repo])
        let stream = await w.start()
        // Change the head only once the watcher has its baseline: a second poll starts only after the
        // first one has been fully processed.
        let polls = { t.requests.filter { $0.url.rawPath.hasSuffix("head-commits-multi/") }.count }
        while polls() < 2 { try await Task.sleep(for: .milliseconds(5)) }
        heads.m.withLock { $0 = String(repeating: "b", count: 40) }
        var it = stream.makeAsyncIterator()
        #expect(await it.next() == .changed(repo))
        await w.stop()
    }

    @Test func pushDeliversAndFallsBack() async throws {
        let heads = Heads()
        let t = Self.transport(heads: heads)
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        let ws = FakeWS(messages: [#"{"type":"repo-update","content":{"repo_id":"\#(repo.value)","commit_id":"\#(String(repeating: "c", count: 40))"}}"#])
        let w = ChangeWatcher(client: c, websockets: ws, pollInterval: .seconds(60))
        await w.setRepos([repo])
        var it = await w.start().makeAsyncIterator()
        var got: [ChangeWatcher.Event] = []
        while got.count < 2, let e = await it.next() { got.append(e) }
        #expect(got.contains(.modeChanged(.push)) && got.contains(.changed(repo)))
        #expect(ws.sent.withLock { $0 }.first?.contains("jwt_token") == true)
        await w.stop()

        let failing = ChangeWatcher(client: c, websockets: FakeWS(messages: [], failConnect: true), pollInterval: .seconds(60))
        await failing.setRepos([repo])
        _ = await failing.start()
        for _ in 0..<200 where await failing.mode != .polling { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await failing.mode == .polling)
        await failing.stop()
    }
}
