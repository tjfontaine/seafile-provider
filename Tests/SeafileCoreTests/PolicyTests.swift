import Foundation
import Testing
import Synchronization
@testable import SeafileCore

@Suite struct PolicyTests {
    static func item(_ kind: ProviderItem.Kind, name: String = "x.jpg", readOnly: Bool = false, pinned: Bool = false, size: Int64 = 10,
                     path: String = "/Docs/x.jpg", isOwned: Bool = true) -> ProviderItem {
        ProviderItem(id: kind == .library ? .library(repo) : .mint(), parent: .root, filename: name, kind: kind, size: size,
                     mtime: Date(), contentVersion: Data(), metadataVersion: Data(), readOnly: readOnly, pinned: pinned,
                     hasLocalChanges: false, repo: repo, path: kind == .library ? "/" : path, fileID: nil, isOwned: isOwned)
    }

    @Test func errorClassification() {
        #expect(ProviderErrors.classify(SeafileError.unauthorized) == .notAuthenticated)
        #expect(ProviderErrors.classify(SeafileError.unreachable(["a"])) == .serverUnreachable)
        #expect(ProviderErrors.classify(SeafileError.server(status: 443, body: "")) == .insufficientQuota)
        #expect(ProviderErrors.classify(SeafileError.server(status: 503, body: "")) == .serverUnreachable)
        #expect(ProviderErrors.classify(SeafileError.conflict(serverFileID: nil)) == .versionMismatch)
        #expect(ProviderErrors.classify(EngineError.notAllowed("Photos is read-only")) == .readOnly)
        #expect(ProviderErrors.classify(EngineError.noSuchItem(.root)) == .noSuchItem)
        #expect(ProviderErrors.classify(URLError(.notConnectedToInternet)) == .serverUnreachable)
        #expect(ProviderErrors.isTransient(.serverUnreachable) && !ProviderErrors.isTransient(.notAuthenticated))
    }

    @Test func capabilitiesAndContentPolicy() {
        #expect(Self.item(.library).capabilities == [.read, .enumerate, .addSubItems, .rename, .trash, .delete, .evict])
        #expect(!Self.item(.library, isOwned: false).capabilities.contains(.rename))
        #expect(!Self.item(.library, isOwned: false).capabilities.contains(.trash))
        #expect(!Self.item(.library, isOwned: false).capabilities.contains(.delete))
        #expect(Self.item(.library, isOwned: false).capabilities == [.read, .enumerate, .addSubItems, .evict])
        #expect(!Self.item(.library, readOnly: true).capabilities.contains(.rename))
        #expect(!Self.item(.library, readOnly: true).capabilities.contains(.trash))
        #expect(!Self.item(.library, readOnly: true).capabilities.contains(.delete))
        #expect(Self.item(.library, readOnly: true).capabilities == [.read, .enumerate, .evict])
        #expect(Self.item(.folder, readOnly: true).capabilities == [.read, .enumerate, .evict])
        #expect(Self.item(.file).capabilities.isSuperset(of: [.read, .write, .rename, .reparent, .delete, .evict]))
        #expect(!Self.item(.file, pinned: true).capabilities.contains(.evict))
        // the incident on a trial Mac: Remove Download and evictItem need allowsEvicting, folders and
        // libraries included (evictItem is recursive); pinned ones and the trash keep their copies
        #expect(Self.item(.folder).capabilities.contains(.evict))
        #expect(Self.item(.file, readOnly: true).capabilities.contains(.evict))
        #expect(!Self.item(.folder, pinned: true).capabilities.contains(.evict))
        #expect(!Self.item(.library, pinned: true).capabilities.contains(.evict))
        #expect(Self.item(.file, pinned: true).contentPolicy == .downloadEagerlyAndKeepDownloaded)
        #expect(Self.item(.library).contentPolicy == .downloadLazily)
        #expect(Self.item(.file).contentPolicy == .inherited)
        #expect(Self.item(.library).namespacePolicy == .materializeLazily)
        #expect(Self.item(.folder, pinned: true).namespacePolicy == .materializeEagerly)
        #expect(Self.item(.folder).namespacePolicy == .inherited)
    }

