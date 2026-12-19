import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 268 (Mac results on 286f1da): folders an earlier build answered as packages did not heal. The
/// system kept asking for their contents (refused: a folder), held them in its pending set ("Syncing 2
/// items" for good) and never offered the "<name> 2" copies with the files. Nothing said so. Now each is a
/// Needs a look row, the status says it can't upload, and Try Again asks the system to re-import the
/// folder's parent, which re-offers the copy beside it. Nothing is moved, merged or deleted.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct StuckFolderScratchTests {
    typealias R = ReviewScratchTests

    @Test func f268_aStuckFolderIsShownAndCanBeReoffered() async throws {
        try await R.withEngine("f268") { env in
            let e = env.engine
            let lib = try await e.create(in: env.lib, name: "Lib.photoslibrary", isDirectory: true, stagedFile: nil, mtime: nil,
                                         template: "__fp/fs/fileID(7)", systemPackage: false)
            _ = try await e.sync(env.repo)
            // the system asks for the folder's contents: an item it still holds as a document
            #expect(await e.noteStuckFolder(lib.id))
            #expect(await e.noteStuckFolder(lib.id) == false, "noted once")
            #expect(await e.noteStuckFolder(ItemID(raw: "i:00000000-0000-0000-0000-000000000000")) == false, "an item we don't have")
            let rows = try await e.needsALook().filter { $0.kind == .stuckFolder }
            let row = try #require(rows.first)
            #expect(rows.count == 1 && row.path == "/Lib.photoslibrary" && row.itemID == lib.id.raw)
            #expect(row.headline.contains("“Lib 2.photoslibrary”") && row.headline.contains("Try Again"))
            #expect(row.actions == [.retry, .revealInFinder, .markResolved])
            // never "Up to date" or "Syncing" for good beside it
            let snap = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: Date(), active: 0)
            #expect(snap.state == .error && snap.message == "Can't upload 1 item (see Needs a look)", "\(snap.state) \(snap.message ?? "-")")
            #expect(DomainFormat.unsynced(pendingUploads: 0, needsALook: snap.needsALook) == 1)
            // Try Again: the system is asked to re-import the folder's parent
            let asked = Mutex<[ItemID]>([])
            await e.setReimportBelow { id in asked.withLock { $0.append(id) } }
            _ = await e.apply([.retry(needsALookID: row.id)])
            #expect(asked.withLock { $0 } == [env.lib])
            #expect(try await e.needsALook().contains { $0.kind == .stuckFolder }, "kept until marked resolved")
            // Mark as Resolved: gone, also after a restart
            _ = await e.apply([.dismiss(needsALookID: row.id)])
            #expect(try await e.needsALook().contains { $0.kind == .stuckFolder } == false)
            let e2 = try await SyncEngine(client: env.client, store: try StateStore(path: env.dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
            _ = try await e2.refreshLibraries()
            #expect(try await e2.needsALook().contains { $0.kind == .stuckFolder } == false)
            await e2.shutdown()
        }
    }
}
