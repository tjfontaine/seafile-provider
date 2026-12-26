import Foundation
import Synchronization
import Testing
@testable import SeafileCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Regression tests for the Mac bring-up findings of 2026-12-18 (72-78). Each failed on the tree before
/// its fix (see the review document's dispositions); the scratch ones are in MacBringUpScratchTests.
@Suite(.timeLimit(.minutes(1))) struct MacBringUpTests {
    typealias L = LifecycleFixTests
    typealias S = SecurityFixTests

    static func layout(_ sizes: [Int64]) throws -> FileLayout {
        let ids = sizes.indices.map { ObjectID(String(repeating: String("0123456789abcdef".randomElement()!), count: 39) + String($0 % 10))! }
        return try FileLayout(file: FileObject(size: sizes.reduce(0, +), blockIDs: ids), blockSizes: sizes)
    }

    // MARK: 78

    /// Finding 78: a one-block file is written whole, so the answer is the whole file (it claimed only
    /// the aligned request, while the temp file held every byte).
    @Test func f78_oneBlockFileIsServedWhole() throws {
        let l = try Self.layout([414_707])
        let p = l.partialPlan(requested: 0..<65_536, alignment: 4096)
        #expect(p.blocks == 0..<1)
        #expect(p.served == 0..<414_707)
    }

    /// Finding 78: with several blocks the answer is the written span trimmed to the alignment, and it
    /// still covers the aligned request.
    @Test func f78_servedRangeIsTheWrittenSpanAligned() throws {
        let l = try Self.layout([1000, 1500, 2000, 700])
        let p = l.partialPlan(requested: 1200..<1300, alignment: 512)
        #expect(p.blocks == 1..<2)
        #expect(p.served == 1024..<2048) // written 1000..<2500
        #expect(p.served.lowerBound % 512 == 0 && p.served.upperBound % 512 == 0)
        #expect(p.served.contains(1200) && p.served.contains(1299))
        let tail = l.partialPlan(requested: 4000..<4100, alignment: 512)
        #expect(tail.served.upperBound == l.size) // ends at end of file
        let all = l.partialPlan(requested: 0..<l.size, alignment: 512)
        #expect(all.served == 0..<l.size)
    }

    /// Finding 78: a zero-length or out-of-range request on a non-empty file is never answered with an
    /// empty range.
    @Test func f78_neverAnEmptyRangeForANonEmptyFile() throws {
        let l = try Self.layout([1000, 1500, 2000])
        for r: Range<Int64> in [0..<0, 10..<10, 4500..<4500, 9000..<9100, 2500..<2500] {
            let p = l.partialPlan(requested: r, alignment: 512)
            #expect(!p.served.isEmpty, "\(r)")
            #expect(!p.blocks.isEmpty, "\(r)")
        }
        #expect(try Self.layout([]).partialPlan(requested: 0..<10, alignment: 512).served.isEmpty) // empty file
    }

    /// Finding 78: the web listing (first look at a folder) and the fs objects (full sync) spell folder
    /// modes differently; the second look must not report the item again (a new version on a partly
    /// downloaded file made the system re-apply it, which failed with cannotMaterialize).
    @Test func f78_sameItemSeenTwiceIsNotReportedAgain() throws {
        var map = IdentityMap()
        let id = ObjectID(String(repeating: "f", count: 40))!
        let file = Dirent(id: id, mode: Dirent.fileMode, mtime: 7, name: "photo.png", size: 414_707)
        let web = Dirent(id: ObjectID(String(repeating: "d", count: 40))!, mode: Dirent.directoryMode, mtime: 5, name: "Docs")
        _ = map.apply([.added(path: "/Docs", entry: web), .added(path: "/Docs/photo.png", entry: file)], repo: repo)
        _ = map.drainChanges()
        let before = map.allRecords.sorted { $0.path < $1.path }
        // the full sync: the same folder with the fs object's mode, the same file again
        let fs = Dirent(id: web.id, mode: 0o40000, mtime: 5, name: "Docs")
        let u = map.apply([.added(path: "/Docs", entry: fs), .added(path: "/Docs/photo.png", entry: file)], repo: repo)
        #expect(u.updated.isEmpty)
        #expect(map.drainChanges().upserts.isEmpty)
        let after = map.allRecords.sorted { $0.path < $1.path }
        #expect(zip(before, after).allSatisfy { $0.contentVersion == $1.contentVersion && $0.metadataVersion == $1.metadataVersion })
        // a real change is still reported
        let edited = Dirent(id: ObjectID(String(repeating: "e", count: 40))!, mode: Dirent.fileMode, mtime: 8, name: "photo.png", size: 5)
        #expect(map.apply([.modified(path: "/Docs/photo.png", old: file, new: edited)], repo: repo).updated.count == 1)
    }

    // MARK: 79, 80

    static func item(_ kind: ProviderItem.Kind, readOnly: Bool = false, mtime: Date = Date(timeIntervalSince1970: 1_797_548_640)) -> ProviderItem {
        ProviderItem(id: ItemID(raw: "i-photo"), parent: .library(repo), filename: "x.command", kind: kind, size: 1, mtime: mtime,
                     contentVersion: Data("v".utf8), metadataVersion: Data("m".utf8), readOnly: readOnly, pinned: false,
                     hasLocalChanges: false, repo: repo, path: "/x.command", fileID: nil)
    }

    /// Finding 79: every file carries a well-formed quarantine attribute, the same in every enumeration.
    @Test func f79_filesCarryTheQuarantine() throws {
        let f = Self.item(.file)
        let v = try #require(f.extendedAttributes[QuarantineAttribute.name]).map { Character(UnicodeScalar($0)) }
        let value = String(v)
        #expect(QuarantineAttribute.isWellFormed(value), "\(value)")
        #expect(value.hasPrefix("0081;") && value.contains(";Seafile;"))
        #expect(value.split(separator: ";")[1] == String(1_797_548_640, radix: 16))
        #expect(Self.item(.file).extendedAttributes == f.extendedAttributes) // stable: no itemChangedRemotely (78)
        #expect(Self.item(.folder).extendedAttributes.isEmpty)
        #expect(!QuarantineAttribute.isWellFormed("0081;zz;Seafile;"))
    }

    /// Finding 80: files are owner read-write (read-only libraries read only), folders also traversable.
    @Test func f80_fileSystemFlags() {
        #expect(Self.item(.file).fileSystemFlags == [.userReadable, .userWritable])
        #expect(Self.item(.file, readOnly: true).fileSystemFlags == [.userReadable])
        #expect(Self.item(.folder).fileSystemFlags == [.userReadable, .userWritable, .userExecutable])
        #expect(Self.item(.library, readOnly: true).fileSystemFlags == [.userReadable, .userExecutable])
    }

    // MARK: 77

    /// Finding 77: a library's time comes from the list (api2 seconds or v2.1 ISO 8601), not the epoch.
    @Test func f77_libraryTimesDecode() {
        #expect(Library.decodeMtime(["mtime": NSNumber(value: 1_797_548_640)]) == 1_797_548_640)
        #expect(Library.decodeMtime(["last_modified": "2026-12-17T23:04:00+00:00"]) == 1_797_548_640)
        #expect(Library.decodeMtime(["modified": "2026-12-17T23:04:00.250Z"]) == 1_797_548_640)
        #expect(Library.decodeMtime(["mtime": NSNumber(value: 0)]) == nil)
        #expect(Library.decodeMtime([:]) == nil)
    }

    /// Finding 77: the library item carries the server's time; without one, the first-seen time, which
    /// stays put across refreshes and launches (never 1970).
    @Test func f77_libraryItemHasTheServersTime() async throws {
        let t = ProviderFixTests.Logging()
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: #""version":1"#, with: #""version":1,"mtime":1797548640"#) }
        let store = try StateStore(path: nil)
        let e = try await L.engine(t, store: store)
        _ = try await e.refreshLibraries()
        #expect(await e.item(.library(repo))?.mtime == Date(timeIntervalSince1970: 1_797_548_640))
        #expect(try await store.libraries().first?.mtime == 1_797_548_640)

        let t2 = ProviderFixTests.Logging() // no mtime in the list
        let s2 = try StateStore(path: nil)
        let e2 = try await L.engine(t2, store: s2)
        _ = try await e2.refreshLibraries()
        let first = try #require(await e2.item(.library(repo))?.mtime)
        #expect(first.timeIntervalSince1970 > 1_700_000_000)
        try await Task.sleep(for: .milliseconds(1100))
        _ = try await e2.refreshLibraries()
        let e3 = try await SyncEngine(client: await e2.client, store: s2, deviceName: "Test Mac")
        #expect(await e2.item(.library(repo))?.mtime == first)
        #expect(await e3.item(.library(repo))?.mtime == first)
    }

    /// Finding 77: a new time re-reports the library item only, once; the same list again writes nothing.
    @Test func f77_newTimeReportsOnlyTheLibrary() async throws {
        let t = ProviderFixTests.Logging()
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: #""version":1"#, with: #""version":1,"mtime":100"#) }
        let store = try StateStore(path: nil)
        let e = try await L.engine(t, records: [L.record("/a.txt"), L.record("/b.txt")], store: store)
        _ = try await e.refreshLibraries()
        let a0 = try await e.currentAnchor()
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: #""mtime":100"#, with: #""mtime":200"#) }
        #expect(try await e.refreshLibraries())
        guard case .changes(let up, _, let a1, _) = try await e.changes(after: a0) else { Issue.record("expired"); return }
        #expect(up.map(\.id) == [.library(repo)])
        #expect(try await e.refreshLibraries() == false)
        guard case .changes(let up2, _, _, _) = try await e.changes(after: a1) else { Issue.record("expired"); return }
        #expect(up2.isEmpty)
    }

    // MARK: 75, 74

    /// Findings 75, 74 and 151: the trash is answered with its items (never noSuchItem, -1005), the domain
    /// syncs the trash, and writable folders and files offer Move to Trash; a trashed item offers Put Back
    /// and delete. Libraries and read-only items don't offer it.
    @Test func f151_trashIsSyncedNotAnError() {
        #expect(ProviderContainers.answer(for: .trash) == .items(.trash))
        #expect(ProviderContainers.answer(for: .root) == .items(.root))
        #expect(ProviderContainers.syncsTrash == true)
        func item(_ kind: ProviderItem.Kind, parent: ItemID = .root, readOnly: Bool = false, isOwned: Bool = true) -> ProviderItem {
            ProviderItem(id: .mint(), parent: parent, filename: "x", kind: kind, size: 0, mtime: Date(), contentVersion: Data(),
                         metadataVersion: Data(), readOnly: readOnly, pinned: false, hasLocalChanges: false, repo: repo, path: "/x", fileID: nil, isOwned: isOwned)
        }
        #expect(item(.library).capabilities.contains(.trash))
        #expect(!item(.library, isOwned: false).capabilities.contains(.trash))
        #expect(!item(.library, readOnly: true).capabilities.contains(.trash))
        #expect(item(.folder).capabilities.contains(.trash) && item(.file).capabilities.contains(.trash))
        #expect(!item(.file, readOnly: true).capabilities.contains(.trash))
        let inTrash = item(.file, parent: .trash).capabilities
        // trashing a trashed item is allowed since 176 (it changes nothing), as Nextcloud's are
        #expect(inTrash.contains(.reparent) && inTrash.contains(.delete) && inTrash.contains(.trash) && !inTrash.contains(.write))
    }

    /// Finding 74: error logs name the domain, code and our case, never the payload.
    @Test func f74_errorNamesArePublicSafe() {
        #expect(Redact.code(SeafileError.transport("GET https://h.example/seafhttp/repo/x?token=SECRET")) == "SeafileError.transport")
        #expect(Redact.code(SeafileError.server(status: 503, body: "/Private/path")) == "SeafileError.server(503)")
        #expect(Redact.code(SeafileError.unauthorized) == "SeafileError.unauthorized")
        #expect(Redact.code(EngineError.noSuchItem(.mint())) == "EngineError.noSuchItem")
        let inner = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://h.example/secret")!])
        let fp = NSError(domain: "NSFileProviderErrorDomain", code: -1005, userInfo: [NSUnderlyingErrorKey: inner])
        #expect(Redact.code(fp) == "NSFileProviderErrorDomain -1005 < NSURLErrorDomain -1009")
        #expect(ProviderErrorKind.notAllowed("/a/private/name").name == "notAllowed")
        #expect(ProviderErrorKind.serverUnreachable.name == "serverUnreachable")
    }

    // MARK: 73, 76

    /// Finding 73: a domain that is not turned on is said so, with the button to System Settings.
    @Test func f73_disabledDomainIsShown() {
        let off = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: false, extensionReported: false, enabledFor: nil)
        let n = Setup.notices(off, startAtLogin: true, loginItem: .enabled)
        #expect(n.first?.step == .enableInSettings)
        #expect(n.first?.action == .openFileProviderSettings)
        #expect(n.first?.message.contains("Turn on Seafile in System Settings") == true)
        #expect(Setup.fileProviderSettingsURL.contains("extensionPointIdentifier=com.apple.fileprovider-nonui"))
        let on = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: true, extensionReported: true, enabledFor: 5)
        #expect(Setup.notices(on, startAtLogin: true, loginItem: .enabled).isEmpty)
    }

    /// Finding 76: each step of setting up has its own message, and the steps after sign-in do not say
    /// "sign-in failed" (before, every failure did).
    @Test func f76_eachStepSaysWhatFailed() {
        let msgs = OnboardingStep.allCases.map { Setup.message($0, detail: "x") }
        #expect(Set(msgs).count == msgs.count)
        for s in OnboardingStep.allCases where s != .signIn { #expect(!Setup.message(s, detail: "x").contains("Sign-in failed"), "\(s)") }
        #expect(OnboardingFailure(.addDomain, detail: "d").description.contains("could not be added to Finder"))
        let late = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: true, extensionReported: false, enabledFor: 90)
        #expect(Setup.notices(late, startAtLogin: true, loginItem: .enabled).map(\.step) == [.firstListing])
        let missing = Setup.Facts(signedIn: true, domainRegistered: false, userEnabled: nil, extensionReported: false, enabledFor: nil)
        #expect(Setup.notices(missing, startAtLogin: true, loginItem: .requiresApproval).map(\.step) == [.addDomain, .loginItem])
        #expect(Setup.notices(missing, startAtLogin: false, loginItem: .requiresApproval).map(\.step) == [.addDomain])
    }

    // MARK: 72

    final class Lists: @unchecked Sendable {
        let body = Mutex("[]")
        let fail = Mutex(false)
        let gets = Mutex(0)
        func set(_ libs: [(RepoID, String)]) {
            body.withLock { $0 = "[" + libs.map { #"{"id":"\#($0.0.value)","name":"L","type":"repo","permission":"rw","encrypted":false,"version":1,"head_commit_id":"\#($0.1)"}"# }.joined(separator: ",") + "]" }
        }
    }

    static func watchClient(_ lists: Lists) -> SeafileClient {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/api2/repos/") {
                lists.gets.withLock { $0 += 1 }
                if lists.fail.withLock({ $0 }) { throw Down() }
                return HTTPResponse(status: 200, body: Data(lists.body.withLock { $0 }.utf8))
            }
            return HTTPResponse(status: 404)
        }
        return SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x",
                             retry: RetryPolicy(maxAttempts: 1, baseDelay: .milliseconds(1), maxDelay: .milliseconds(1)))
    }

    static let other = RepoID("11111111-2222-4333-8444-555555555555")!
    static let h1 = String(repeating: "a", count: 40), h2 = String(repeating: "b", count: 40)

    /// Finding 72: the app's watcher signals on its first look, on a new library, a removed one and a
    /// moved head, and not when nothing changed; it keeps only its own heads file.
    @Test func f72_appWatcherSignalsServerChanges() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let lists = Lists()
        lists.set([(repo, Self.h1)])
        let got = Mutex<[ServerWatch.Reason]>([])
        let w = ServerWatch(client: Self.watchClient(lists), file: HeadsFile(url: dir.appendingPathComponent("heads.json")), websockets: nil) { r in
            got.withLock { $0.append(r) }
        }
        #expect(await w.pollOnce())
        #expect(got.withLock { $0 } == [.firstLook])
        #expect(await w.pollOnce() == false)
        lists.set([(repo, Self.h1), (Self.other, Self.h1)])
        #expect(await w.pollOnce())
        lists.set([(repo, Self.h2), (Self.other, Self.h1)])
        #expect(await w.pollOnce())
        lists.set([(repo, Self.h2)])
        #expect(await w.pollOnce())
        #expect(Array(got.withLock { $0 }.dropFirst()) == [.libraries(HeadsChange(added: [Self.other])), .libraries(HeadsChange(moved: [repo])),
                                                           .libraries(HeadsChange(removed: [Self.other]))])
        // a restarted app compares with what it saw last, not with nothing
        let again = ServerWatch(client: Self.watchClient(lists), file: HeadsFile(url: dir.appendingPathComponent("heads.json")), websockets: nil) { r in
            got.withLock { $0.append(r) }
        }
        #expect(await again.pollOnce() == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["heads.json"])
    }

    /// Finding 72: offline, the wait doubles up to the cap; waking polls at once at the normal interval.
    @Test func f72_backoffWhileOfflineAndPollOnWake() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let lists = Lists()
        lists.fail.withLock { $0 = true }
        let w = ServerWatch(client: Self.watchClient(lists), file: HeadsFile(url: dir.appendingPathComponent("h.json")), websockets: nil,
                            pollInterval: .seconds(30), maxBackoff: .seconds(300)) { _ in }
        var waits: [Duration] = []
        for _ in 0..<6 { _ = await w.pollOnce(); waits.append(await w.delay) }
        // finding 137: one quick second look after the first failure, then the doubling
        #expect(waits == [.seconds(15), .seconds(60), .seconds(120), .seconds(240), .seconds(300), .seconds(300)])
        lists.fail.withLock { $0 = false }
        _ = await w.pollOnce()
        #expect(await w.delay == .seconds(30))

        // the loop: paused (asleep) means no polls; resume polls at once although the interval is long
        let slow = ServerWatch(client: Self.watchClient(lists), file: HeadsFile(url: dir.appendingPathComponent("s.json")), websockets: nil,
                               pollInterval: .seconds(3600)) { _ in }
        await slow.start()
        #expect(await L.waitFor { await slow.polls == 1 })
        await slow.pause()
        await slow.resume()
        #expect(await L.waitFor { await slow.polls == 2 })
        await slow.pause()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await slow.polls == 2)
        await slow.stop()
    }

    /// Finding 72: the push-only watcher the app uses never polls heads itself (the app's list poll does).
    @Test func f72_pushOnlyWatcherDoesNotPoll() async throws {
        let heads = WatcherTests.Heads()
        let t = WatcherTests.transport(heads: heads)
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        let w = ChangeWatcher(client: c, websockets: nil, pollInterval: .milliseconds(10), polls: false)
        await w.setRepos([repo])
        _ = await w.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(t.requests.filter { $0.url.rawPath.hasSuffix("head-commits-multi/") }.isEmpty)
        await w.stop()
    }
}

