import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Regression tests for the File Provider behaviour and performance findings of the 2026-12-18 review
/// (38-46, 57-59), finding numbers in the names. Each failed on the tree before its fix (see the review
/// document's dispositions).
@Suite(.timeLimit(.minutes(2))) struct ProviderFixTests {
    typealias L = LifecycleFixTests

    /// Logs every request but pings; answers the library list with `libraries` and fails the rest.
    final class Logging: HTTPTransport, @unchecked Sendable {
        let log = Mutex<[String]>([])
        let libraries = Mutex(#"[{"id":"\#(repo.value)","name":"Lib","type":"repo","permission":"rw","encrypted":false,"version":1}]"#)
        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            if let p = pong(r) { return p }
            if r.method == "GET", r.url.rawPath.hasSuffix("/api2/repos/") { return HTTPResponse(status: 200, body: Data(libraries.withLock { $0 }.utf8)) }
            log.withLock { $0.append(r.url.rawPath) }
            throw Down()
        }
    }

    // MARK: 38

    /// Finding 38: the working set pages by id, so items added and removed between pages neither repeat
    /// nor go missing (offset paging over a dictionary did both).
    @Test func f38_workingSetPagesAreStableWhileItemsChange() async throws {
        let recs = (0..<1_500).map { L.record("/f\($0)") }
        let e = try await L.engine(Logging(), records: recs)
        var seen: [ItemID: Int] = [:]
        var cursor = ""
        var page = 0
        var removed = Set<ItemID>()
        while true {
            let (items, next) = try await e.workingSetPage(after: cursor, limit: 500)
            for i in items { seen[i.id, default: 0] += 1 }
            page += 1
            if page == 1 {
                // between pages: some items go, new ones come
                let gone = recs.filter { !seen.keys.contains($0.id) }.prefix(200).map(\.id)
                removed = Set(gone)
                await e.mutateMap { m in
                    for id in gone { m.removeLocal(id) }
                    for n in 0..<300 { let r = L.record("/new\(n)"); m.adopt(r.id, repo: repo, path: r.path, entry: Dirent(id: ObjectID(String(repeating: "f", count: 40))!, mode: Dirent.fileMode, mtime: 1, name: "new\(n)", size: 5)) }
                }
                try await e.persist()
            }
            guard let next else { break }
            cursor = next
        }
        #expect(seen.values.allSatisfy { $0 == 1 }, "an item was delivered twice")
        let kept = recs.map(\.id).filter { !removed.contains($0) }
        #expect(kept.allSatisfy { seen[$0] == 1 }, "an item that stayed was skipped")
    }

    /// Finding 38: syncing everything (Sync Now, the working set) touches only libraries the system has
    /// opened; one nobody opened costs no requests.
    @Test func f38_syncAllSkipsLibrariesNeverOpened() async throws {
        let t = Logging()
        let e = try await L.engine(t)
        await e.syncAll()
        #expect(t.log.withLock { $0 }.isEmpty, "\(t.log.withLock { $0 })")
    }

    // MARK: 42

    /// Finding 42: .DS_Store, AppleDouble and lock files stay on this Mac: excluded from sync (no error
    /// badge), and nothing is sent.
    @Test func f42_junkIsExcludedFromSync() async throws {
        let t = Logging()
        let e = try await L.engine(t)
        for name in [".DS_Store", "._photo.jpg"] {
            do {
                _ = try await e.create(in: .library(repo), name: name, isDirectory: false, stagedFile: nil, mtime: nil)
                Issue.record("\(name) was created")
            } catch {
                #expect("\(ProviderErrors.classify(error))" == "excludedFromSync", "\(name): \(error)")
            }
        }
        #expect(t.log.withLock { $0 }.isEmpty)
    }

    // MARK: 43

    /// Finding 43: a 500 from one request is that request's failure, not an outage: only 502-504 (and
    /// transport errors) make the whole domain back off.
    @Test func f43_serverErrorsAreNotOutages() {
        if case .cannotSynchronize = ProviderErrors.classify(SeafileError.server(status: 500, body: "boom")) {} else {
            Issue.record("500 -> \(ProviderErrors.classify(SeafileError.server(status: 500, body: "boom")))")
        }
        for s in [502, 503, 504] { #expect(ProviderErrors.classify(SeafileError.server(status: s, body: "")) == .serverUnreachable) }
    }

    /// Finding 43: when a library's permission changes, every item in it is reported changed (their
    /// capabilities changed), not only the library.
    @Test func f43_permissionChangeUpdatesItems() async throws {
        let recs = (0..<5).map { L.record("/f\($0)") }
        let t = Logging()
        let e = try await L.engine(t, records: recs)
        _ = try await e.refreshLibraries()
        let anchor = try await e.currentAnchor()
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: #""permission":"rw""#, with: #""permission":"r""#) }
        _ = try await e.refreshLibraries()
        guard case .changes(let updated, _, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
        let ids = Set(updated.map(\.id))
        #expect(recs.allSatisfy { ids.contains($0.id) })
        #expect(updated.filter { $0.kind == .file }.allSatisfy { $0.readOnly })
    }

    // MARK: 44

    /// Finding 44: videos get server thumbnails too (any size: the server reads only the start), and the
    /// size asked for covers a Retina display.
    @Test func f44_videosAndRetinaThumbnails() {
        let mov = ProviderItem(id: .mint(), parent: .library(repo), filename: "clip.MOV", kind: .file, size: 4 << 30, mtime: Date(),
                               contentVersion: Data(), metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false,
                               repo: repo, path: "/clip.MOV", fileID: nil)
        #expect(ThumbnailPolicy.worthAsking(mov))
        #expect(ThumbnailPolicy.serverSize(for: 64) >= 128)
    }

    /// Finding 44: a file the server cannot make a thumbnail for is not asked about again.
    @Test func f44_failedThumbnailIsNotAskedAgain() async throws {
        let asked = Mutex(0)
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/thumbnail/") { asked.withLock { $0 += 1 }; return HTTPResponse(status: 404) }
            throw Down()
        }
        let rec = L.record("/clip.mp4")
        let e = try await L.engine(t, records: [rec])
        for _ in 0..<3 { _ = try? await e.thumbnail(rec.id, size: 256) }
        #expect(asked.withLock { $0 } == 1)
    }

    // MARK: 45

    /// Finding 45: a burst of change signals (a 10,000-file import) reaches the system as one signal.
    @Test func f45_signalsAreCoalesced() async throws {
        let fired = Mutex(0)
        let d = SignalDebouncer(delay: .milliseconds(100)) { fired.withLock { $0 += 1 } }
        for _ in 0..<1_000 { await d.signal() }
        #expect(await L.waitFor({ fired.withLock { $0 } >= 1 }, within: .seconds(5)))
        try await Task.sleep(for: .milliseconds(300))
        #expect(fired.withLock { $0 } == 1)
        await d.signal()
        #expect(await L.waitFor({ fired.withLock { $0 } >= 2 }, within: .seconds(5))) // a later burst signals again
        #expect(fired.withLock { $0 } == 2)
    }

    /// Finding 45: push subscribes to many libraries without a round trip per library first (JWTs are
    /// fetched at once).
    @Test func f45_pushJWTsAreFetchedInParallel() async throws {
        let repos = (0..<16).map { RepoID(String(format: "0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f%04x", $0))! }
        final class SlowJWT: HTTPTransport, @unchecked Sendable {
            /// JWT requests in flight now, and the most at once (counted, not timed)
            let inFlight = Mutex((now: 0, most: 0))
            func send(_ r: HTTPRequest) async throws -> HTTPResponse {
                if let p = pong(r) ?? ClientBehaviourTests.syncToken(r) { return p }
                if r.url.rawPath.hasSuffix("jwt-token") {
                    inFlight.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                    defer { inFlight.withLock { $0.now -= 1 } }
                    try await Task.sleep(for: .milliseconds(400))
                    return HTTPResponse(status: 200, body: Data(#"{"jwt_token":"j"}"#.utf8))
                }
                return HTTPResponse(status: 404)
            }
        }
        let t = SlowJWT()
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        let ws = L.SilentWS(pings: true)
        let w = ChangeWatcher(client: c, websockets: ws, pollInterval: .seconds(60), pushRetry: .seconds(60))
        await w.setRepos(repos)
        _ = await w.start()
        #expect(await L.waitFor({ await w.mode == ChangeWatcher.Mode.push }, within: .seconds(15)))
        await w.stop()
        // one after another would be 1 at a time; the cap is 8 (each JWT takes 400 ms, so they overlap)
        let most = t.inFlight.withLock { $0.most }
        #expect(most > 1 && most <= ChangeWatcher.jwtInFlight, "\(most) at once")
    }

    /// Finding 45: a change pushed for a hidden library, or one the system never opened, syncs nothing.
    @Test func f45_hiddenOrUnopenedLibrariesAreNotSynced() async throws {
        let t = Logging()
        let e = try await L.engine(t)
        try await e.syncIfOpened(repo) // never opened
        try await e.store.setAnchor(repo, ObjectID(String(repeating: "a", count: 40)))
        await e.setHiddenLibraries([repo])
        try await e.syncIfOpened(repo) // opened, but hidden
        #expect(t.log.withLock { $0 }.isEmpty, "\(t.log.withLock { $0 })")
    }

    // MARK: 46

    /// Finding 46: tags, last-used date and favourite rank set by the system read back (also after a
    /// relaunch); before, they were reported as handled and returned nil.
    @Test func f46_localMetadataReadsBack() async throws {
        let rec = L.record("/a.txt")
        let store = try StateStore(path: nil)
        let e = try await L.engine(Logging(), records: [rec], store: store)
        let m = StateStore.LocalMetadata(tagData: Data([1, 2, 3]), lastUsedDate: Date(timeIntervalSinceReferenceDate: 1_000), favoriteRank: 7)
        try await e.setLocalMetadata(rec.id, m)
        #expect(await e.item(rec.id)?.localMetadata == m)
        let e2 = try await L.engine(Logging(), store: store)
        let back = await e2.item(rec.id)
        #expect(back?.tagData == Data([1, 2, 3]))
        #expect(back?.favoriteRank == 7)
    }

    /// Finding 46: the extension's Info.plist names the document group it shares with the app.
    @Test func f46_infoPlistNamesTheDocumentGroup() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apple/Extension/Info.plist")
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        let ext = try #require(plist["NSExtension"] as? [String: Any])
        #expect(ext["NSExtensionFileProviderDocumentGroup"] as? String == "$(APP_GROUP_ID)")
    }

    // MARK: 41

    /// Finding 41 (with 9): block reads go through the foreground session, never the background one.
    @Test func f41_blockReadsAreNotBulk() {
        let get = HTTPRequest(url: URL(string: "https://s.example.org/seafhttp/repo/\(repo.value)/block/\(String(repeating: "a", count: 40))")!)
        #expect(!RoutingTransport.isBulk(get, bulkBodyBytes: 4 << 20))
    }

    // MARK: 57, 58

    /// Finding 57: keeping a folder of 500 items downloaded is one transaction, not one per item.
    @Test func f57_pinningIsOneTransaction() async throws {
        let dir = L.record("/d", dir: true)
        let kids = (0..<500).map { L.record("/d/f\($0)", parent: dir.id) }
        let store = try StateStore(path: nil)
        let e = try await L.engine(Logging(), records: [dir] + kids, store: store)
        await store.countCommits()
        let before = await store.commitCount()
        try await e.setPinned(dir.id, true)
        #expect(await store.commitCount() - before <= 2)
    }

    /// Finding 58: refreshing an unchanged library list writes nothing.
    @Test func f58_unchangedLibraryListIsNotRewritten() async throws {
        let store = try StateStore(path: nil)
        let e = try await L.engine(Logging(), store: store)
        _ = try await e.refreshLibraries()
        await store.countCommits()
        let before = await store.commitCount()
        _ = try await e.refreshLibraries()
        #expect(await store.commitCount() == before)
    }

    // MARK: 59

    /// Finding 59: name search over what we know is linear in the number of items.
    @Test func f59_searchIsLinear() async throws {
        func time(_ n: Int) async throws -> Duration {
            let e = try await L.engine(Logging(), records: (0..<n).map { L.record("/match\($0)") })
            let start = ContinuousClock.now
            let hits = try await e.search("match", limit: 1_000_000)
            #expect(hits.count == n)
            return ContinuousClock.now - start
        }
        // best of 3 for each size: other tests run in parallel, so one run's wall clock is noise
        let small = try await bestOf(3) { try await time(2_000) }, large = try await bestOf(3) { try await time(8_000) }
        // 4x the items: linear is ~4x, quadratic ~16x
        #expect(large < small * 9, "2k: \(small), 8k: \(large)")
    }
}

/// The File Provider findings that need the server's real listing, sync and write paths (scratch server).
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct ProviderScratchTests {
    typealias R = ReviewScratchTests

    /// Finding 39: opening a library not synced yet lists that folder at once (the full tree comes in
    /// behind it), keeps the ids it gave, and drops what the full tree no longer has.
    @Test func f39_firstListingDoesNotWaitForTheTree() async throws {
        let other = try await Scratch.client()
        let hooks = HookTransport()
        let url = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: hooks, probeTimeout: 2), transport: hooks)
        try await Scratch.signIn(c)
        let repo = try await other.createLibrary(name: "review-f39-\(UInt32.random(in: 0...UInt32.max))")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f39-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir); hooks.clear() }
        do {
            for n in ["a.txt", "b.txt", "gone.txt"] {
                _ = try await other.upload(repo, parentDir: "/", name: n, source: DataSource(Data(n.utf8)), precondition: .mustNotExist)
            }
            try await other.makeDirectory(repo, path: "/sub")
            let e = try await SyncEngine(client: c, store: try StateStore(path: dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
            _ = try await e.refreshLibraries()
            // the tree is slow to come (a big library), and gone.txt is deleted while it comes
            let slowed = Mutex(false)
            hooks.set(before: { r in
                if r.url.path.contains("/pack-fs") || r.url.path.contains("/fs-id-list") || r.url.path.contains("/commit/") {
                    if !slowed.withLock({ let was = $0; $0 = true; return was }) {
                        try await other.delete(repo, path: "/gone.txt", isDirectory: false)
                        try await Task.sleep(for: .seconds(8))
                    }
                }
                return .pass
            })
            let start = ContinuousClock.now
            let first = try await e.children(of: .library(repo))
            #expect(ContinuousClock.now - start < .seconds(5), "first listing took \(ContinuousClock.now - start)")
            #expect(Set(first.map(\.filename)).isSuperset(of: ["a.txt", "b.txt", "sub"]))
            let aID = try #require(first.first { $0.filename == "a.txt" }).id
            // the full sync arrives
            #expect(await LifecycleFixTests.waitFor({ (try? await e.store.anchor(repo)) != nil }, within: .seconds(30)))
            let after = try await e.children(of: .library(repo))
            #expect(after.first { $0.filename == "a.txt" }?.id == aID, "the id given by the first listing changed")
            #expect(!after.contains { $0.filename == "gone.txt" })
            #expect(await R.idsAtPaths(.init(client: c, other: other, hooks: hooks, engine: e, repo: repo, lib: .library(repo), dir: dir))
                        .values.allSatisfy { $0 == 1 })
        } catch {
            hooks.clear(); try? await other.deleteLibrary(repo); throw error
        }
        hooks.clear()
        try await other.deleteLibrary(repo)
    }

    /// Finding 40: Finder sees upload progress: the bytes reported add up to the file, for the upload
    /// API (small files) and the block path (large ones).
    @Test func f40_uploadsReportProgress() async throws {
        try await R.withEngine("f40") { env in
            for (name, size) in [("small.bin", 300 << 10), ("large.bin", 12 << 20)] {
                let sent = Mutex<Int64>(0)
                let data = pseudoRandom(size, seed: UInt64(size))
                _ = try await env.engine.create(in: env.lib, name: name, isDirectory: false, stagedFile: try R.stage(env, data), mtime: nil,
                                                progress: { n in sent.withLock { $0 += n } })
                #expect(sent.withLock { $0 } == Int64(size), "\(name): \(sent.withLock { $0 }) of \(size)")
            }
        }
    }

    /// Finding 42: a folder moved into another library arrives there with the same ids (itself and its
    /// contents), and is gone from the first.
    @Test func f42_crossLibraryMoveKeepsIDs() async throws {
        try await R.withEngine("f42") { env in
            let second = try await env.other.createLibrary(name: "review-f42b-\(UInt32.random(in: 0...UInt32.max))")
            do {
                try await env.other.makeDirectory(env.repo, path: "/Folder")
                _ = try await R.put(env, "/Folder", "in.txt", Data("in".utf8))
                _ = try await env.engine.refreshLibraries()
                _ = try await env.engine.sync(env.repo)
                _ = try await env.engine.sync(second)
                let folder = try #require(try await env.engine.children(of: env.lib).first { $0.filename == "Folder" })
                let inner = try #require(try await env.engine.children(of: folder.id).first { $0.filename == "in.txt" })
                let moved = try await env.engine.move(folder.id, toParent: .library(second), newName: "Moved")
                #expect(moved.id == folder.id && moved.repo == second && moved.path == "/Moved")
                #expect(await env.engine.item(inner.id)?.path == "/Moved/in.txt")
                #expect(await env.engine.item(inner.id)?.repo == second)
                #expect(try await env.other.dirent(second, path: "/Moved/in.txt") != nil)
                #expect(try await env.other.dirent(env.repo, path: "/Folder") == nil)
                // a later sync of both libraries keeps those ids
                _ = try await env.engine.sync(env.repo); _ = try await env.engine.sync(second)
                #expect(await env.engine.item(inner.id)?.path == "/Moved/in.txt")
            } catch {
                try? await env.other.deleteLibrary(second); throw error
            }
            try await env.other.deleteLibrary(second)
        }
    }

    /// Finding 43: renaming onto a name that is taken is a filename collision (the system offers to
    /// rename), not a generic failure.
    @Test func f43_moveCollisionIsFilenameCollision() async throws {
        try await R.withEngine("f43") { env in
            _ = try await R.put(env, "/", "a.txt", Data("a".utf8))
            _ = try await R.put(env, "/", "b.txt", Data("b".utf8))
            _ = try await env.engine.sync(env.repo)
            let a = try #require(try await env.engine.children(of: env.lib).first { $0.filename == "a.txt" })
            do {
                _ = try await env.engine.move(a.id, toParent: env.lib, newName: "b.txt")
                Issue.record("moved onto an existing name")
            } catch {
                #expect(ProviderErrors.classify(error) == .filenameCollision, "\(error)")
            }
        }
    }
}