    @Test func modifyPlans() {
        let f = Self.item(.file, name: "a.txt")
        let other = ItemID.mint()
        var p = ModifyPlan.make(current: f, changed: [.filename], newName: "b.txt", newParent: f.parent, hasContents: false)
        #expect(p.move?.name == "b.txt" && p.move?.parent == f.parent && !p.uploadContents && p.ignored.isEmpty)
        p = ModifyPlan.make(current: f, changed: [.parent], newName: "a.txt", newParent: other, hasContents: false)
        #expect(p.move?.parent == other)
        p = ModifyPlan.make(current: f, changed: [.contents, .contentModificationDate, .tagData, .lastUsedDate], newName: "a.txt",
                            newParent: f.parent, hasContents: true)
        #expect(p.move == nil && p.uploadContents && p.ignored == [.tagData, .lastUsedDate])
        p = ModifyPlan.make(current: f, changed: [.contentModificationDate], newName: "a.txt", newParent: f.parent, hasContents: false)
        #expect(!p.uploadContents && p.ignored == [.contentModificationDate])
        // same name in a different normalization is not a rename
        let cafe = Self.item(.file, name: "Caf\u{e9}.txt")
        #expect(ModifyPlan.make(current: cafe, changed: [.filename], newName: "Cafe\u{301}.txt", newParent: cafe.parent, hasContents: false).move == nil)
    }

