import Foundation
import Testing
@testable import SeafileCore

/// Finding 257 (Mac VERIFY 133 rerun on 3ac571f, P0): a Finder copy of packages gave three shapes:
/// - a local "<name> 2" duplicate holding the content, which never uploaded;
/// - an empty package that did upload;
/// - an inner folder of a .band ("Alternatives/") beside the package, local only.
/// The engine listed a package's interior as separate items under the package, which the system keeps
/// as one document, and a repeated create or a fetch could settle a package on an empty server folder.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct PackageInteriorScratchTests {
    typealias R = ReviewScratchTests
    typealias P = PackageScratchTests

    static func inside(_ i: ProviderItem, _ pkg: String) -> Bool { i.path.hasPrefix(pkg + "/") }

    /// Nothing inside a package is ever shown to the system as its own item: not in its children, the
    /// working set or the changes. A change inside reports the package, whose version moved.
    @Test func f257_interiorIsNeverListed() async throws {
        try await R.withEngine("f257-list") { env in
            let e = env.engine
            let anchor = try await e.currentAnchor()
            let tree = ["Alternatives/000/ProjectData": "pd", "Alternatives/000/MetaData.plist": "md", "Output/x.wav": "w"]
            let made = try await e.create(in: env.lib, name: "Song.band", isDirectory: true, stagedFile: try P.makeTree(env, tree), mtime: nil, template: "tmpl-band")
            _ = try await e.sync(env.repo)
            #expect(try await e.children(of: made.id).isEmpty)
            let ws = try await e.workingSetPage(after: "", limit: 1000).items
            #expect(!ws.contains { Self.inside($0, "/Song.band") }, "\(ws.map(\.path))")
            #expect(ws.contains { $0.id == made.id })
            guard case .changes(let up, _, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(!up.contains { Self.inside($0, "/Song.band") }, "\(up.map(\.path))")
            #expect(!(try await e.children(of: env.lib)).contains { $0.filename == "Alternatives" })

            // edited inside on the web: the package is reported, with a new version, and nothing inside
            let before = try #require(await e.item(made.id)).contentVersion
            let a2 = try await e.currentAnchor()
            try await R.overwrite(env, "/Song.band/Alternatives/000/MetaData.plist", Data("md2".utf8))
            _ = try await e.sync(env.repo)
            guard case .changes(let up2, let del2, _, _) = try await e.changes(after: a2) else { Issue.record("expired"); return }
            #expect(!up2.contains { Self.inside($0, "/Song.band") } && !del2.contains { id in up2.contains { $0.id == id } })
            let pkg = try #require(up2.first { $0.id == made.id }, "the package is reported")
            #expect(pkg.contentVersion != before)
            #expect(await e.allItems().allSatisfy { !Self.inside($0, "/Song.band") })
        }
    }

    /// A delete the system sends for an id inside a package (one an earlier build listed) is not done on
    /// the server: the package keeps its file.
    @Test func f257_deleteInsideAPackageIsNotSent() async throws {
        try await R.withEngine("f257-del") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "Note.rtfd", isDirectory: true, stagedFile: try P.makeTree(env, ["TXT.rtf": "t"]), mtime: nil)
            _ = try await e.sync(env.repo)
            let inner = try #require(await e.map.id(repo: env.repo, path: "/Note.rtfd/TXT.rtf"))
            _ = try await e.delete(inner, baseContentVersion: nil)
            #expect(try await R.content(env, "/Note.rtfd/TXT.rtf") == Data("t".utf8))
            #expect(await e.item(made.id) != nil)
        }
    }

    /// A repeated create (same template) that brings the package's contents onto the empty folder an
    /// earlier call made sends the tree into it; it is never "the existing item kept" with nothing in it.
    @Test func f257_repeatedCreateWithContentsFillsThePackage() async throws {
        try await R.withEngine("f257-replay") { env in
            let e = env.engine
            let first = try await e.create(in: env.lib, name: "Lib.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil, template: "tmpl-lib")
            let tree = ["database/Photos.sqlite": "db", "originals/0/IMG.png": "png"]
            let again = try await e.create(in: env.lib, name: "Lib.photoslibrary", isDirectory: true, stagedFile: try P.makeTree(env, tree), mtime: nil, template: "tmpl-lib")
            #expect(again.id == first.id)
            #expect(try await P.serverFiles(env, "/Lib.photoslibrary") == tree)
        }
    }

    /// A package whose server folder is empty is never handed to the system as its contents: that
    /// replaced a full local package with nothing.
    @Test func f257_emptyServerPackageIsNotFetched() async throws {
        try await R.withEngine("f257-fetch") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "Empty.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil)
            let out = env.dir.appendingPathComponent("fetched-\(UUID().uuidString)")
            await #expect(throws: (any Error).self) { _ = try await e.fetchPackage(made.id, to: out) }
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }
    }
}

/// Finding 257, (c): while a create was in flight at a folder's path, a sync that saw what the create
/// had already put under it gave each of those a parent it could find. The folder itself was held, so the
/// fallback was the library: Song.band/Alternatives showed at the library's top level. What is under a
/// held path is held with it, and added under the folder when the create finishes.
@Suite struct HeldSubtreeTests {
    static let repo = RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!
    static func dirent(_ name: String, dir: Bool) -> Dirent {
        Dirent(id: ObjectID(String(repeating: dir ? "d" : "f", count: 40))!, mode: dir ? 0o40000 : 0o100644, mtime: 1, name: name)
    }

    @Test func f257_childOfAHeldFolderNeverLandsAtTheTop() throws {
        var map = IdentityMap()
        let pkg = ItemID.mint()
        map.reserve(pkg, repo: Self.repo, path: "/Song.band")
        _ = map.apply([.added(path: "/Song.band", entry: Self.dirent("Song.band", dir: true)),
                       .added(path: "/Song.band/Alternatives", entry: Self.dirent("Alternatives", dir: true)),
                       .added(path: "/Song.band/Alternatives/000", entry: Self.dirent("000", dir: true))], repo: Self.repo)
        #expect(map.children(of: .library(Self.repo)).isEmpty, "nothing at the library's top level")
        #expect(map.id(repo: Self.repo, path: "/Song.band/Alternatives") == nil)
        // the create finishes: its folder, then what is under it, under their own parents
        map.adopt(pkg, repo: Self.repo, path: "/Song.band", entry: Self.dirent("Song.band", dir: true))
        map.release(repo: Self.repo, path: "/Song.band")
        let alt = try #require(map.id(repo: Self.repo, path: "/Song.band/Alternatives"))
        #expect(map.record(alt)?.parent == pkg)
        let zero = try #require(map.id(repo: Self.repo, path: "/Song.band/Alternatives/000"))
        #expect(map.record(zero)?.parent == alt)
        #expect(map.children(of: .library(Self.repo)).map(\.id) == [pkg])
        #expect(map.pathsAreUnique)
    }
}
