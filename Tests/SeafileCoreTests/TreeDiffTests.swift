import Foundation
import Testing
@testable import SeafileCore

@Suite struct TreeDiffTests {
    func diff(_ a: [String: String?], _ b: [String: String?]) async throws -> ([TreeChange], MemoryStore, ObjectID, ObjectID) {
        let s = MemoryStore()
        let r1 = s.build(a), r2 = s.build(b)
        return (try await TreeDiff(source: s).diff(old: r1, new: r2), s, r1, r2)
    }

    func summary(_ cs: [TreeChange]) -> [String] {
        cs.map {
            switch $0 {
            case .added(let p, _): "+\(p)"
            case .deleted(let p, _): "-\(p)"
            case .modified(let p, _, _): "~\(p)"
            case .renamed(let f, let t, _, _): "\(f)>\(t)"
            }
        }.sorted()
    }

    @Test func identicalTreesHaveNoChanges() async throws {
        let (c, _, _, _) = try await diff(["a/b.txt": "x"], ["a/b.txt": "x"])
        #expect(c.isEmpty)
    }

    @Test func initialEnumerationFromNothing() async throws {
        let s = MemoryStore()
        let r = s.build(["a/b.txt": "x", "c.txt": "y", "e": nil])
        let c = try await TreeDiff(source: s).diff(old: nil, new: r)
        #expect(summary(c) == ["+/a", "+/a/b.txt", "+/c.txt", "+/e"])
    }

    @Test func renameInPlace() async throws {
        let (c, _, _, _) = try await diff(["docs/a.txt": "hello"], ["docs/b.txt": "hello"])
        #expect(summary(c) == ["/docs/a.txt>/docs/b.txt"])
    }

    @Test func moveKeepsName() async throws {
        let (c, _, _, _) = try await diff(["x/a.txt": "1", "y/keep": "k"], ["y/a.txt": "1", "y/keep": "k"])
        #expect(summary(c) == ["-/x", "/x/a.txt>/y/a.txt"])
    }

    @Test func folderRenameCarriesSubtree() async throws {
        let (c, _, _, _) = try await diff(["Photos/2026/a.jpg": "A", "Photos/2026/b.jpg": "B"],
                                          ["Pictures/2026/a.jpg": "A", "Pictures/2026/b.jpg": "B"])
        #expect(summary(c) == ["/Photos>/Pictures"])
    }

    @Test func fileMovedOutOfDeletedFolder() async throws {
        let (c, _, _, _) = try await diff(["old/keep.txt": "K", "old/junk.txt": "J"], ["keep.txt": "K"])
        #expect(summary(c) == ["-/old", "/old/keep.txt>/keep.txt"])
    }

    @Test func modifyIsNotARename() async throws {
        let (c, _, _, _) = try await diff(["a.txt": "1"], ["a.txt": "2"])
        #expect(summary(c) == ["~/a.txt"])
    }

    @Test func emptyFilesAreNeverPairedAsRenames() async throws {
        // every empty file has the same id; pairing them would invent identity
        let (c, _, _, _) = try await diff(["a.txt": "", "b.txt": ""], ["c.txt": "", "d.txt": ""])
        #expect(summary(c) == ["+/c.txt", "+/d.txt", "-/a.txt", "-/b.txt"])
    }

    @Test func ambiguousDuplicatesStayAddDelete() async throws {
        // two identical files renamed to two new names in the same folder: no unique pairing
        let (c, _, _, _) = try await diff(["x/1.txt": "same", "x/2.txt": "same"], ["x/3.txt": "same", "x/4.txt": "same"])
        #expect(summary(c) == ["+/x/3.txt", "+/x/4.txt", "-/x/1.txt", "-/x/2.txt"])
    }

    @Test func duplicatesPairBySameName() async throws {
        // a/ and c/ hold identical content, so this is a folder rename
        var (c, _, _, _) = try await diff(["a/f.txt": "same", "b/f.txt": "same"], ["c/f.txt": "same", "b/f.txt": "same"])
        #expect(summary(c) == ["/a>/c"])
        // with something else in a/, the file moves and keeps its name; same-named copy in b/ is not touched
        (c, _, _, _) = try await diff(["a/f.txt": "same", "a/x": "x", "b/f.txt": "same"], ["c/f.txt": "same", "a/x": "x", "b/f.txt": "same"])
        #expect(summary(c) == ["+/c", "/a/f.txt>/c/f.txt"])
    }

