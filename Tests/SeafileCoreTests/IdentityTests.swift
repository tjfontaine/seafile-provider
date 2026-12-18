import Foundation
import Testing
@testable import SeafileCore

@Suite struct IdentityTests {
    let repo = RepoID("2938542b-d8db-45da-bf47-12476c3a7c59")!

    func step(_ map: inout IdentityMap, _ s: MemoryStore, _ from: ObjectID?, _ to: ObjectID) async throws -> IdentityUpdate {
        map.apply(try await TreeDiff(source: s).diff(old: from, new: to), repo: repo)
    }

    @Test func renameAndFolderMoveKeepIdentifiers() async throws {
        let s = MemoryStore()
        var map = IdentityMap()
        let r1 = s.build(["Photos/2026/a.jpg": "A", "Photos/2026/b.jpg": "B", "notes.txt": "n"])
        _ = try await step(&map, s, nil, r1)
        let aID = try #require(map.id(repo: repo, path: "/Photos/2026/a.jpg"))
        let folderID = try #require(map.id(repo: repo, path: "/Photos/2026"))
        let notesID = try #require(map.id(repo: repo, path: "/notes.txt"))

        let r2 = s.build(["Pictures/2026/a.jpg": "A", "Pictures/2026/b.jpg": "B", "notes-renamed.txt": "n"])
        let u = try await step(&map, s, r1, r2)
        #expect(u.deleted.isEmpty)
        #expect(map.id(repo: repo, path: "/Pictures/2026/a.jpg") == aID)
        #expect(map.id(repo: repo, path: "/Pictures/2026") == folderID)
        #expect(map.id(repo: repo, path: "/notes-renamed.txt") == notesID)
        #expect(map.record(aID)?.parent == folderID)
        #expect(map.id(repo: repo, path: "/Photos/2026/a.jpg") == nil)
    }

    @Test func editKeepsIdentifierAndBumpsContentVersion() async throws {
        let s = MemoryStore()
        var map = IdentityMap()
        let r1 = s.build(["a.txt": "1"]), r2 = s.build(["a.txt": "2"])
        _ = try await step(&map, s, nil, r1)
        let id = try #require(map.id(repo: repo, path: "/a.txt"))
        let v1 = try #require(map.record(id)).contentVersion
        _ = try await step(&map, s, r1, r2)
        #expect(map.id(repo: repo, path: "/a.txt") == id)
        #expect(map.record(id)?.contentVersion != v1)
    }

    @Test func dirtyItemsAreNeverReportedDeleted() async throws {
        let s = MemoryStore()
        var map = IdentityMap()
        let r1 = s.build(["Work/draft.txt": "d", "Work/old.txt": "o", "x.txt": "x"])
        _ = try await step(&map, s, nil, r1)
        let draft = try #require(map.id(repo: repo, path: "/Work/draft.txt"))
        let old = try #require(map.id(repo: repo, path: "/Work/old.txt"))
        map.markDirty(draft)
        let u = try await step(&map, s, r1, s.build(["x.txt": "x"]))  // someone deleted Work/ on the server
        #expect(!u.deleted.contains(draft))
        #expect(!u.deleted.contains(map.id(repo: repo, path: "/Work") ?? draft)) // the folder stays too
        #expect(u.deleted.contains(old))
        #expect(u.conflicts.map(\.id) == [draft])
        #expect(map.record(draft) != nil)
    }

    @Test func serverEditOfDirtyFileIsAConflict() async throws {
        let s = MemoryStore()
        var map = IdentityMap()
        let r1 = s.build(["b.numbers": "v1"])
        _ = try await step(&map, s, nil, r1)
        let id = try #require(map.id(repo: repo, path: "/b.numbers"))
        map.markDirty(id)
        let u = try await step(&map, s, r1, s.build(["b.numbers": "v2 from the web"]))
        #expect(u.conflicts.map(\.id) == [id])
    }

    @Test func libraryRootsAndUnicodeNormalization() {
        var map = IdentityMap()
        #expect(map.id(repo: repo, path: "/") == .library(repo))
        #expect(ItemID.library(repo).libraryRepo == repo)
        let mine = ItemID.mint()
        map.adopt(mine, repo: repo, path: "/Cafe\u{301}.txt", entry: Dirent(id: .empty, mode: Dirent.fileMode, mtime: 0, name: "x", size: 0))
        #expect(map.id(repo: repo, path: "/Caf\u{e9}.txt") == mine) // NFD and NFC name the same item
        map.moveLocal(mine, toPath: "/Renamed.txt")
        #expect(map.id(repo: repo, path: "/Renamed.txt") == mine)
        #expect(map.id(repo: repo, path: "/Caf\u{e9}.txt") == nil)
    }

    @Test func snapshotRoundTrip() async throws {
        let s = MemoryStore()
        var map = IdentityMap()
        _ = try await step(&map, s, nil, s.build(["a/b/c.txt": "c", "d.txt": "d"]))
        let back = try JSONDecoder().decode(IdentityMap.self, from: JSONEncoder().encode(map))
        #expect(back.count == map.count)
        #expect(back.id(repo: repo, path: "/a/b/c.txt") == map.id(repo: repo, path: "/a/b/c.txt"))
    }

    /// Property: after any random sequence of edits, the map holds exactly the server's paths, every
    /// parent link is right, and items whose path survived keep their identifier.
    @Test(arguments: 0..<40)
    func randomHistoriesStayConsistent(seed: Int) async throws {
        var rng = SplitMix(seed: UInt64(seed) &+ 77)
        let s = MemoryStore()
        var map = IdentityMap()
        var files: [String: String?] = ["a/x.txt": "x", "a/y.txt": "y", "b/z.txt": "z", "top.txt": "t"]
        var root = s.build(files)
        _ = try await step(&map, s, nil, root)
        for _ in 0..<6 {
            var next = files
            let keys = next.keys.sorted()
            let k = keys[Int(rng.next() % UInt64(keys.count))]
            switch rng.next() % 4 {
            case 0: next["n\(rng.next() % 100)/f\(rng.next() % 9).txt"] = .some("new \(rng.next())")
            case 1: if next.count > 1 { next[k] = nil }
            case 2: let v = next.removeValue(forKey: k)!; next["moved\(rng.next() % 5)/" + k.split(separator: "/").last!] = v
            default: next[k] = .some("edit \(rng.next())")
            }
            let before = Dictionary(uniqueKeysWithValues: next.keys.compactMap { p in map.id(repo: repo, path: "/" + p).map { (p, $0) } })
            let r = s.build(next)
            _ = try await step(&map, s, root, r)
            let tree = try await flatten(s, r)
            #expect(map.count == tree.count)
            #expect(map.pathsAreUnique) // one id per (library, path): review finding 3
            for (p, e) in tree {
                let id = try #require(map.id(repo: repo, path: p))
                let rec = try #require(map.record(id))
                #expect(rec.entry.isDirectory == e.isDirectory)
                let parentPath = String(p[..<p.lastIndex(of: "/")!])
                #expect(rec.parent == map.id(repo: repo, path: parentPath))
            }
            for (p, id) in before where next[p] != nil && files[p] != nil { #expect(map.id(repo: repo, path: "/" + p) == id) }
            files = next; root = r
        }
    }
}
