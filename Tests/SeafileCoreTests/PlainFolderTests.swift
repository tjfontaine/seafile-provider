import Foundation
import Testing
@testable import SeafileCore

/// Finding 259 (Mac VERIFY 167 on 37989e7, P0): macOS created a .photoslibrary as a plain folder
/// ("type public.folder contents none", a fileID template) and would send its children as creates.
/// We answered with an item typed as a package (by its name), hid its children, and the system made a
/// local-only "<name> 2" with the content beside an empty item. What the system creates as a folder is a
/// folder end to end: answered and listed as one, its children accepted and shown.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct PlainFolderScratchTests {
    typealias R = ReviewScratchTests

    @Test func f259_aFolderTheSystemMadeStaysAFolder() async throws {
        try await R.withEngine("f259") { env in
            let e = env.engine
            let lib = try await e.create(in: env.lib, name: "Lib.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                         template: "__fp/fs/fileID(1)", systemPackage: false)
            #expect(!lib.isPackage, "answered as the folder the system made")
            // the repeat the system sends is answered the same way
            let again = try await e.create(in: env.lib, name: "Lib.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                           template: "__fp/fs/fileID(1)", systemPackage: false)
            #expect(again.id == lib.id && !again.isPackage)
            // its children come as creates, and are kept and shown
            let db = try await e.create(in: lib.id, name: "database", isDirectory: true, stagedFile: nil, mtime: nil, systemPackage: false)
            let f = try await e.create(in: db.id, name: "Photos.sqlite", isDirectory: false, stagedFile: try R.stage(env, Data("db".utf8)), mtime: nil)
            _ = try await e.sync(env.repo)
            #expect(try await e.children(of: lib.id).map(\.id) == [db.id])
            #expect(try await e.children(of: db.id).map(\.id) == [f.id])
            #expect(await e.item(f.id) != nil)
            #expect(try await e.workingSetPage(after: "", limit: 1000).items.contains { $0.id == f.id })
            #expect(await e.item(lib.id)?.isPackage == false)
            // and after a restart (the choice is kept)
            let e2 = try await SyncEngine(client: env.client, store: try StateStore(path: env.dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
            _ = try await e2.refreshLibraries()
            _ = try await e2.sync(env.repo)
            #expect(await e2.item(lib.id)?.isPackage == false)
            #expect(try await e2.children(of: lib.id).map(\.id) == [db.id])
        }
    }

    /// A package the system hands over as one (contents given) is still a package; and a server folder
    /// with a package's name that this Mac never created follows the name.
    @Test func f259_packagesStayPackages() async throws {
        try await R.withEngine("f259-pkg") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "Note.rtfd", isDirectory: true,
                                          stagedFile: try PackageScratchTests.makeTree(env, ["TXT.rtf": "t"]), mtime: nil, systemPackage: true)
            #expect(made.isPackage)
            try await env.other.makeDirectory(env.repo, path: "/Other.rtfd")
            _ = try await R.put(env, "/Other.rtfd", "TXT.rtf", Data("o".utf8))
            _ = try await e.sync(env.repo)
            let other = try #require(try await e.children(of: env.lib).first { $0.filename == "Other.rtfd" })
            #expect(other.isPackage)
            #expect(try await e.children(of: other.id).isEmpty)
        }
    }
}
