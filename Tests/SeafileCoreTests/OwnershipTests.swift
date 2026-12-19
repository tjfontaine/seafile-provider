import Foundation
import Testing
@testable import SeafileCore

/// Finding 269 (Mac step 51 on 9867d28): after 268's re-import, two of the system's creates were answered
/// with the same folder's id:
/// - docID A, contents none;
/// - docID B, with the package's contents, which went into the folder.
/// The system gave the id to B's filled item and moved A's empty one aside ("Lib133 3"). A then came back
/// again and again, always answered with the id it no longer held. Now A is answered once and for all
/// (kept on this Mac, a Needs a look row), and its delete never reaches the server folder.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct OwnershipScratchTests {
    typealias R = ReviewScratchTests
    typealias P = PackageScratchTests

    @Test func f269_aLeftoverIsAnsweredOnceAndItsDeleteStaysLocal() async throws {
        try await R.withEngine("f269") { env in
            let e = env.engine
            // the broken build's item: a folder the system holds as a document
            let x = try await e.create(in: env.lib, name: "Lib133.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                       template: "__fp/fs/fileID(1)", systemPackage: false)
            _ = try await e.sync(env.repo)
            #expect(await e.noteStuckFolder(x.id))
            // the re-import: A (no contents) and B (the package's contents) both land on that folder
            let a = try await e.create(in: env.lib, name: "Lib133.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                       template: "__fp/fs/docID(222334)", systemPackage: true)
            #expect(a.id == x.id)
            let tree = ["database/Photos.sqlite": "db", "originals/0/IMG.png": "png"]
            let b = try await e.create(in: env.lib, name: "Lib133.photoslibrary", isDirectory: true, stagedFile: try P.makeTree(env, tree), mtime: nil,
                                       template: "__fp/fs/docID(235992)", systemPackage: true)
            #expect(b.id == x.id, "B holds the folder's id")
            #expect(try await P.serverFiles(env, "/Lib133.photoslibrary") == tree)
            // B is a package now, as the system handed it over; the stuck row is over
            #expect(await e.item(x.id)?.isPackage == true)
            #expect(try await e.needsALook().contains { $0.kind == .stuckFolder } == false)
            // A again: answered once and for all, never with the id B holds
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.create(in: env.lib, name: "Lib133.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                       template: "__fp/fs/docID(222334)", systemPackage: true)
            }
            let row = try #require(try await e.needsALook().first { $0.kind == .leftover })
            #expect(row.itemID == "__fp/fs/docID(222334)" && row.path == "/Lib133.photoslibrary")
            #expect(row.headline.contains("doesn't touch the server"))
            // B again (a replay with contents) still gets the folder
            let b2 = try await e.create(in: env.lib, name: "Lib133.photoslibrary", isDirectory: true, stagedFile: try P.makeTree(env, tree), mtime: nil,
                                        template: "__fp/fs/docID(235992)", systemPackage: true)
            #expect(b2.id == x.id)
            // the person deletes the leftover: local only, the server folder keeps its files
            #expect(await e.dropCreate(template: "__fp/fs/docID(222334)") == .none)
            #expect(try await P.serverFiles(env, "/Lib133.photoslibrary") == tree)
            #expect(try await e.needsALook().contains { $0.kind == .leftover } == false)
        }
    }
}
