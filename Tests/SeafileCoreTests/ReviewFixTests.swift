import Foundation
import Testing
@testable import SeafileCore

/// Regression tests for the 2026-12-18 adversarial review (findings numbered as in the review).
/// Each test names its finding; scratch-server tests for the same findings live in EngineScratchTests.
@Suite struct ReviewFixTests {
    /// Finding 1: the partial range is aligned to the system's alignment even when server blocks are not
    /// (content-defined chunking), covers the request, and ends on the alignment or at end of file.
    @Test(arguments: 0..<40)
    func f01_partialRangeIsAligned(seed: Int) throws {
        var rng = SplitMix(seed: UInt64(seed) &+ 101)
        let sizes = (0..<Int(rng.next() % 6 + 1)).map { _ in Int64(rng.next() % 5_000 + 1) }
        let total = sizes.reduce(0, +)
        let ids = sizes.indices.map { _ in ObjectID(String(repeating: "a", count: 40))! }
        let layout = try FileLayout(file: FileObject(size: total, blockIDs: ids), blockSizes: sizes)
        let align = [1, 512, 4096, 1 << 20][Int(rng.next() % 4)]
        let lo = Int64(rng.next() % UInt64(total)), hi = min(total, lo + Int64(rng.next() % 3_000) + 1)
        let r = layout.alignedRange(covering: lo..<hi, alignment: align)
        #expect(r.lowerBound <= lo && r.upperBound >= hi)
        #expect(r.lowerBound % Int64(align) == 0)
        #expect(r.upperBound % Int64(align) == 0 || r.upperBound == total)
        #expect(r.upperBound <= total)
        #expect(layout.alignedRange(covering: total..<(total + 5), alignment: align).isEmpty)
    }

