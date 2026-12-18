import Foundation
import Testing
@testable import SeafileCore

/// Finding 151: Finder's Trash backed by the library trash, end to end against the scratch Seafile.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct TrashScratchTests {
    typealias Env = EngineScratchTests.Env

    /// Move to Trash, Put Back: the same content at the same path, under the same identifier; the server
    /// trash had it in between, and Finder's Trash listed it, also from a new engine (a restart).
    @Test func trashAndPutBackRestoresTheSameFile() async throws {
        try await EngineScratchTests.withEngine("trash") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "Docs", isDirectory: true, stagedFile: nil, mtime: nil)
            let body = Data("keep me\n".utf8)
            let file = try await e.create(in: folder.id, name: "Notes.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, body), mtime: nil)
            let anchor = try await e.currentAnchor()

            let trashed = try await e.move(file.id, toParent: .trash, newName: file.filename)
            #expect(trashed.id == file.id && trashed.parent == .trash && trashed.filename == "Notes.txt")
            #expect(trashed.capabilities.contains(.reparent) && trashed.capabilities.contains(.delete))
            #expect(try await env.client.dirent(env.repo, path: "/Docs/Notes.txt") == nil)
            #expect(try await env.client.trash(env.repo, path: "/Docs").contains { $0.name == "Notes.txt" })
            #expect(try await e.children(of: .trash).map(\.id) == [file.id])
            // the working set reports it moved into the trash, not deleted
            guard case .changes(let up, let del, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(up.contains { $0.id == file.id && $0.parent == .trash })
            #expect(!del.contains(file.id))
            // readable while in the trash (Quick Look)
            #expect(try await EngineScratchTests.fetch(env, file.id) == body)

            // a restart: a new engine on the same store still lists it
            let again = try await SyncEngine(client: env.client, store: e.store, deviceName: "Test Mac")
            _ = try await again.refreshLibraries()
            #expect(await again.trashedItems().map(\.id) == [file.id])

            let back = try await again.move(file.id, toParent: folder.id, newName: "Notes.txt")
            #expect(back.id == file.id && back.parent == folder.id && back.path == "/Docs/Notes.txt")
            #expect(try await env.client.dirent(env.repo, path: "/Docs/Notes.txt") != nil)
            #expect(await again.trashedItems().isEmpty)
            let u = env.dir.appendingPathComponent("back")
            _ = try await again.fetchContents(file.id, to: u)
            #expect(try Data(contentsOf: u) == body)
        }
    }

    /// Deleting from Finder's Trash forgets our record only: the server's trash still has the item.
    @Test func deletingFromTheTrashLeavesTheServerTrash() async throws {
        try await EngineScratchTests.withEngine("trash-forget") { env in
            let e = env.engine
            let file = try await e.create(in: env.lib, name: "Old.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, Data("old\n".utf8)), mtime: nil)
            _ = try await e.move(file.id, toParent: .trash, newName: file.filename)
            let anchor = try await e.currentAnchor()
            #expect(try await e.delete(file.id, baseContentVersion: nil))
            #expect(await e.trashedItems().isEmpty)
            #expect(await e.item(file.id) == nil)
            guard case .changes(_, let del, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(del.contains(file.id))
            #expect(try await env.client.trash(env.repo).contains { $0.name == "Old.txt" })
            #expect(try await env.client.dirent(env.repo, path: "/Old.txt") == nil)
        }
    }

    /// A folder comes back whole; Put Back onto a name in use again is refused (the server's restore would
    /// overwrite the newer item), and the trashed item stays in the trash.
    @Test func folderPutBackAndNameInUse() async throws {
        try await EngineScratchTests.withEngine("trash-dir") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "Project", isDirectory: true, stagedFile: nil, mtime: nil)
            _ = try await e.create(in: folder.id, name: "a.txt", isDirectory: false,
                                   stagedFile: try EngineScratchTests.stage(env, Data("a\n".utf8)), mtime: nil)
            _ = try await e.move(folder.id, toParent: .trash, newName: "Project")
            #expect(try await e.children(of: folder.id).isEmpty)
            let back = try await e.move(folder.id, toParent: env.lib, newName: "Project")
            #expect(back.id == folder.id && back.kind == .folder)
            _ = try await e.sync(env.repo)
            #expect(try await e.children(of: folder.id).map(\.filename) == ["a.txt"])

            let file = try await e.create(in: env.lib, name: "Taken.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, Data("first\n".utf8)), mtime: nil)
            _ = try await e.move(file.id, toParent: .trash, newName: "Taken.txt")
            let newer = Data("newer, keep\n".utf8)
            _ = try await e.create(in: env.lib, name: "Taken.txt", isDirectory: false, stagedFile: try EngineScratchTests.stage(env, newer), mtime: nil)
            await #expect(throws: EngineError.nameTaken) { _ = try await e.move(file.id, toParent: env.lib, newName: "Taken.txt") }
            #expect(await e.isTrashed(file.id))
            // the newer file is untouched
            let cur = try #require(try await e.children(of: env.lib).first { $0.filename == "Taken.txt" })
            #expect(try await EngineScratchTests.fetch(env, cur.id) == newer)
        }
    }
}

/// Findings 160 and 162b against the scratch server.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct MacBatch2ScratchTests {
    /// Finding 160: a full re-enumeration of the working set (after a rescan or re-import) still carries
    /// what is in Finder's Trash; before, it left them out and the system forgot them.
    @Test func f160_workingSetCarriesTheTrash() async throws {
        try await EngineScratchTests.withEngine("trash-ws") { env in
            let e = env.engine
            let file = try await e.create(in: env.lib, name: "t81a.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, Data("a\n".utf8)), mtime: nil)
            _ = try await e.move(file.id, toParent: .trash, newName: file.filename)
            var all: [ProviderItem] = [], cursor = ""
            while true {
                let (items, next) = try await e.workingSetPage(after: cursor, limit: 2)
                all += items
                guard let next else { break }
                cursor = next
            }
            #expect(all.contains { $0.id == file.id && $0.parent == .trash })
            #expect(all.filter { $0.id == file.id }.count == 1)
        }
    }

    /// Finding 162b: when the server itself made the conflict copy, the open record for the original
    /// gets it as its copy, so Needs a Look says where our edit went.
    @Test func f162b_serverMadeCopyBecomesYourVersion() async throws {
        try await EngineScratchTests.withEngine("sfconflict") { env in
            let e = env.engine
            let file = try await e.create(in: env.lib, name: "nconf4.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, Data("v1\n".utf8)), mtime: nil)
            try await e.store.addConflict(ConflictRecord(itemID: file.id, repo: env.repo, path: "/nconf4.txt", copyPath: nil, reason: .editedOnBoth))
            let copy = "nconf4 (SFConflict scratch-admin 2026-Dec-18-13-52-39).txt"
            _ = try await env.client.upload(env.repo, parentDir: "/", name: copy, source: DataSource(Data("mine\n".utf8)), precondition: .mustNotExist)
            _ = try await e.sync(env.repo)
            let look = try #require(try await e.needsALook().first { $0.path == "/nconf4.txt" })
            #expect(look.copyPath == "/" + copy)
            #expect(look.detailLine == "Your version: “\(copy)”")
            #expect(try await e.needsALook().filter { $0.path == "/nconf4.txt" }.count == 1)
        }
    }
}