/// The Mac bring-up findings on the scratch server.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct MacBringUpScratchTests {
    static var url: URL { URL(string: Scratch.env["SEAFILE_TEST_URL"]!)! }

    /// An engine on a fresh store that has not listed anything yet (as on a new Mac).
    static func freshEngine(_ c: SeafileClient, _ dir: URL) async throws -> SyncEngine {
        try await SyncEngine(client: c, store: try StateStore(path: dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
    }

    static func newClient() async throws -> SeafileClient {
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: URLSessionTransport(), probeTimeout: 2), transport: URLSessionTransport())
        try await Scratch.signIn(c)
        return c
    }

    /// Finding 78: a file first listed by the web listing, then partly fetched, keeps the versions the
    /// system enumerated: the fetch returns the same item, the full sync reports nothing for it, and the
    /// one-block file is served whole.
    @Test func f78_partialFetchMatchesEnumeration() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f78-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await c.makeDirectory(repo, path: "/Docs")
            let data = pseudoRandom(414_707, seed: 78)
            _ = try await c.upload(repo, parentDir: "/Docs", name: "photo.png", source: DataSource(data), precondition: .mustNotExist)
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            let anchor = try await e.currentAnchor()
            let docs = try #require(try await e.children(of: .library(repo)).first { $0.filename == "Docs" })
            let photo = try #require(try await e.children(of: docs.id).first { $0.filename == "photo.png" }) // the web listing
            // let the full sync behind the listing finish
            #expect(await LifecycleFixTests.waitFor { (try? await e.store.anchor(repo)) != nil })
            try await Task.sleep(for: .milliseconds(300))
            let after = try #require(await e.item(photo.id))
            #expect(after.contentVersion == photo.contentVersion && after.metadataVersion == photo.metadataVersion && after.size == photo.size)
            #expect(after.mtime == photo.mtime)
            // nothing about the photo or its folder is reported again by the change enumeration
            guard case .changes(let up, _, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            let again = up.filter { $0.id == photo.id || $0.id == docs.id }
            #expect(again.count <= 2) // the first report (added by the listing)
            let anchor2 = try await e.currentAnchor()
            _ = try await e.sync(repo)
            guard case .changes(let up2, _, _, _) = try await e.changes(after: anchor2) else { Issue.record("expired"); return }
            #expect(!up2.contains { $0.id == photo.id || $0.id == docs.id })

            let out = dir.appendingPathComponent("partial")
            let (item, served) = try await e.fetchPartial(photo.id, range: 0..<65_536, alignment: 4096, version: photo.contentVersion, to: out)
            #expect(served == 0..<414_707)
            #expect(try Data(contentsOf: out) == data)
            #expect(item.contentVersion == photo.contentVersion && item.metadataVersion == photo.metadataVersion && item.size == photo.size)
            let (_, empty) = try await e.fetchPartial(photo.id, range: 0..<0, alignment: 4096, to: dir.appendingPathComponent("p2"))
            #expect(!empty.isEmpty)
        } catch { try? await c.deleteLibrary(repo); throw error }
        try await c.deleteLibrary(repo)
    }

    /// Finding 77: the library item's time is the server's.
    @Test func f77_libraryTimeIsTheServers() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f77-\(UInt32.random(in: 0...UInt32.max))")
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let resp = try await c.send("api2/repos/")
            let raw = try JSONSerialization.jsonObject(with: resp.body) as! [[String: Any]]
            let server = try #require(raw.first { $0["id"] as? String == repo.value }.flatMap { ($0["mtime"] as? NSNumber)?.int64Value })
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            #expect(await e.item(.library(repo))?.mtime == Date(timeIntervalSince1970: TimeInterval(server)))
            #expect(server > 1_700_000_000)
        } catch { try? await c.deleteLibrary(repo); throw error }
        try await c.deleteLibrary(repo)
    }

    /// Finding 72: an engine that was not running when the server changed catches up when the system asks
    /// for changes (the app's signal): a new library and a new file in an opened one.
    @Test func f72_catchUpAfterBeingAway() async throws {
        let c = try await Self.newClient()
        let repo = try await c.createLibrary(name: "bringup-f72-\(UInt32.random(in: 0...UInt32.max))")
        var second: RepoID?
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let e = try await Self.freshEngine(c, dir)
            _ = try await e.refreshLibraries()
            _ = try await e.children(of: .library(repo))
            #expect(await LifecycleFixTests.waitFor { (try? await e.store.anchor(repo)) != nil })
            let anchor = try await e.currentAnchor()
            // the extension is gone; meanwhile, on the web:
            let other = try await Self.newClient()
            _ = try await other.upload(repo, parentDir: "/", name: "while-away.txt", source: DataSource(Data("x".utf8)), precondition: .mustNotExist)
            second = try await other.createLibrary(name: "bringup-f72b-\(UInt32.random(in: 0...UInt32.max))")
            // the system asks for working-set changes
            _ = try await e.catchUp(minInterval: .zero)
            guard case .changes(let up, _, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(up.contains { $0.filename == "while-away.txt" })
            #expect(up.contains { $0.id == .library(second!) })
        } catch {
            try? await c.deleteLibrary(repo); if let second { try? await c.deleteLibrary(second) }
            throw error
        }
        try await c.deleteLibrary(repo)
        if let second { try await c.deleteLibrary(second) }
    }

    /// Finding 72 on the scratch server: the app's watcher sees a library created on the web in one poll.
    @Test func f72_appWatcherSeesANewLibrary() async throws {
        let c = try await Self.newClient()
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let got = Mutex<[ServerWatch.Reason]>([])
        let w = ServerWatch(client: c, file: HeadsFile(url: dir.appendingPathComponent("heads.json")), websockets: nil) { r in got.withLock { $0.append(r) } }
        _ = await w.pollOnce()
        let repo = try await c.createLibrary(name: "bringup-f72w-\(UInt32.random(in: 0...UInt32.max))")
        let signalled = await w.pollOnce()
        try await c.deleteLibrary(repo)
        #expect(signalled)
        // other suites make and remove libraries on the same server meanwhile: ours is among the added
        guard case .libraries(let change)? = got.withLock({ $0 }).last else { Issue.record("no library change"); return }
        #expect(change.added.contains(repo))
    }

    /// Finding 74: a fresh account with no libraries enumerates cleanly (root, working set, changes,
    /// catch-up, the app's watcher): the -1005 errors were noSuchItem from the trash (75), not this.
    @Test func f74_emptyAccountEnumeratesCleanly() async throws {
        let admin = try await Self.newClient()
        let email = "bringup-\(UInt32.random(in: 0...UInt32.max))@example.invalid"
        let password = "pw-\(UUID().uuidString)"
        let made = try await admin.send("api/v2.1/admin/users/", method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"],
                                        body: Data("email=\(email.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)&password=\(password)".utf8), idempotent: false)
        // Seafile 13 keeps users under a generated id ("…@auth.local"); the address given is the contact email
        let userID = try #require((try JSONSerialization.jsonObject(with: made.body) as? [String: Any])?["email"] as? String)
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [Self.url], transport: URLSessionTransport(), probeTimeout: 2), transport: URLSessionTransport())
            for attempt in 1... {
                do { _ = try await c.signIn(username: email, password: password); break }
                catch SeafileError.server(let s, _) where s == 429 && attempt < 20 { try await Task.sleep(for: .seconds(3)) }
            }
            #expect(try await c.libraries().isEmpty)
            let e = try await Self.freshEngine(c, dir)
            #expect(try await e.children(of: .root).isEmpty)
            let page = try await e.workingSetPage(after: "")
            #expect(page.items.isEmpty && page.next == nil)
            let a = try await e.currentAnchor()
            #expect(try await e.changes(after: a) == .changes(updated: [], deleted: [], anchor: a, more: false))
            _ = try await e.catchUp(minInterval: .zero)
            let w = ServerWatch(client: c, file: HeadsFile(url: dir.appendingPathComponent("h.json")), websockets: nil) { _ in }
            #expect(await w.pollOnce()) // first look
            #expect(await w.pollOnce() == false)
        } catch {
            _ = try? await admin.send("api/v2.1/admin/users/\(userID)/", method: "DELETE")
            throw error
        }
        _ = try await admin.send("api/v2.1/admin/users/\(userID)/", method: "DELETE")
    }
}
