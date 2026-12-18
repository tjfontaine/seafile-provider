import Foundation
import Testing
@testable import SeafileCore

@Suite struct HashAndZlibTests {
    @Test(arguments: [
        ("", "da39a3ee5e6b4b0d3255bfef95601890afd80709"),
        ("abc", "a9993e364706816aba3e25717850c26c9cd0d89d"),
        ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "84983e441c3bd26ebaae4aa1f95129e5e54670f1"),
    ])
    func sha1Vectors(input: String, hex: String) {
        #expect(SHA1.hexDigest(Data(input.utf8)) == hex)
    }

    @Test func sha1Million() {
        #expect(SHA1.hexDigest(Data(repeating: UInt8(ascii: "a"), count: 1_000_000)) == "34aa973cd4c4daa4f61eeb2bdbad27316534016f")
    }

    @Test func zlibRoundTrip() throws {
        let input = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) })
        #expect(try Zlib.inflate(Zlib.deflate(input)) == input)
        #expect(try Zlib.inflate(Zlib.deflate(Data())) == Data())
    }

    @Test func zlibRejectsTruncatedAndGarbage() throws {
        let z = try Zlib.deflate(Data(repeating: 1, count: 10_000))
        #expect(throws: ZlibError.self) { try Zlib.inflate(z.prefix(z.count / 2)) }
        #expect(throws: ZlibError.self) { try Zlib.inflate(Data("not zlib".utf8)) }
    }

    @Test func idValidation() {
        #expect(ObjectID(String(repeating: "a", count: 40)) != nil)
        #expect(ObjectID(String(repeating: "A", count: 40)) == nil)
        #expect(ObjectID("../../etc/passwd") == nil)
        #expect(ObjectID(String(repeating: "a", count: 39)) == nil)
        #expect(RepoID("2938542b-d8db-45da-bf47-12476c3a7c59") != nil)
        #expect(RepoID("2938542b-d8db-45da-bf47-12476c3a7c5") == nil)
        #expect(RepoID("2938542bxd8db-45da-bf47-12476c3a7c59") == nil)
    }
}

@Suite struct FixtureObjectTests {
    @Test func everyCapturedObjectParsesVerifiesAndRoundTrips() throws {
        let ids = try Fixtures.fsIDs()
        #expect(ids.count >= 10)
        for id in ids {
            let raw = try Fixtures.data("fs/\(id.hex)")
            let obj = try FSObject.parse(raw, verifying: id)
            // our canonical encoding reproduces the server's bytes exactly, so it hashes to the same id
            #expect(obj.canonicalJSON() == (try Zlib.inflate(raw)), "canonical JSON differs for \(id)")
            #expect(obj.computedID == id)
        }
    }

    @Test func tamperedObjectIsRejected() throws {
        let id = try Fixtures.fsIDs()[0]
        var json = try Zlib.inflate(Fixtures.data("fs/\(id.hex)"))
        json[json.count - 2] = UInt8(ascii: "2") // "version": 1 -> 2
        #expect(throws: FSObjectError.self) { try FSObject.parse(Zlib.deflate(json), verifying: id) }
    }

    @Test func commitsParse() throws {
        for label in ["c1", "c2"] {
            let id = try Fixtures.commitID(label)
            let c = try Commit.parse(Fixtures.data("commits/\(id.hex).json"))
            #expect(c.id == id)
            #expect(c.version == 1)
            #expect(!c.encrypted)
            #expect(c.parentID != nil)
            #expect(c.secondParentID == nil)
            #expect(c.repoName == "fixture-capture")
        }
    }

    @Test func packFSMatchesStoredObjects() throws {
        for label in ["c1", "c2"] {
            let objs = try PackFS.parse(Fixtures.data("pack-\(label).bin"))
            #expect(!objs.isEmpty)
            for (id, raw) in objs { #expect(raw == (try Fixtures.data("fs/\(id.hex)"))) }
        }
        #expect(throws: FSObjectError.self) { try PackFS.parse(Data("abc".utf8)) }
    }

    @Test func blockMapLayoutAndRanges() throws {
        let m = try Fixtures.manifest()
        let fid = ObjectID(m["big_file_id"] as! String)!
        guard case .file(let f) = try FSObject.parse(Fixtures.data("fs/\(fid.hex)"), verifying: fid) else {
            Issue.record("not a file"); return
        }
        let sizes = try JSONDecoder().decode([Int64].self, from: Fixtures.data("block-maps/\(fid.hex).json"))
        let l = try FileLayout(file: f, blockSizes: sizes)
        let mib: Int64 = 8 << 20
        #expect(l.size == m["big_file_size"] as! Int64)
        #expect(l.blockIDs.count == 3)
        #expect(l.blocks(covering: 0..<1) == 0..<1)
        #expect(l.blocks(covering: (mib - 1)..<(mib + 1)) == 0..<2)
        #expect(l.blocks(covering: mib..<(mib + 1)) == 1..<2)
        #expect(l.blocks(covering: (2 * mib)..<(l.size + 100)) == 2..<3)
        #expect(l.blocks(covering: l.size..<(l.size + 5)) == 0..<0)
        #expect(l.start(ofBlock: 2) == 2 * mib)
        #expect(throws: FileLayout.LayoutError.self) { try FileLayout(file: f, blockSizes: [1, 2, 3]) }
    }

    @Test func version0Objects() throws {
        // v0 cannot be created on a current server; built byte for byte from fs-mgr.c's packed structs.
        func be32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
        let blk = Array(repeating: UInt8(0xab), count: 20)
        var file = be32(1) + (0..<8).map { $0 == 7 ? UInt8(42) : 0 } + blk
        guard case .file(let f) = try FSObject.parse(Data(file), repoVersion: 0) else { Issue.record("file"); return }
        #expect(f.size == 42)
        #expect(f.blockIDs == [ObjectID(String(repeating: "ab", count: 20))!])
        let id = String(repeating: "c", count: 40)
        let dir = be32(3) + be32(Dirent.fileMode) + Array(id.utf8) + be32(5) + Array("a.txt".utf8)
            + be32(Dirent.directoryMode) + Array(id.utf8) + be32(3) + Array("sub".utf8)
        guard case .directory(let d) = try FSObject.parse(Data(dir), repoVersion: 0) else { Issue.record("dir"); return }
        #expect(d.entries.map(\.name) == ["a.txt", "sub"])
        #expect(d.entries[0].isRegularFile && d.entries[1].isDirectory)
        file.removeLast(3)
        #expect(throws: FSObjectError.self) { try FSObject.parse(Data(file), repoVersion: 0) }
        #expect(throws: FSObjectError.self) { try FSObject.parse(Data(dir.dropLast(2)), repoVersion: 0) }
    }

    @Test func jsonEscapingMatchesServer() {
        #expect(jsonString("a\"b\\c") == "\"a\\\"b\\\\c\"")
        #expect(jsonString("x<y>&z") == "\"x<y>&z\"")  // no HTML escaping
        #expect(jsonString("Café ✓") == "\"Café ✓\"")    // UTF-8 kept
        #expect(jsonString("a\nb\u{1}") == "\"a\\nb\\u0001\"")
    }

    @Test func seafileSortOrderIsDescendingBytes() {
        let names = ["a", "B", "b", "é", "Z"].map { Dirent(id: .empty, mode: Dirent.fileMode, mtime: 0, name: $0) }
        #expect(seafileSorted(names).map(\.name) == ["é", "b", "a", "Z", "B"])
    }
}