    /// Finding 2: a missing, unreadable or empty accounts list never removes domains (that would throw
    /// away the local replica, unsynced edits included); only a domain whose account is positively gone is.
    @Test func f02_domainReconcileNeverRemovesOnAFailedOrEmptyLoad() throws {
        let a = AccountConfig(id: "a", displayName: "A", primaryURL: URL(string: "https://example.invalid")!, username: "u", deviceName: "d")
        let b = AccountConfig(id: "b", displayName: "B", primaryURL: URL(string: "https://example.invalid")!, username: "u", deviceName: "d")
        #expect(DomainReconcile.plan(registered: ["a", "b"], accounts: nil) == .init(add: [], remove: []))
        #expect(DomainReconcile.plan(registered: ["a", "b"], accounts: []) == .init(add: [], remove: []))
        #expect(DomainReconcile.plan(registered: ["a", "b"], accounts: [a]) == .init(add: [], remove: ["b"]))
        #expect(DomainReconcile.plan(registered: [], accounts: [a, b]) == .init(add: ["a", "b"], remove: []))
        // the store tells a missing file apart from an empty list
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir)
        #expect(try store.loadIfPresent() == nil)
        try store.save([])
        #expect(try store.loadIfPresent() == [])
    }

    static let repo = RepoID("11111111-2222-3333-4444-555555555555")!
    static func dirent(_ name: String, dir: Bool = false, id: String = String(repeating: "a", count: 40)) -> Dirent {
        Dirent(id: ObjectID(id)!, mode: dir ? Dirent.directoryMode : Dirent.fileMode, mtime: 1, name: name, size: dir ? nil : 1)
    }

    /// Finding 3: while a create is in flight at a path, a sync that sees the server item there does not
    /// mint an id; the create's own id is the only one, and an item that turned out to be someone else's
    /// is added when the create finishes. `put` keeps one id per path whatever the order.
    @Test(arguments: 0..<60)
    func f03_oneIDPerPathUnderInterleavedSyncs(seed: Int) throws {
        var rng = SplitMix(seed: UInt64(seed) &+ 3)
        var map = IdentityMap()
        let names = ["a.txt", "b.txt", "c.txt", "D"]
        var inFlight: [String: ItemID] = [:]
        for _ in 0..<40 {
            let n = names[Int(rng.next() % UInt64(names.count))], p = "/" + n
            switch rng.next() % 5 {
            case 0: // a create begins
                if inFlight[p] == nil, map.id(repo: Self.repo, path: p) == nil { let id = ItemID.mint(); inFlight[p] = id; map.reserve(id, repo: Self.repo, path: p) }
            case 1: // a sync sees the path added (ours echoed, or someone else's)
                _ = map.apply([.added(path: p, entry: Self.dirent(n, dir: n == "D"))], repo: Self.repo)
                if let id = inFlight[p] { #expect(map.id(repo: Self.repo, path: p) == nil || map.id(repo: Self.repo, path: p) == id) }
            case 2: // the create finishes: adopt at the path, then release
                if let id = inFlight.removeValue(forKey: p) {
                    map.adopt(id, repo: Self.repo, path: p, entry: Self.dirent(n, dir: n == "D"))
                    map.release(repo: Self.repo, path: p)
                    #expect(map.id(repo: Self.repo, path: p) == id)
                }
            case 3: // the create fails: release (a deferred server item appears)
                if inFlight.removeValue(forKey: p) != nil { map.release(repo: Self.repo, path: p) }
            default: // a sync sees it deleted
                _ = map.apply([.deleted(path: p, entry: Self.dirent(n, dir: n == "D"))], repo: Self.repo)
            }
            #expect(map.pathsAreUnique)
        }
    }

    /// Finding 13: a file replaced by a folder at the same path (TreeDiff: add + delete) ends as a new
    /// folder item, not deleted right after being added.
    @Test func f13_typeChangeAtTheSamePath() throws {
        var map = IdentityMap()
        _ = map.apply([.added(path: "/x", entry: Self.dirent("x"))], repo: Self.repo)
        let file = try #require(map.id(repo: Self.repo, path: "/x"))
        let u = map.apply([.added(path: "/x", entry: Self.dirent("x", dir: true)), .deleted(path: "/x", entry: Self.dirent("x"))], repo: Self.repo)
        let folder = try #require(map.id(repo: Self.repo, path: "/x"))
        #expect(folder != file)
        #expect(map.record(folder)?.entry.isDirectory == true)
        #expect(u.deleted == [file] && u.updated.map(\.id) == [folder])
        #expect(map.pathsAreUnique)
    }

    /// Finding 16: an item with a write in flight that a sync sees at the file id the write will produce
    /// is our own save, not "edited on both"; a different id still is.
    @Test func f16_ownSaveIsNotAConflict() throws {
        var map = IdentityMap()
        _ = map.apply([.added(path: "/o.txt", entry: Self.dirent("o.txt"))], repo: Self.repo)
        let id = try #require(map.id(repo: Self.repo, path: "/o.txt"))
        map.markDirty(id)
        let ours = ObjectID(String(repeating: "b", count: 40))!
        map.expect(id, fileID: ours)
        let u1 = map.apply([.modified(path: "/o.txt", old: Self.dirent("o.txt"), new: Self.dirent("o.txt", id: ours.hex))], repo: Self.repo)
        #expect(u1.conflicts.isEmpty)
        let theirs = String(repeating: "c", count: 40)
        let u2 = map.apply([.modified(path: "/o.txt", old: Self.dirent("o.txt", id: ours.hex), new: Self.dirent("o.txt", id: theirs))], repo: Self.repo)
        #expect(u2.conflicts.map(\.id) == [id])
    }

    /// Finding 14: the map keeps the server's spelling of a name (NFD here) for requests, finds it by
    /// either form, and the client sends exactly those bytes.
    @Test func f14_serverSpellingIsKeptAndSent() async throws {
        let nfd = "/Re\u{301}sume\u{301}.txt"
        var map = IdentityMap()
        _ = map.apply([.added(path: nfd, entry: Self.dirent("Re\u{301}sume\u{301}.txt"))], repo: Self.repo)
        let id = try #require(map.id(repo: Self.repo, path: "/R\u{e9}sum\u{e9}.txt"))
        #expect(map.record(id)!.path.unicodeScalars.elementsEqual(nfd.unicodeScalars))

        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            return HTTPResponse(status: 200, body: Data("{\"dirent_list\":[]}".utf8))
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://seafile.example.org")!], transport: t), transport: t, accountToken: "acct")
        try await c.delete(Self.repo, path: nfd, isDirectory: false)
        try await c.rename(Self.repo, path: nfd, to: "Neu\u{308}.txt", isDirectory: false)
        try await c.move(Self.repo, path: nfd, toRepo: Self.repo, toDir: "/Fo\u{308}lder")
        _ = try await c.dirent(Self.repo, path: "/Fo\u{308}lder/x")
        let sent = t.requests.filter { pong($0) == nil }
        let enc = "Re%CC%81sume%CC%81.txt"
        #expect(sent[0].url.absoluteString.contains(enc))
        #expect(sent[1].url.absoluteString.contains(enc) && String(decoding: sent[1].body ?? Data(), as: UTF8.self).contains("Neu%CC%88.txt"))
        let move = try JSONSerialization.jsonObject(with: sent[2].body ?? Data()) as? [String: Any]
        #expect((move?["src_dirents"] as? [String])?.first?.unicodeScalars.elementsEqual("Re\u{301}sume\u{301}.txt".unicodeScalars) == true)
        #expect((move?["dst_parent_dir"] as? String)?.unicodeScalars.elementsEqual("/Fo\u{308}lder".unicodeScalars) == true)
        #expect(sent[3].url.absoluteString.contains("Fo%CC%88lder"))
    }

    /// Finding 3 (store backstop): one row per (library, NFC path); a v1 database with duplicates is
    /// migrated to one.
    @Test func f03_storeKeepsOneRowPerPath() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("v1.db").path
        do { // a version-1 database, with the duplicate the old code could leave
            let db = try SQLiteDB(path: path)
            try db.exec("""
            CREATE TABLE items(id TEXT PRIMARY KEY, repo TEXT NOT NULL, parent TEXT NOT NULL, path TEXT NOT NULL, fs_id TEXT NOT NULL,
                mode INTEGER NOT NULL, mtime INTEGER NOT NULL, size INTEGER NOT NULL, dirty INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO meta VALUES('schema','1');
            """)
            for (id, p) in [("i:a", "/Caf\u{e9}"), ("i:b", "/Cafe\u{301}")] {
                try db.query("INSERT INTO items VALUES(?,?,?,?,?,?,?,?,0)", [.text(id), .text(Self.repo.value), .text("lib:x"), .text(p), .text(String(repeating: "a", count: 40)), .int(Int64(Dirent.fileMode)), .int(1), .int(1)])
            }
        }
        let store = try StateStore(path: path)
        #expect(try await store.loadIdentity().count == 1)
        #expect(try await store.meta("schema") == String(StateStore.schemaVersion)) // v14: atomic ownership; v13: abandoned_sessions; v12: upload_leases; v11: journal.sends; v10: journal.answered_early (large uploads); v9: journal.upload_session (finding 245); v8: journal.fail_reason (finding 201); v3: journal.target_repo (finding 63); v4: libraries.mtime (finding 77); v5: journal.template_id (finding 81); v6: trashed (finding 151); v7: server_ids (finding 186)
        let r = ItemRecord(id: ItemID(raw: "i:c"), repo: Self.repo, parent: .library(Self.repo), path: "/Caf\u{e9}", entry: DirentSnapshot(Self.dirent("Caf\u{e9}")))
        try await store.save(upserts: [r], deletes: [])
        #expect(try await store.loadIdentity().count == 1) // the stale row at the same path is replaced
    }
}