    @Test func typeChangeIsDeleteAndAdd() async throws {
        let (c, _, _, _) = try await diff(["n": "file"], ["n/inner.txt": "x"])
        #expect(summary(c) == ["+/n", "+/n/inner.txt", "-/n"])
    }

    @Test func capturedServerChange() async throws {
        // Real objects from the scratch server: rename, move, edit, delete, add and a folder rename.
        let c1 = try Commit.parse(Fixtures.data("commits/\(Fixtures.commitID("c1").hex).json"))
        let c2 = try Commit.parse(Fixtures.data("commits/\(Fixtures.commitID("c2").hex).json"))
        let changes = try await TreeDiff(source: FixtureSource()).diff(old: c1.rootID, new: c2.rootID)
        let s = Set(summary(changes))
        #expect(s.contains("/hello.txt>/greeting.txt"))
        #expect(s.contains("/Photos/2026/a.bin>/Photos/a.bin"))
        #expect(s.contains("/Dups>/Duplicates"))
        #expect(s.contains("~/Caf\u{e9} notes.txt")) // the server stored the NFD upload name as NFC
        #expect(s.contains("-/empty.txt"))
        #expect(s.contains("+/new.txt"))
        #expect(!s.contains("+/Duplicates/same1.txt"))
        let tree1 = try await flatten(FixtureSource(), c1.rootID), tree2 = try await flatten(FixtureSource(), c2.rootID)
        #expect(apply(changes, to: tree1, newTree: tree2) == tree2)
    }

    /// Property: for random trees and random edits, applying the diff to the old tree gives the new tree.
    @Test(arguments: 0..<60)
    func randomEditsRoundTrip(seed: Int) async throws {
        var rng = SplitMix(seed: UInt64(seed) &* 0x9E37_79B9 &+ 1)
        var files: [String: String?] = [:]
        let dirs = ["", "a/", "a/b/", "c/", "c/d/e/", "Photos/2026/"]
        for i in 0..<Int(rng.next() % 25 + 1) {
            files[dirs[Int(rng.next() % UInt64(dirs.count))] + "f\(i).txt"] = .some(rng.next() % 4 == 0 ? "" : "content \(rng.next() % 6)")
        }
        var b = files
        for _ in 0..<Int(rng.next() % 8 + 1) {
            let keys = b.keys.sorted()
            guard !keys.isEmpty else { break }
            let k = keys[Int(rng.next() % UInt64(keys.count))]
            switch rng.next() % 6 {
            case 0: b[k] = nil                                              // delete
            case 1: b[k] = .some("edited \(rng.next())")                     // modify
            case 2: let v = b.removeValue(forKey: k)!; b[dirs[Int(rng.next() % UInt64(dirs.count))] + "m\(rng.next() % 99).txt"] = v // move
            case 3: b["new/\(rng.next() % 50).txt"] = .some("n")             // add
            case 4: // rename a folder prefix
                let moved = b.filter { $0.key.hasPrefix("a/") }
                for (mk, v) in moved { b[mk] = nil; b["z/" + mk.dropFirst(2)] = v }
            default: b["c/d/e"] = nil; for mk in b.keys where mk.hasPrefix("c/d/") { b[mk] = nil } // drop a subtree
            }
        }
        let s = MemoryStore()
        let r1 = s.build(files), r2 = s.build(b)
        let changes = try await TreeDiff(source: s).diff(old: r1, new: r2)
        let t1 = try await flatten(s, r1), t2 = try await flatten(s, r2)
        #expect(apply(changes, to: t1, newTree: t2) == t2)
        if r1 == r2 { #expect(changes.isEmpty) }
    }

    @Test func deletedSubtreeBudgetStillDeletesFolder() async throws {
        var a: [String: String?] = [:]
        for i in 0..<50 { a["big/\(i).txt"] = .some("x\(i)") }
        a["big/keep.txt"] = .some("keep")
        let s = MemoryStore()
        var opts = TreeDiffOptions(); opts.deletedSubtreeBudget = 5
        let c = try await TreeDiff(source: s, options: opts).diff(old: s.build(a), new: s.build(["keep.txt": "keep"]))
        // the move out of the big folder is past the budget, so it shows as add + folder delete (still correct)
        #expect(summary(c) == ["+/keep.txt", "-/big"])
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
