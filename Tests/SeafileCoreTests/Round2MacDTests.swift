import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Mac results on bdf1ae2, second batch (findings 251-255).
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Round2MacDScratchTests {
    typealias R = ReviewScratchTests

    /// Finding 251 (VERIFY 150): edited on the web and moved to the Trash here in the same second. The
    /// server refuses the delete and keeps the edit; the item is answered as it is on the server (its
    /// folder, the new version), not as an error that left it hidden in Finder's Trash.
    @Test func f251_refusedTrashComesBackWithTheServerVersion() async throws {
        try await R.withEngine("f251") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "F", isDirectory: true, stagedFile: nil, mtime: nil)
            let file = try await e.create(in: folder.id, name: "f150.txt", isDirectory: false, stagedFile: try R.stage(env, Data("v1".utf8)), mtime: nil)
            try await R.overwrite(env, "/F/f150.txt", Data("v2 web edit".utf8)) // not synced here yet
            let back = try await e.move(file.id, toParent: .trash, newName: file.filename)
            #expect(back.id == file.id && back.parent == folder.id && back.filename == "f150.txt")
            let server = try #require(try await env.other.fileID(env.repo, path: "/F/f150.txt"))
            #expect(back.contentVersion == Data(server.hex.utf8), "answered with the server's version")
            #expect(try await R.content(env, "/F/f150.txt") == Data("v2 web edit".utf8))
            #expect(try await e.children(of: .trash).isEmpty)
            #expect(try await e.children(of: folder.id).map(\.id) == [file.id])
            let row = try #require(try await e.needsALook().first { $0.kind == .deleteRefused })
            #expect(row.path == "/F/f150.txt" && row.itemID == file.id.raw && row.headline.contains("wasn't deleted"))
        }
    }

    /// Finding 252 (VERIFY 139, 153 on stock, 137): what the extension refuses before journaling (a new
    /// item at the top level; a folder or rename to an emoji name where the server can't store one) was
    /// silent: no row, the menu "Up to date". Now each is a row, the status says it can't upload, and the
    /// row goes when the item is accepted, deleted or marked resolved.
    @Test func f252_refusedHereIsShownAndCleared() async throws {
        try await R.withEngine("f252") { env in
            let e = env.engine
            await #expect(throws: EngineError.self) {
                _ = try await e.create(in: .root, name: "Loose.txt", isDirectory: false, stagedFile: nil, mtime: nil, template: "tmpl-root")
            }
            await #expect(throws: EngineError.self) { // the system's retry: still one row
                _ = try await e.create(in: .root, name: "Loose.txt", isDirectory: false, stagedFile: nil, mtime: nil, template: "tmpl-root")
            }
            var look = try await e.needsALook().filter { $0.kind == .refusedHere }
            #expect(look.count == 1 && look.first?.path == "/Loose.txt" && look.first?.itemID == "tmpl-root")
            #expect(look.first?.headline.contains("only libraries can be at the top level") == true)
            var snap = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
            #expect(snap.state == .error && snap.message == "Can't upload 1 item (only libraries can be at the top level)")
            #expect(DomainFormat.unsynced(pendingUploads: 0, needsALook: snap.needsALook) == 1)
            // deleted in Finder: the system names the create by its template
            _ = await e.dropCreate(template: "tmpl-root")
            #expect(try await e.needsALook().filter { $0.kind == .refusedHere }.isEmpty)

            let stockNames = !(try await ForkFeaturesScratchTests.info(env).supportsNonBMPNames)
            guard stockNames else { return } // the fork stores emoji names: nothing refused
            await #expect(throws: EngineError.self) {
                _ = try await e.create(in: env.lib, name: "\u{1F389} folder", isDirectory: true, stagedFile: nil, mtime: nil, template: "tmpl-emoji")
            }
            let made = try await e.create(in: env.lib, name: "plain.txt", isDirectory: false, stagedFile: try R.stage(env, Data("p".utf8)), mtime: nil)
            await #expect(throws: EngineError.self) { _ = try await e.move(made.id, toParent: env.lib, newName: "\u{1F38A}.txt") }
            look = try await e.needsALook().filter { $0.kind == .refusedHere }
            #expect(Set(look.map(\.path)) == ["/\u{1F389} folder", "/\u{1F38A}.txt"])
            #expect(look.allSatisfy { $0.headline.contains("doesn't accept emoji") })
            // the noun by kind (finding 265, VERIFY 165): the folder's row says folder names, the file's file names
            #expect(look.first { $0.path == "/\u{1F389} folder" }?.headline.contains("emoji in folder names") == true)
            #expect(look.first { $0.path == "/\u{1F38A}.txt" }?.headline.contains("emoji in file names") == true)
            snap = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
            #expect(snap.message == "Can't upload 2 items (the server doesn't accept a name)")
            // renamed without the emoji: that row goes; the other is marked resolved
            _ = try await e.create(in: env.lib, name: "party folder", isDirectory: true, stagedFile: nil, mtime: nil, template: "tmpl-emoji")
            _ = try await e.move(made.id, toParent: env.lib, newName: "renamed.txt")
            #expect(try await e.needsALook().filter { $0.kind == .refusedHere }.isEmpty)
            await #expect(throws: EngineError.self) { _ = try await e.move(made.id, toParent: env.lib, newName: "\u{1F38A}.txt") }
            let row = try #require(try await e.needsALook().first { $0.kind == .refusedHere })
            try await e.dismiss(row)
            #expect(try await e.needsALook().filter { $0.kind == .refusedHere }.isEmpty)
            snap = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
            #expect(snap.state == .upToDate)
        }
    }
}

@Suite struct Round2MacDUnitTests {
    /// Finding 253 (VERIFY 137 nit): 30 files copied read "Syncing 1 item": the count is what the
    /// system still holds when that is more.
    @Test func f253_syncingCountsTheSystemsPendingSet() {
        let s = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 1, activeTransfers: 1, lastSync: Date())
        #expect(s.shown(serverUnreachable: false, systemPending: 30).pendingUploads == 30)
        #expect(s.shown(serverUnreachable: false, systemPending: 0).pendingUploads == 1)
    }

    /// Finding 254 (VERIFY 141 nit): the poll wait is logged, publicly, each time it changes.
    @Test func f254_pollWaitIsLoggedWhenItChanges() async throws {
        final class Down: HTTPTransport, @unchecked Sendable {
            func send(_ r: HTTPRequest) async throws -> HTTPResponse { throw SeafileError.transport("simulated: server down") }
        }
        let t = Down()
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://a.example")!], transport: t), transport: t,
                              accountToken: "x", retry: fast)
        let w = ChangeWatcher(client: c, websockets: nil, pollInterval: .milliseconds(20))
        let lines = Mutex<[String]>([])
        await w.setPollLog { l in lines.withLock { $0.append(l) } }
        await w.setRepos([RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!])
        _ = await w.start()
        #expect(await LifecycleFixTests.waitFor { lines.withLock { $0.count } >= 3 })
        await w.stop()
        let got = lines.withLock { $0 }
        try #require(got.count >= 3)
        #expect(got[0].contains("(1 failed poll(s) in a row)") && got[1].contains("(2 failed") && got[2].contains("(3 failed"))
        #expect(got.allSatisfy { $0.hasPrefix("poll interval ") && $0.contains("; next poll ") })
        #expect(ChangeWatcher.pollLine(.seconds(120), push: false, failures: 2, now: Date(timeIntervalSince1970: 0))
                == "poll interval 120s (2 failed poll(s) in a row); next poll 1970-01-01T00:02:00Z")
    }
}