    @Test func webLinks() {
        let s = URL(string: "https://seafile.example.org/")!
        #expect(WebLinks.url(server: s, item: Self.item(.library), libraryName: "My Library")?.absoluteString
                == "https://seafile.example.org/library/\(repo.value)/My%20Library/")
        #expect(WebLinks.url(server: s, item: Self.item(.file, path: "/Docs/a b#1.txt"), libraryName: "L")?.absoluteString
                == "https://seafile.example.org/lib/\(repo.value)/file/Docs/a%20b%231.txt")
        #expect(WebLinks.url(server: s, item: Self.item(.folder, path: "/Docs/Sub"), libraryName: "L")?.absoluteString
                == "https://seafile.example.org/library/\(repo.value)/L/Docs/Sub")
    }

    @Test func thumbnailsAndNames() {
        #expect(ThumbnailPolicy.worthAsking(Self.item(.file, name: "IMG_0001.HEIC")))
        #expect(!ThumbnailPolicy.worthAsking(Self.item(.file, name: "notes.txt")))
        #expect(!ThumbnailPolicy.worthAsking(Self.item(.file, name: "empty.png", size: 0)))
        #expect(ThumbnailPolicy.serverSize(for: 64) == 128)
        #expect(ThumbnailPolicy.serverSize(for: 2000) == 1024)
        #expect(NameRules.isJunk(".DS_Store") && NameRules.isJunk("._photo.jpg") && !NameRules.isJunk("photo.jpg"))
        #expect(NameRules.problem(String(repeating: "é", count: 200)) != nil)
        #expect(NameRules.problem("fine name.txt") == nil)
    }

    @Test func accountURLsAndStore() throws {
        #expect(try AccountConfig.normalize("seafile.example.org/") == URL(string: "https://seafile.example.org")!)
        #expect(throws: AccountConfig.Problem.self) { try AccountConfig.normalize("http://seafile.example.org") }
        #expect(try AccountConfig.normalize("http://seafile.example.org", allowInsecureHTTP: true).scheme == "http")
        #expect(try AccountConfig.normalize("http://127.0.0.1:8090").port == 8090)
        #expect(throws: AccountConfig.Problem.self) { try AccountConfig.normalize("ftp://x") }

        let a = AccountConfig(displayName: "Seafile", primaryURL: URL(string: "https://seafile.example.org")!,
                              alternateURL: URL(string: "https://seafile.vpn.example.org")!, username: "sam@example.org", deviceName: "Sam's Mac")
        #expect(a.endpoints.count == 2)
        try a.validate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acct-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir)
        #expect(try store.load().isEmpty)
        try store.upsert(a)
        var b = a; b.displayName = "Work"
        try store.upsert(b)
        #expect(try store.load() == [b])
        try store.remove(a.id)
        #expect(try store.load().isEmpty)
    }

    @Test func ssoFlowPollsUntilDone() async throws {
        let polls = Counter()
        let t = FakeTransport { r in
            if r.url.rawPath.hasSuffix("client-sso-link/") && r.method == "POST" {
                return HTTPResponse(status: 200, body: Data(#"{"link":"https://seafile.example.org/client-sso/abc123/"}"#.utf8))
            }
            if r.url.rawPath.hasSuffix("client-sso-link/abc123/") {
                return polls.next() < 2 ? HTTPResponse(status: 200, body: Data(#"{"status":"waiting"}"#.utf8))
                    : HTTPResponse(status: 200, body: Data(#"{"status":"success","apiToken":"tok","username":"sam@example.org"}"#.utf8))
            }
            return pong(r) ?? HTTPResponse(status: 404)
        }
        let creds = InMemoryCredentialStore()
        let flow = SignInFlow(transport: t, credentials: creds)
        let a = AccountConfig(displayName: "S", primaryURL: home, username: "sam@example.org", deviceName: "Mac")
        let opened = Counter()
        _ = try await flow.signInWithSSO(a, pollEvery: .milliseconds(5)) { url in
            #expect(url.lastPathComponent == "abc123"); _ = opened.next()
        }
        #expect(try creds.read(a.credentialKey) == "tok")
        #expect(opened.value == 1)
        #expect(try flow.restore(a) != nil)
        // the fake server has no logout-device: signed out here, and told so (review finding 23)
        await #expect(throws: SignInFlow.SignOutIncomplete.self) { try await flow.signOut(a) }
        #expect(try flow.restore(a) == nil)
    }

    @Test func statusLines() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var s = StatusSnapshot(accountID: "a", state: .upToDate)
        #expect(s.line(now: now) == "Up to date")
        s.path = PathReport(endpoint: "h", route: .primaryViaVPN, resolvedAddress: nil, interface: "utun3", probeMillis: [:], checked: now)
        // plain words: the route stays in Diagnostics, only the other address is named (finding 106)
        #expect(s.line(now: now) == "Up to date")
        s.path = PathReport(endpoint: "h", route: .alternate, resolvedAddress: nil, interface: "en0", probeMillis: [:], checked: now)
        #expect(s.line(now: now) == "Up to date · Using your other address")
        s.state = .offline; s.lastSync = now.addingTimeInterval(-7200); s.pendingUploads = 3
        #expect(s.line(now: now) == "Can't reach the server, 3 items waiting to upload. Last synced 2 hours ago.")
        s.state = .syncing; s.activeTransfers = 1
        // what waits counts, not only what transfers this moment (261)
        #expect(s.line(now: now) == "Syncing 3 items · Using your other address")
        s.pendingUploads = 0
        #expect(s.line(now: now) == "Syncing 1 item · Using your other address")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("st-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = StatusFile(directory: dir, accountID: "a")
        #expect(f.read() == nil)
        s.needsALook = [NeedsALookItem(id: "c1", kind: .keptBoth, library: "L", path: "/a.txt", copyPath: "/a (Mac, 1 Jan 1.00 am).txt",
                                       itemID: nil, detail: nil, date: Date(timeIntervalSince1970: 999_000))]
        s.updated = Date(timeIntervalSince1970: 1_000_000)
        try? f.write(s)
        #expect(f.read() == s)
        #expect(s.needsALook[0].actions.contains(.revealInFinder))
        #expect(s.needsALook[0].headline == "“a.txt” was changed on this Mac and on the server, so both versions were kept.") // finding 122
    }

    @Test func importPlanSkipsJunkAndOrdersFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("B/inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("A"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("A/one.txt"))
        try Data("22".utf8).write(to: root.appendingPathComponent("B/inner/two.txt"))
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        try Data().write(to: root.appendingPathComponent("B/._two.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        let plan = try ImportPlan.scan(root)
        #expect(plan.folders == ["A", "B", "B/inner"])
        #expect(plan.files.map(\.relativePath) == ["A/one.txt", "B/inner/two.txt"])
        #expect(plan.totalBytes == 3)
        #expect(plan.skipped.map(\.path) == ["link"])
    }
}

/// A thread-safe counter for fakes.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; let v = n; n += 1; return v }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

@Suite struct BridgeTests {
    @Test func inboxRoundTripsAndDrainsOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = CommandInbox(directory: dir, accountID: "a")
        #expect(inbox.drain().isEmpty)
        try inbox.post(.syncNow)
        try inbox.post(.setPinned(itemID: "i:x", pinned: true))
        try inbox.post(.setHiddenLibraries(["r1"]))
        #expect(inbox.drain() == [.syncNow, .setPinned(itemID: "i:x", pinned: true), .setHiddenLibraries(["r1"])])
        #expect(inbox.drain().isEmpty)
    }

    @Test func routingSendsBigThingsToBulk() async throws {
        let small = FakeTransport { _ in HTTPResponse(status: 200, body: Data("p".utf8)) }
        let big = FakeTransport { _ in HTTPResponse(status: 200, body: Data("b".utf8)) }
        let r = RoutingTransport(primary: small, bulk: big, bulkBodyBytes: 10)
        _ = try await r.send(HTTPRequest(url: URL(string: "https://s.example.org/api2/repos/")!))
        _ = try await r.send(HTTPRequest(method: "POST", url: URL(string: "https://s.example.org/upload")!, body: Data(count: 11)))
        _ = try await r.send(HTTPRequest(url: URL(string: "https://s.example.org/seafhttp/repo/\(repo.value)/block/\(String(repeating: "a", count: 40))")!))
        #expect(small.requests.count == 2 && big.requests.count == 1) // block reads stay in the foreground (finding 9)
    }

    /// Finding 9: while the server can't be reached, large bodies fail fast in the foreground instead of
    /// queueing in the background session for hours; once it answers again they go back to bulk.
    @Test func f09_routingFailsFastWhileOffline() async throws {
        let up = Mutex(false)
        let small = FakeTransport { _ in if up.withLock({ $0 }) { return HTTPResponse(status: 200) }; throw SeafileError.transport("offline") }
        let big = FakeTransport { _ in HTTPResponse(status: 200) }
        let r = RoutingTransport(primary: small, bulk: big, bulkBodyBytes: 10)
        let upload = HTTPRequest(method: "POST", url: URL(string: "https://s.example.org/upload")!, body: Data(count: 11))
        await #expect(throws: SeafileError.self) { _ = try await r.send(HTTPRequest(url: URL(string: "https://s.example.org/api2/ping/")!)) }
        await #expect(throws: SeafileError.self) { _ = try await r.send(upload) }
        #expect(big.requests.isEmpty)
        up.withLock { $0 = true }
        _ = try await r.send(HTTPRequest(url: URL(string: "https://s.example.org/api2/ping/")!))
        _ = try await r.send(upload)
        #expect(big.requests.count == 1)
    }

    @Test func stagingCopiesAndCleansOrphans() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: src)
        let s = StagingArea(directory: dir.appendingPathComponent("staging"))
        let a = try s.stage(src), b = try s.stage(src)
        try Data("changed".utf8).write(to: src)
        #expect(try Data(contentsOf: URL(fileURLWithPath: a)) == Data("x".utf8))
        // the sweep at the next launch (a new process): what the journal keeps stays (files this process
        // still holds are never orphans, finding 81: MacRetestTests)
        try await StagingArea(directory: s.directory).removeOrphans { [a] }
        #expect(FileManager.default.fileExists(atPath: a) && !FileManager.default.fileExists(atPath: b))
    }
}

@Suite struct ConflictResponseTests {
    static let hex = String(repeating: "ab", count: 20)
    @Test func readsHeaderThenMessageThenNothing() {
        let id = ObjectID(Self.hex)
        #expect(SeafileClient.conflictFileID(HTTPResponse(status: 409, headers: ["x-seafile-current-file-id": Self.hex])) == id)
        let body = Data(#"{"error": "file changed on the server; current_file_id=\#(Self.hex)"}"#.utf8)
        #expect(SeafileClient.conflictFileID(HTTPResponse(status: 409, body: body)) == id)
        #expect(SeafileClient.conflictFileID(HTTPResponse(status: 409, body: Data("conflict".utf8))) == nil)
        #expect(SeafileClient.conflictFileID(HTTPResponse(status: 409, headers: ["X-Seafile-Current-File-Id": "zz"])) == nil)
    }
}
