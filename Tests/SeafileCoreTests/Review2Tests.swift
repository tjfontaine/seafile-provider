import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Second-round review findings (187+, docs: seafile-provider-review2).
@Suite struct Review2Tests {
    func client(_ t: FakeTransport) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "acct", retry: fast)
    }

    /// How Django reads a query string or form body (application/x-www-form-urlencoded).
    static func djangoDecode(_ q: String) -> [(String, String)] {
        q.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "<bad>"
            }
            return (kv[0], kv.count > 1 ? kv[1] : "")
        }
    }

    static let nasty = ["/a+b&c=d#e%f;g.txt", "/C++/x y.txt", "/Caf\u{e9} \u{1F600}?.txt", "/50%+off/", "/plain/path-1_2.~"]

    // 187: "+" (and the rest) reach the server as the path we meant, in queries and in form bodies.
    @Test func f187_queriesAndFormsDecodeToTheSamePath() async throws {
        for p in Self.nasty {
            var c = URLComponents(string: "https://seafile.example.org/x")!
            c.percentEncodedQueryItems = FormEncoding.items([URLQueryItem(name: "p", value: p)])
            #expect(Self.djangoDecode(c.percentEncodedQuery!).first?.1 == p, "query \(p)")
            let body = String(decoding: FormEncoding.body([("p", p), ("operation", "rename")]), as: UTF8.self)
            #expect(Self.djangoDecode(body).map(\.1) == [p, "rename"], "form \(p)")
        }
        // through the client: every request a delete, rename, listing or mkdir sends
        let t = FakeTransport { r in
            pong(r) ?? HTTPResponse(status: 200, body: Data(#"{"dirent_list":[],"success":true}"#.utf8))
        }
        let c = client(t)
        for p in Self.nasty {
            try await c.delete(repo, path: p, isDirectory: false)
            try await c.rename(repo, path: p, to: "n+1.txt", isDirectory: false)
            _ = try await c.listDirectory(repo, path: p)
            try await c.makeDirectory(repo, path: p)
        }
        let sent = t.requests.filter { !$0.url.rawPath.hasSuffix("/api2/ping/") }
        #expect(!sent.isEmpty)
        var seen = Set<String>()
        for r in sent {
            let q = URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
            for (k, v) in Self.djangoDecode(q) where k == "p" { seen.insert(v) }
            #expect(!q.contains("+"), "a bare + in \(q)")
            if let b = r.body, r.headers["Content-Type"] == "application/x-www-form-urlencoded" {
                for (k, v) in Self.djangoDecode(String(decoding: b, as: UTF8.self)) where k == "newname" { #expect(v == "n+1.txt") }
            }
        }
        #expect(seen == Set(Self.nasty))
        // the web link to a folder's trash, too
        let u = try #require(WebLinks.trashURL(server: home, repo: repo, path: "/C++/x"))
        #expect(Self.djangoDecode(URLComponents(url: u, resolvingAgainstBaseURL: false)!.percentEncodedQuery!).first?.1 == "/C++/x")
    }

    // 188: a create never asks the server where an earlier partial upload stopped, and never sends a
    // chunk that continues one.
    @Test func f188_createNeverResumesTheServersPartialUpload() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            let path = r.url.rawPath
            if path.hasSuffix("/file/") { return HTTPResponse(status: 404) }
            if path.hasSuffix("/upload-link/") { return HTTPResponse(status: 200, body: Data(#""https://seafile.example.org/seafhttp/upload-api/u1""#.utf8)) }
            if path.hasSuffix("/file-uploaded-bytes/") { return HTTPResponse(status: 200, body: Data(#"{"uploadedBytes":6291456}"#.utf8)) }
            throw Down() // the block path is not scripted here; the scratch test runs it for real
        }
        var opts = UploadOptions(); opts.chunkSize = 4 << 20
        _ = try? await client(t).upload(repo, parentDir: "/", name: "big.bin", source: DataSource(Data(count: 20 << 20)), precondition: .mustNotExist, options: opts)
        #expect(!t.requests.contains { $0.url.rawPath.hasSuffix("/file-uploaded-bytes/") })
        #expect(!t.requests.contains { ($0.headers["Content-Range"] ?? "bytes 0-").hasPrefix("bytes 0-") == false })
    }

    // 193: a recovery only takes a keep-both name of ours, or the server's "name (n).ext", as our write.
    @Test func f193_keepBothNamesAreRecognisedExactly() {
        #expect(ConflictNamer.isKeepBoth("IMG_1 (1).JPG", of: "IMG_1.JPG", device: nil))
        #expect(ConflictNamer.isKeepBoth("IMG_1 (12).JPG", of: "IMG_1.JPG", device: "Test Mac"))
        #expect(!ConflictNamer.isKeepBoth("IMG_1 2.JPG", of: "IMG_1.JPG", device: "Test Mac"))
        #expect(!ConflictNamer.isKeepBoth("IMG_10.JPG", of: "IMG_1.JPG", device: nil))
        #expect(!ConflictNamer.isKeepBoth("IMG_1 (1).JPG.bak", of: "IMG_1.JPG", device: nil))
        #expect(!ConflictNamer.isKeepBoth("IMG_1 (a).JPG", of: "IMG_1.JPG", device: nil))
        #expect(!ConflictNamer.isKeepBoth("IMG_1 ().JPG", of: "IMG_1.JPG", device: nil))
        let ours = ConflictNamer(deviceName: "Test Mac").copyName(for: "notes.txt", taken: { _ in false })
        #expect(ConflictNamer.isKeepBoth(ours, of: "notes.txt", device: "Test Mac"))
        #expect(!ConflictNamer.isKeepBoth(ours, of: "notes.txt", device: nil))
        #expect(!ConflictNamer.isKeepBoth(ours, of: "notes.txt", device: "Other Mac"))
        #expect(ConflictNamer.isKeepBoth("Cafe\u{301} (2)", of: "Caf\u{e9}", device: nil)) // NFC, no extension
    }

    // 244 (found during 190): the log calling a file new splits the diff's content rename only when we
    // know the source's server id; one made and renamed inside one span of the log stays the same item.
    @Test func f244_logSilentAboutTheSourceKeepsTheDiffsRename() async throws {
        typealias P = FileIDPairingTests
        let o = try await P.run(["/c.txt": "same"], ["/d.txt": "same"], log: [P.ev(.add, "/d.txt", uuid: 2)], hasServerID: { _ in false })
        #expect(o.after["/d.txt"] == o.before["/c.txt"] && o.split == 0)
        let known = try await P.run(["/c.txt": "same"], ["/d.txt": "same"], log: [P.ev(.add, "/d.txt", uuid: 2)], hasServerID: { _ in true })
        #expect(known.after["/d.txt"] != known.before["/c.txt"] && known.split == 1)
    }

    // 192: a commit or folder object the sync started from that is gone is told apart from other errors.
    @Test func f192_historyGoneIsNotFoundOrCorrupt() {
        #expect(SyncEngine.historyGone(SeafileError.notFound))
        #expect(SyncEngine.historyGone(SeafileError.corrupt("bad fs object")))
        #expect(!SyncEngine.historyGone(SeafileError.transport("down")))
        #expect(!SyncEngine.historyGone(SeafileError.unauthorized))
        #expect(!SyncEngine.historyGone(SeafileError.libraryDeleted))
    }

    // 196: names that differ only in case (and normalisation) are the same name on the Mac's disk.
    @Test func f196b_collisionRenameShapes() {
        #expect(SyncEngine.looksLikeCollisionRename("Readme 2.md", of: "Readme.md", twin: "README.md"))
        #expect(SyncEngine.looksLikeCollisionRename("README 12.md", of: "Readme.md", twin: "README.md"))
        #expect(SyncEngine.looksLikeCollisionRename("readme.MD", of: "Readme.md", twin: "README.md"))
        #expect(!SyncEngine.looksLikeCollisionRename("Readme-renamed.md", of: "Readme.md", twin: "README.md"))
        #expect(!SyncEngine.looksLikeCollisionRename("Readme 2b.md", of: "Readme.md", twin: "README.md"))
        #expect(!SyncEngine.looksLikeCollisionRename("Notes.md", of: "Readme.md", twin: "README.md"))
    }

    @Test func f196_caseKey() {
        #expect(SyncEngine.caseKey("README.md") == SyncEngine.caseKey("Readme.md"))
        #expect(SyncEngine.caseKey("Cafe\u{301}.TXT") == SyncEngine.caseKey("caf\u{e9}.txt"))
        #expect(SyncEngine.caseKey("a.txt") != SyncEngine.caseKey("b.txt"))
    }

    // 197: kept-both notes, refused deletes, encrypted libraries and sign-in rows don't defer the
    // re-registration; open and failed writes do.
    @Test func f197_onlyUnuploadedWorkDefersTheUpgrade() {
        func row(_ k: NeedsALookItem.Kind) -> NeedsALookItem { NeedsALookItem(id: UUID().uuidString, kind: k, library: "L", path: "/x", date: Date()) }
        let notes = [row(.keptBoth), row(.deleteRefused), row(.encryptedLibrary), row(.signInNeeded), NeedsALookItem.signIn()]
        #expect(DomainFormat.unsynced(pendingUploads: 0, needsALook: notes) == 0)
        #expect(DomainFormat.unsynced(pendingUploads: 2, needsALook: notes) == 2)
        #expect(DomainFormat.unsynced(pendingUploads: 0, needsALook: notes + [row(.uploadFailed), row(.readOnlyEdit)]) == 2)
        let plan = DomainFormat.plan(registered: true, stored: 5, escalated: false, registeredSyncsTrash: false,
                                     pending: DomainFormat.unsynced(pendingUploads: 0, needsALook: notes))
        #expect(!plan.deferred)
    }

    // MARK: 208-213

    /// Something that ignores cancellation and finishes after `after`.
    static func stubborn(_ after: Duration) -> Task<Int, Never> {
        Task.detached {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread { Thread.sleep(forTimeInterval: Double(after.components.seconds) + Double(after.components.attoseconds) / 1e18); c.resume() }
            }
            return 7
        }
    }

    // 208: the catch-up wait really ends at its limit, even when the work ignores cancellation.
    @Test func f208_waitAtMostReturnsAtTheLimit() async throws {
        let clock = ContinuousClock()
        // the work runs 20 s; the wait must end long before. Generous margins: parallel CPU-bound suites
        // can hold every cooperative thread for seconds on a small CI runner (macOS CI, 3 cores)
        let slow = Self.stubborn(.seconds(20))
        let t0 = clock.now
        let got = await waitAtMost(.milliseconds(200), for: slow)
        let took = clock.now - t0
        #expect(got == nil)
        #expect(took < .seconds(10), "waited \(took)")
        let fast = Self.stubborn(.milliseconds(50))
        #expect(await waitAtMost(.seconds(5), for: fast) == 7)
        // a cancelled caller is not held either
        let outer = Task { await waitAtMost(.seconds(30), for: Self.stubborn(.seconds(20))) }
        outer.cancel()
        let t1 = clock.now
        #expect(await outer.value == nil)
        #expect(clock.now - t1 < .seconds(10))
        let src = try String(contentsOf: MacBatchTests.apple.appendingPathComponent("Extension/ExtensionRuntime.swift"), encoding: .utf8)
        #expect(src.contains("waitAtMost(Self.catchUpWait, for: work)") && !src.contains("withTaskGroup"))
    }

    // 209: the pending-set count can't hang the app's launch: the timeout ends the counter itself.
    @Test func f209_systemPendingTimeoutEndsTheCounter() throws {
        let src = try String(contentsOf: MacBatchTests.apple.appendingPathComponent("App/DomainController.swift"), encoding: .utf8)
        let body = try #require(src.range(of: "static func systemPending").map { String(src[$0.lowerBound...].prefix(1200)) })
        #expect(body.contains("counter.end(nil)") && !body.contains("withTaskGroup"))
        #expect(src.contains("    func end(_ n: Page?)") && !src.contains("private func end(_ n: Page?)"))
    }

    // 211: names the server sent that are unsafe to show are never recorded, whoever lists them.
    @Test func f211_unsafeServerNamesNeverReachTheMap() {
        var m = IdentityMap()
        let bad = ["invoice\u{202E}fdp.app", "..", ".", "a/b", "tab\there", String(repeating: "x", count: 256)]
        let ok = Dirent(id: .empty, mode: 0o100644, mtime: 1, name: "fine.txt")
        var changes = bad.map { TreeChange.added(path: "/" + $0, entry: Dirent(id: .empty, mode: 0o100644, mtime: 1, name: $0)) }
        changes.append(.added(path: "/fine.txt", entry: ok))
        _ = m.apply(changes, repo: repo)
        #expect(m.records(inLibrary: repo).map(\.path) == ["/fine.txt"])
        // renamed to an unsafe name: the item leaves
        let u = m.apply([.renamed(from: "/fine.txt", to: "/x\u{2066}y.txt", old: ok, new: Dirent(id: .empty, mode: 0o100644, mtime: 1, name: "x\u{2066}y.txt"))], repo: repo)
        #expect(m.records(inLibrary: repo).isEmpty && u.deleted.count == 1)
    }

    // 212: the trash anchor is a fixed-size generation, however much is in the trash; old generations
    // expire.
    @Test func f212_trashAnchorIsAGeneration() async throws {
        let store = try StateStore(path: ":memory:")
        let big = Set((0..<5000).map { _ in "i:\(UUID().uuidString.lowercased())" })
        let g1 = try await store.trashGeneration(for: big)
        let same = try await store.trashGeneration(for: big)
        #expect(same == g1) // unchanged trash, same anchor
        #expect(TrashChanges.anchor(generation: g1).count == 15)
        #expect(TrashChanges.generation(TrashChanges.anchor(generation: g1)) == g1)
        let kept = try await store.trashIDs(generation: g1)
        #expect(kept == big)
        var last = g1
        for i in 0..<20 { last = try await store.trashGeneration(for: ["i:\(i)"]) }
        #expect(last == g1 + 20)
        let pruned = try await store.trashIDs(generation: g1)
        #expect(pruned == nil) // pruned: the system re-enumerates
        let now = try await store.trashIDs(generation: last)
        #expect(now == ["i:19"])
        // an id-form anchor is not a generation (read as before)
        #expect(TrashChanges.generation(TrashChanges.anchor([])) == nil)
    }

    // 213: one runtime per domain in the process, closed by its last user; a new one waits for the close.
    @Test func f213_sharedRuntimePerDomain() async throws {
        final class Box: Sendable { let n: Int; let after: Task<Void, Never>?; init(_ n: Int, _ a: Task<Void, Never>?) { self.n = n; after = a } }
        let shared = SharedByKey<Box>()
        let made = Mutex(0), closed = Mutex<[Int]>([])
        let a = shared.acquire("d") { p in made.withLock { $0 += 1; return Box($0, p) } }
        let b = shared.acquire("d") { p in made.withLock { $0 += 1; return Box($0, p) } }
        #expect(a === b && shared.users("d") == 2 && a.after == nil)
        shared.release("d") { box in closed.withLock { $0.append(box.n) } }
        #expect(shared.users("d") == 1 && closed.withLock { $0 }.isEmpty)
        shared.release("d") { box in try? await Task.sleep(for: .milliseconds(200)); closed.withLock { $0.append(box.n) } }
        let c = shared.acquire("d") { p in made.withLock { $0 += 1; return Box($0, p) } }
        #expect(c !== a)
        let wait = try #require(c.after)
        await wait.value
        #expect(closed.withLock { $0 } == [1]) // the old one was closed before the new one may start
        let src = try String(contentsOf: MacBatchTests.apple.appendingPathComponent("Extension/FileProviderExtension.swift"), encoding: .utf8)
        #expect(src.contains("ExtensionRuntime.shared.acquire") && src.contains("ExtensionRuntime.shared.release"))
    }
}

/// 188 against the scratch server: someone else's interrupted upload of the same name is left alone.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Review2ScratchTests {
    @Test func f188_anotherClientsPartialUploadIsNotSpliced() async throws {
        let c = try await Scratch.client()
        let repo = try await c.createLibrary(name: "r2-188-\(UInt32.random(in: 0...UInt32.max))")
        do {
            // another client sends the first 6 MiB of a different file under the same name, then stops
            let theirs = pseudoRandom(6 << 20, seed: 11)
            let url = try await c.link("upload", repo, "/")
            let (body, ct) = Multipart.encode(fields: [("parent_dir", "/"), ("replace", "0")], fileName: "clip.mov", content: theirs)
            let r = try await c.transport.send(HTTPRequest(method: "POST", url: url, headers: ["Content-Type": ct, "Content-Range": "bytes 0-\((6 << 20) - 1)/\(20 << 20)",
                                                                                         "Content-Disposition": "attachment; filename=\"clip.mov\""], body: body, timeout: 120))
            #expect((200..<300).contains(r.status))
            #expect(try await c.uploadedBytes(repo, parentDir: "/", name: "clip.mov") == 6 << 20)
            // our create of a 20 MiB file under that name
            let ours = pseudoRandom(20 << 20, seed: 12)
            var opts = UploadOptions(); opts.chunkSize = 6 << 20
            let up = try await c.upload(repo, parentDir: "/", name: "clip.mov", source: DataSource(ours), precondition: .mustNotExist, options: opts)
            let want = try ContentHasher().hash(DataSource(ours)).fileID
            #expect(up.size == Int64(ours.count) && up.fileID == want)
            let (_, files, _) = try await c.tree(repo)
            let f = try #require(files["/" + up.name])
            let reader = BlockReader(client: c, repo: repo, maxInFlight: 4)
            let layout = try await reader.layout(file: f.id)
            let got = try await reader.read(layout, range: 0..<Int64(ours.count))
            #expect(got == ours)
        } catch {
            try? await c.deleteLibrary(repo)
            throw error
        }
        try await c.deleteLibrary(repo)
    }

    // 243 (found during 186): a file whose name is outside the Basic Multilingual Plane can be edited.
    @Test func f243_emojiNamedFileCanBeEdited() async throws {
        try await EngineScratchTests.withEngine("r2-243") { env in
            let name = "\u{1F600} notes.txt"
            let made = try await env.engine.create(in: env.lib, name: name, isDirectory: false,
                                                   stagedFile: try EngineScratchTests.stage(env, Data("one\n".utf8)), mtime: nil)
            let v2 = Data("two, longer\n".utf8)
            let edited = try await env.engine.modifyContents(made.id, baseContentVersion: made.contentVersion,
                                                             stagedFile: try EngineScratchTests.stage(env, v2), mtime: nil)
            #expect(edited.id == made.id && edited.contentVersion != made.contentVersion)
            let back = try await EngineScratchTests.fetch(env, made.id)
            #expect(back == v2)
            let id = try await env.client.fileID(env.repo, path: "/" + name)
            #expect(id != nil)
        }
    }

    // MARK: 189-197 (engine, scratch server)

    typealias R = ReviewScratchTests
    static func hash(_ d: Data) throws -> ObjectID { try ContentHasher().hash(DataSource(d)).fileID }
    static func names(_ env: R.Env, _ dir: String = "/") async throws -> [String] {
        try await env.other.listDirectory(env.repo, path: dir).map(\.name).sorted()
    }

    // 189: a newer save keeps the name when our own earlier save of the item landed and the extension
    // was killed (sent) or the call cancelled after the commit (left pending, run once).
    @Test func f189_newerSaveKeepsTheNameOverOurOwnInterruptedOne() async throws {
        try await R.withEngine("r2-189") { env in
            let e = env.engine
            for (i, sent) in [true, false].enumerated() {
                let name = "doc\(i).txt"
                let f = try await e.create(in: env.lib, name: name, isDirectory: false, stagedFile: try R.stage(env, Data("v0".utf8)), mtime: nil)
                let v1 = Data("v1 \(i)".utf8), v2 = Data("v2, the latest \(i)".utf8)
                try await R.overwrite(env, "/" + name, v1) // our v1 committed; the answer never came back
                var m = JournalEntry(kind: .modify, itemID: f.id, repo: env.repo, path: "/" + name, baseFileID: f.fileID,
                                     stagedFile: try R.stage(env, v1), expectedFileID: try Self.hash(v1))
                m.attempts = 1
                if sent { m.state = .sent } else { m.lastError = "cancelled" }
                try await e.store.journalInsert(m)
                let out = try await e.modifyContents(f.id, baseContentVersion: f.contentVersion, stagedFile: try R.stage(env, v2), mtime: nil)
                #expect(out.id == f.id && out.filename == name)
                let got = try await R.content(env, "/" + name)
                #expect(got == v2)
                let here = try await Self.names(env).filter { $0.hasPrefix("doc\(i)") }
                #expect(here == [name], "no keep-both copy: \(here)")
            }
            let conflicts = try await e.conflicts()
            #expect(conflicts.isEmpty)
        }
    }

    // 190: a write recorded before a rename on the server follows the item to its new name.
    @Test func f190_pendingWriteFollowsARenameOnTheServer() async throws {
        try await R.withEngine("r2-190") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try R.stage(env, Data("a0".utf8)), mtime: nil)
            let c = try await e.create(in: env.lib, name: "c.txt", isDirectory: false, stagedFile: try R.stage(env, Data("c0".utf8)), mtime: nil)
            let edit = Data("edited here".utf8)
            let m = JournalEntry(kind: .modify, itemID: a.id, repo: env.repo, path: "/a.txt", baseFileID: a.fileID,
                                 stagedFile: try R.stage(env, edit), expectedFileID: try Self.hash(edit))
            let d = JournalEntry(kind: .delete, itemID: c.id, repo: env.repo, path: "/c.txt", baseFileID: c.fileID)
            try await e.store.journalInsert(m)
            try await e.store.journalInsert(d)
            try await env.other.rename(env.repo, path: "/a.txt", to: "b.txt", isDirectory: false)
            try await env.other.rename(env.repo, path: "/c.txt", to: "d.txt", isDirectory: false)
            _ = try await e.sync(env.repo)
            #expect(await e.item(a.id)?.path == "/b.txt")
            #expect(await e.item(c.id)?.path == "/d.txt")
            await e.recoverJournal()
            let got = try await R.content(env, "/b.txt")
            #expect(got == edit)
            let left = try await Self.names(env)
            #expect(left == ["b.txt"], "the old name came back or the delete missed: \(left)")
            #expect(try await e.store.journalEntry(m.opID)?.state == .done)
            #expect(try await e.store.journalEntry(d.opID)?.state == .done)
            #expect(await e.item(a.id)?.path == "/b.txt")
        }
    }

    // 191: two saves of the same item at once with the same content: one file, no keep-both.
    @Test func f191_sameItemWritesRunOneAtATime() async throws {
        try await R.withEngine("r2-191") { env in
            let e = env.engine
            let f0 = try await e.create(in: env.lib, name: "same.bin", isDirectory: false, stagedFile: try R.stage(env, Data("v0".utf8)), mtime: nil)
            // one save first, so the server's precondition support is known: on the fork, the first update is
            // also a refused probe (a second POST that is not what this test counts)
            let f = try await e.modifyContents(f0.id, baseContentVersion: f0.contentVersion, stagedFile: try R.stage(env, Data("v0b".utf8)), mtime: nil)
            let v = pseudoRandom(256 << 10, seed: 191)
            let s2 = try R.stage(env, v)
            let fired = Mutex(false), uploads = Mutex(0)
            let second = Mutex<Task<ProviderItem, any Error>?>(nil)
            let base = f.contentVersion
            env.hooks.set(before: { r in
                if r.isUpload { uploads.withLock { $0 += 1 } }
                guard r.isUpload, fired.withLock({ let was = $0; $0 = true; return !was }) else { return .pass }
                // the system sends the same save again while the first is on the wire
                second.withLock { $0 = Task { try await e.modifyContents(f.id, baseContentVersion: base, stagedFile: s2, mtime: nil) } }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                return .pass
            })
            let first = try await e.modifyContents(f.id, baseContentVersion: base, stagedFile: try R.stage(env, v), mtime: nil)
            let t = try #require(second.withLock { $0 })
            let other = try await t.value
            env.hooks.clear()
            #expect(first.id == f.id && other.id == f.id)
            // the second waited for the first and found its content there: one upload, not a race of two
            // (a server that checks the base keeps both when two race; stock takes the same bytes twice)
            #expect(uploads.withLock { $0 } == 1)
            let here = try await Self.names(env)
            #expect(here == ["same.bin"], "\(here)")
            let conflicts = try await e.conflicts()
            #expect(conflicts.isEmpty)
            let got = try await R.content(env, "/same.bin")
            #expect(got == v)
        }
    }

    // 192: the commit last synced to is gone (a restore, or history cleaned up): the next sync compares
    // the whole library instead of failing for good, keeps identities, drops what is gone.
    @Test func f192_syncRecoversWhenTheAnchorIsGone() async throws {
        try await R.withEngine("r2-192") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try R.stage(env, Data("a0".utf8)), mtime: nil)
            let b = try await e.create(in: env.lib, name: "b.txt", isDirectory: false, stagedFile: try R.stage(env, Data("b0".utf8)), mtime: nil)
            let keep = try await e.create(in: env.lib, name: "keep.txt", isDirectory: false, stagedFile: try R.stage(env, Data("k".utf8)), mtime: nil)
            _ = try await e.sync(env.repo)
            try await e.store.setAnchor(env.repo, ObjectID(String(repeating: "ab", count: 20))!)
            try await R.overwrite(env, "/a.txt", Data("a1, theirs".utf8))
            try await env.other.delete(env.repo, path: "/b.txt", isDirectory: false)
            _ = try await R.put(env, "/", "c.txt", Data("c".utf8))
            _ = try await e.sync(env.repo)
            #expect(await e.item(a.id)?.path == "/a.txt")
            #expect(await e.item(keep.id)?.path == "/keep.txt")
            #expect(await e.item(b.id) == nil)
            let got = try await EngineScratchTests.fetch(EngineScratchTests.Env(client: env.client, engine: e, repo: env.repo, lib: env.lib, dir: env.dir), a.id)
            #expect(got == Data("a1, theirs".utf8))
            let kids = try await e.children(of: env.lib).map(\.filename).sorted()
            #expect(kids == ["a.txt", "c.txt", "keep.txt"])
            let anchor = try await e.store.anchor(env.repo)
            let head = try await env.other.headCommitID(env.repo)
            #expect(anchor == head)
        }
    }

    // 193: recovery never takes someone else's same-content file for our create.
    @Test func f193_recoveryDoesNotAdoptAnotherFile() async throws {
        try await R.withEngine("r2-193") { env in
            let e = env.engine
            let photo = pseudoRandom(64 << 10, seed: 193)
            // (a) a file that merely starts with our name
            _ = try await R.put(env, "/", "IMG_1 2.JPG", photo)
            var c1 = JournalEntry(kind: .createFile, itemID: .mint(), repo: env.repo, path: "/IMG_1.JPG",
                                  stagedFile: try R.stage(env, photo), expectedFileID: try Self.hash(photo))
            c1.state = .sent
            try await e.store.journalInsert(c1)
            await e.recoverJournal()
            #expect(try await env.other.dirent(env.repo, path: "/IMG_1.JPG") != nil)
            // (b) a server keep-both name the map already knows as another item
            _ = try await R.put(env, "/", "IMG_2.JPG", Data("someone's other photo".utf8))
            _ = try await R.put(env, "/", "IMG_2 (1).JPG", photo)
            _ = try await e.sync(env.repo)
            let known = try #require(try await e.children(of: env.lib).first { $0.filename == "IMG_2 (1).JPG" })
            var c2 = JournalEntry(kind: .createFile, itemID: .mint(), repo: env.repo, path: "/IMG_2.JPG",
                                  stagedFile: try R.stage(env, photo), expectedFileID: try Self.hash(photo))
            c2.state = .sent
            try await e.store.journalInsert(c2)
            await e.recoverJournal()
            #expect(await e.item(known.id)?.path == "/IMG_2 (1).JPG")
            let mine = try #require(await e.item(c2.itemID))
            #expect(mine.path != "/IMG_2 (1).JPG" && mine.path.hasPrefix("/IMG_2"))
            let all = try await Self.names(env)
            #expect(all.filter { $0.hasPrefix("IMG_2") }.count == 3, "\(all)")
        }
    }

    // 194: the same content dropped again under a name an earlier create used, after that item was
    // renamed, is a new file.
    @Test func f194_createAfterRenameIsANewFile() async throws {
        try await R.withEngine("r2-194") { env in
            let e = env.engine
            let d = Data("same bytes".utf8)
            let x = try await e.create(in: env.lib, name: "X.txt", isDirectory: false, stagedFile: try R.stage(env, d), mtime: nil)
            _ = try await e.move(x.id, toParent: env.lib, newName: "Y.txt")
            let again = try await e.create(in: env.lib, name: "X.txt", isDirectory: false, stagedFile: try R.stage(env, d), mtime: nil)
            #expect(again.id != x.id && again.filename == "X.txt")
            let here = try await Self.names(env)
            #expect(here == ["X.txt", "Y.txt"])
            #expect(await e.item(x.id)?.path == "/Y.txt")
        }
    }

    // 195: a new write of an item whose move was interrupted with the item parked finishes the move
    // rather than cancelling it, and the item is never left under the parking name.
    @Test func f195_interruptedMoveIsFinishedNotStranded() async throws {
        try await R.withEngine("r2-195") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "A", isDirectory: true, stagedFile: nil, mtime: nil)
            _ = try await e.create(in: env.lib, name: "B", isDirectory: true, stagedFile: nil, mtime: nil)
            let f = try await e.create(in: a.id, name: "plan.txt", isDirectory: false, stagedFile: try R.stage(env, Data("plan".utf8)), mtime: nil)
            var mv = JournalEntry(kind: .move, itemID: f.id, repo: env.repo, path: "/A/plan.txt", targetPath: "/B/later.txt", baseFileID: f.fileID)
            mv.state = .sent; mv.attempts = 1
            try await env.other.rename(env.repo, path: "/A/plan.txt", to: OperationExecutor.parkingName(mv), isDirectory: false)
            try await e.store.journalInsert(mv)
            // the person renames it again before recovery ran
            let out = try await e.move(f.id, toParent: env.lib, newName: "final.txt")
            #expect(out.id == f.id && out.path == "/final.txt")
            let got = try await R.content(env, "/final.txt")
            #expect(got == Data("plan".utf8))
            let inA = try await Self.names(env, "/A"), inB = try await Self.names(env, "/B")
            #expect(inA.isEmpty && inB.isEmpty, "A: \(inA) B: \(inB)")
            #expect(try await e.store.journalEntry(mv.opID)?.state == .done)
        }
    }

    // 196, 196b: a rename that only makes room for a case twin is not applied, and is answered with the
    // server's name (so Finder puts it back) plus a Needs a look row; a name the person chose is applied.
    @Test func f196_caseTwinRenames() async throws {
        try await R.withEngine("r2-196") { env in
            let e = env.engine
            _ = try await R.put(env, "/", "README.md", Data("one".utf8))
            _ = try await R.put(env, "/", "Readme.md", Data("two".utf8))
            _ = try await e.sync(env.repo)
            let kids = try await e.children(of: env.lib)
            let twin = try #require(kids.first { $0.filename == "Readme.md" })
            let back = try await e.move(twin.id, toParent: env.lib, newName: "Readme 2.md")
            #expect(back.filename == "Readme.md" && back.id == twin.id)
            #expect(try await Self.names(env) == ["README.md", "Readme.md"])
            let look = try await e.needsALook()
            #expect(look.filter { $0.kind == .caseTwin && $0.itemID == twin.id.raw }.count == 1)
            _ = try await e.move(twin.id, toParent: env.lib, newName: "README 3.md") // again: one row
            let look2 = try await e.needsALook()
            #expect(look2.filter { $0.kind == .caseTwin }.count == 1)
            // the person's own name: applied, and the clash is over on the server too
            let moved = try await e.move(twin.id, toParent: env.lib, newName: "Readme-renamed.md")
            #expect(moved.filename == "Readme-renamed.md")
            #expect(try await Self.names(env) == ["README.md", "Readme-renamed.md"])
        }
    }

    // 190b (the Mac's ordering): edit and delete made while the server can't be reached, the file renamed
    // on the server meanwhile, the server back, the queued writes run before any sync.
    @Test func f190b_offlineWriteFollowsARenameBeforeAnySync() async throws {
        try await R.withEngine("r2-190b") { env in
            let e = env.engine
            let a = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try R.stage(env, Data("a0".utf8)), mtime: nil)
            let c = try await e.create(in: env.lib, name: "c.txt", isDirectory: false, stagedFile: try R.stage(env, Data("c0".utf8)), mtime: nil)
            _ = try await e.sync(env.repo) // ids learned where the server has them
            env.hooks.set(before: { _ in throw SeafileError.transport("simulated: server unreachable") })
            let edit = Data("a0, appended offline".utf8)
            _ = try? await e.modifyContents(a.id, baseContentVersion: a.contentVersion, stagedFile: try R.stage(env, edit), mtime: nil)
            _ = try? await e.delete(c.id, baseContentVersion: c.contentVersion)
            let queued = try await R.open(env)
            #expect(queued.count == 2, "\(queued.map { "\($0.kind) \($0.state)" })")
            try await env.other.rename(env.repo, path: "/a.txt", to: "b.txt", isDirectory: false)
            try await env.other.rename(env.repo, path: "/c.txt", to: "d.txt", isDirectory: false)
            env.hooks.clear()
            await e.recoverJournal() // no sync first
            let got = try await R.content(env, "/b.txt")
            #expect(got == edit)
            let left = try await Self.names(env)
            #expect(left == ["b.txt"], "\(left)")
            #expect(await e.item(a.id)?.path == "/b.txt")
            #expect(await e.item(c.id) == nil)
            let open = try await R.open(env)
            #expect(open.isEmpty)
        }
    }
}
