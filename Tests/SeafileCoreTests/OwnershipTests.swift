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

    /// 269b and 269c, the Mac's sequence on f7f274f. The folder X is filled with the package's tree (B), and
    /// that build recorded the empty create A (docID 222334) as X's holder, in its format without a kind,
    /// from the kept path: the journal showed A's create only, as B's tree went in by a replay. Then:
    /// - A again (directory, com.apple.photos.library, contents none): a leftover now, not "kept" with X.
    /// - With no record at all, likewise (the journal is no witness).
    /// - The system binds X to A's empty item ("Lib133 3", dataless on the Mac): a delete of it, or a
    ///   Move to Trash, is held with a row and the server keeps every file; Mark as Resolved lets the
    ///   next delete through.
    @Test func f269b_anEmptyCreateNeverHoldsAFilledFolderAndItsDeleteIsHeld() async throws {
        try await R.withEngine("f269b") { env in
            let e = env.engine
            let name = "Lib133.photoslibrary", a = "__fp/fs/docID(222334)"
            let x = try await e.create(in: env.lib, name: name, isDirectory: true, stagedFile: nil, mtime: nil,
                                       template: "__fp/fs/fileID(654680092)", systemPackage: false)
            _ = try await e.sync(env.repo)
            let tree = ["database/Photos.sqlite": "db", "originals/0/IMG.png": "png"]
            let b = try await e.create(in: env.lib, name: name, isDirectory: true, stagedFile: try P.makeTree(env, tree), mtime: nil,
                                       template: "__fp/fs/docID(235992)", systemPackage: true)
            #expect(b.id == x.id)
            #expect(try await P.serverFiles(env, "/" + name) == tree)
            // the map knows the files below X, as on the Mac (the stuck rows cleared on them): nothing
            // else would refuse a delete of X
            _ = try await e.sync(env.repo)
            // what f7f274f left on the Mac: A recorded as X's holder, without a kind
            func seed(_ owners: [String: String]?) async throws {
                try await e.store.setMeta(SyncEngine.ownersKey, owners.map { String(decoding: try! JSONEncoder().encode($0), as: UTF8.self) })
            }
            try await seed([x.id.raw: a])
            #expect(await e.recordedOwner(of: x.id) == Owner(template: a, kind: .unknown))
            // (b) A again, contents none: never answered with X
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.create(in: env.lib, name: name, isDirectory: true, stagedFile: nil, mtime: nil, template: a, systemPackage: true)
            }
            #expect(try await e.needsALook().contains { $0.kind == .leftover && $0.itemID == a })
            // with no record, the same: a package without contents is not given a filled folder
            try await seed(nil)
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.create(in: env.lib, name: name, isDirectory: true, stagedFile: nil, mtime: nil,
                                       template: "__fp/fs/docID(236250)", systemPackage: true)
            }
            // (c) the system holds X for A's empty item: its delete and its Move to Trash are held
            try await seed([x.id.raw: a])
            await #expect(throws: EngineError.notAllowed(SyncEngine.heldPrefix + " the folder on the server has files")) {
                _ = try await e.delete(x.id, baseContentVersion: nil, recursive: true)
            }
            let back = try await e.move(x.id, toParent: .trash, newName: name)
            #expect(back.id == x.id && back.parent != .trash, "answered as it is, so Finder puts it back")
            #expect(try await P.serverFiles(env, "/" + name) == tree, "the server keeps every file")
            let row = try #require(try await e.needsALook().first { $0.kind == .deleteHeld })
            #expect(row.id == "h" + x.id.raw && row.path == "/" + name)
            #expect(row.headline.contains("wasn't deleted"))
            // Mark as Resolved: the person means it; the next delete goes through
            try await e.dismiss(row)
            #expect(try await e.needsALook().contains { $0.kind == .deleteHeld } == false)
            #expect(await e.recordedOwner(of: x.id)?.kind == .confirmed)
            #expect(try await e.delete(x.id, baseContentVersion: nil, recursive: true))
            _ = try await e.sync(env.repo)
            #expect(try await R.content(env, "/" + name + "/database/Photos.sqlite") == nil)
        }
    }

    /// 269b keeps a re-import of a plain folder working: a folder from before 269 (no record) with files,
    /// created again with no contents by a new template, is answered with its id, as before. It is
    /// "adopted" (given with nothing while it has files), so its delete is held (269c); a folder this
    /// build made is not.
    @Test func f269b_aPlainFolderReimportIsStillAnswered() async throws {
        try await R.withEngine("f269b2") { env in
            let e = env.engine
            let d = try await e.create(in: env.lib, name: "Docs", isDirectory: true, stagedFile: nil, mtime: nil, template: "__fp/fs/docID(1)")
            let f = env.dir.appendingPathComponent("a.txt"); try Data("a".utf8).write(to: f)
            _ = try await e.create(in: d.id, name: "a.txt", isDirectory: false, stagedFile: f.path, mtime: nil, template: "__fp/fs/docID(2)")
            #expect(await e.recordedOwner(of: d.id) == Owner(template: "__fp/fs/docID(1)", kind: .made))
            try await e.store.setMeta(SyncEngine.ownersKey, nil) // from before 269
            let again = try await e.create(in: env.lib, name: "Docs", isDirectory: true, stagedFile: nil, mtime: nil,
                                           template: "__fp/fs/docID(9)", systemPackage: false)
            #expect(again.id == d.id)
            #expect(await e.recordedOwner(of: d.id)?.kind == .adopted)
            await #expect(throws: EngineError.self) { _ = try await e.delete(d.id, baseContentVersion: nil, recursive: true) }
            #expect(try await R.content(env, "/Docs/a.txt") == Data("a".utf8))
        }
    }
}

/// The reason of a notAllowed in public logs is a fixed tag (269c: "notAllowed <private>" on the Mac).
@Suite struct ReasonTagTests {
    @Test func aReasonIsTaggedNeverCopied() {
        #expect(Redact.code(EngineError.notAllowed("Holiday Photos is read-only")) == "EngineError.notAllowed(read-only)")
        #expect(Redact.code(EngineError.notAllowed("already running")) == "EngineError.notAllowed(already running)")
        #expect(Redact.code(EngineError.notAllowed(SyncEngine.heldPrefix + " x")) == "EngineError.notAllowed(held delete)")
        #expect(Redact.code(EngineError.notAllowed(NameRules.emojiRefusal)) == "EngineError.notAllowed(name refused)")
        #expect(Redact.code(EngineError.notAllowed("Secret Name only")) == "EngineError.notAllowed(other)")
        #expect(Redact.code(EngineError.excludedFromSync) == "EngineError.excludedFromSync")
    }
}
