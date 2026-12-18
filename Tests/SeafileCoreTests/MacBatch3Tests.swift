import Foundation
import Testing
@testable import SeafileCore

/// Findings 170 and 171: the Mac's results on 6da4958 (the scratch halves are in TrashScratchTests).
@Suite struct MacBatch3Tests {
    static let repo = MacBatch2Tests.repo
    static let fid = ObjectID("0123456789abcdef0123456789abcdef01234567")!
    static let other = ObjectID("89abcdef0123456789abcdef0123456789abcdef")!

    static func record(_ raw: String, _ path: String, dir: Bool, file: ObjectID? = nil) -> TrashRecord {
        TrashRecord(id: ItemID(raw: raw), repo: repo, path: path, isDirectory: dir, size: 1, mtime: 1, fileID: file)
    }
    static func dirent(_ name: String, dir: Bool, id: ObjectID = fid) -> Dirent {
        Dirent(id: id, mode: dir ? 0o40000 : 0o100644, mtime: 1, name: name, size: dir ? nil : 1)
    }

    /// Finding 170: an item a sync adds at a trashed item's path gets the trashed item's identifier (a
    /// file only when it is the same content); what is inside a restored folder gets the identifier the
    /// trash listed it under.
    @Test func f170_restoredItemKeepsItsIdentifier() {
        let file = Self.record("i:f", "/Docs/Smith, J (draft).txt", dir: false, file: Self.fid)
        let folder = Self.record("i:d", "/t81dir", dir: true)
        let restoring = [nfc(file.path): file, nfc(folder.path): folder]
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: false), restoring) == file.id)
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: false, id: Self.other), restoring) == nil) // someone else's new file
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: true), restoring) == nil)
        #expect(SyncEngine.reusedID("/t81dir", Self.dirent("t81dir", dir: true), restoring) == folder.id)
        #expect(SyncEngine.reusedID("/t81dir/sub/deep.txt", Self.dirent("deep.txt", dir: false), restoring)
                == TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt"))
        #expect(SyncEngine.reusedID("/t81dirx/a", Self.dirent("a", dir: false), restoring) == nil)
        #expect(SyncEngine.reusedID("/Other.txt", Self.dirent("Other.txt", dir: false), restoring) == nil)

        // the identity map takes the reused identifiers, and parents follow them
        var map = IdentityMap()
        let u = map.apply([.added(path: "/t81dir", entry: Self.dirent("t81dir", dir: true)),
                           .added(path: "/t81dir/sub", entry: Self.dirent("sub", dir: true)),
                           .added(path: "/t81dir/sub/deep.txt", entry: Self.dirent("deep.txt", dir: false))],
                          repo: Self.repo, reuse: { SyncEngine.reusedID($0, $1, restoring) })
        let sub = TrashChild.id(in: folder.id, path: "/t81dir/sub")
        #expect(Set(u.updated.map(\.id)) == [folder.id, sub, TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt")])
        #expect(map.record(sub)?.parent == folder.id)
        #expect(map.record(TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt"))?.parent == sub)

        // the trash enumerator reports what came back as updated, through the engine
        let enums = try? String(contentsOf: MacBatchTests.apple.appendingPathComponent("Extension/Enumerators.swift"), encoding: .utf8)
        #expect(enums?.contains("engine.trashChanges(since:") == true)
    }

    /// Finding 171: identifiers of what a trashed folder held are derived, not minted: the same after a
    /// restart, distinct per folder and path, NFC-insensitive.
    @Test func f171_trashChildIdentifiersAreStable() {
        let d = ItemID(raw: "i:d")
        let a = TrashChild.id(in: d, path: "/t81dir/sub/deep.txt")
        #expect(a == TrashChild.id(in: d, path: "/t81dir/sub/deep.txt"))
        #expect(a != TrashChild.id(in: ItemID(raw: "i:e"), path: "/t81dir/sub/deep.txt"))
        #expect(a != TrashChild.id(in: d, path: "/t81dir/sub"))
        #expect(TrashChild.id(in: d, path: "/Cafe\u{301}") == TrashChild.id(in: d, path: "/Caf\u{e9}"))
        #expect(a.raw.hasPrefix("i:t") && a.raw.count == 43)
    }
}
