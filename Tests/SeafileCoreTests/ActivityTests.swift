import Foundation
import Testing
@testable import SeafileCore

@Suite("ActivityModel")
struct ActivityTests {
    private func makeAccount(_ id: String = "a1", name: String = "Work") -> AccountConfig {
        AccountConfig(id: id, displayName: name, primaryURL: URL(string: "https://files.example.org")!, username: "pat", deviceName: "iPhone")
    }

    @Test("idle state with no accounts or transfers")
    func idleEmpty() {
        let model = ActivityModel.build(accounts: [], status: [:], uploadLines: [:], freeingSpace: [:])
        #expect(model.isIdle)
        #expect(model.activeCount == 0)
        #expect(!model.hasSyncHistory)
        #expect(model.accountSummaries.isEmpty)
        #expect(model.totalNeedsALook == 0)
    }

    @Test("aggregates uploads, downloads, freeing space, and open journal entries")
    func activeTransfersAndSummaries() {
        let account = makeAccount()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let repo = RepoID("6f1c2d3e-0000-4000-8000-000000000001")!
        var e1 = JournalEntry(kind: .createFile, itemID: ItemID(raw: "i1"), repo: repo, path: "/a.txt", now: now)
        e1.state = .pending
        var e2 = JournalEntry(kind: .move, itemID: ItemID(raw: "i2"), repo: repo, path: "/b.txt", now: now)
        e2.state = .sent; e2.attempts = 2
        var e3 = JournalEntry(kind: .delete, itemID: ItemID(raw: "i3"), repo: repo, path: "/c.txt", now: now)
        e3.state = .failed; e3.attempts = 3
        let journal = JournalSummary([e1, e2, e3])
        let snap = StatusSnapshot(
            accountID: account.id,
            state: .syncing,
            pendingUploads: 2,
            activeTransfers: 1,
            lastSync: now,
            pushConnected: true,
            needsALook: [NeedsALookItem(id: "n1", kind: .uploadFailed, library: "Docs", path: "/c.txt", date: now)],
            updated: now,
            journal: journal,
            downloads: DownloadProgress(files: 1, bytesLeft: 2048)
        )
        let model = ActivityModel.build(
            accounts: [account],
            status: [account.id: snap],
            uploadLines: [account.id: "Uploading 2 files, 12 MB left"],
            freeingSpace: [account.id: "Freeing up space… 1 of 3 libraries"]
        )

        #expect(!model.isIdle)
        #expect(model.hasSyncHistory)
        #expect(model.activeCount == 5)
        #expect(model.totalNeedsALook == 1)

        #expect(model.activeTransfers.contains { $0.kind == .freeingSpace && $0.title == "Freeing up space" })
        #expect(model.activeTransfers.contains { $0.kind == .upload && $0.detail == "Uploading 2 files, 12 MB left" })
        #expect(model.activeTransfers.contains { $0.kind == .download && $0.title == "Downloading" })
        #expect(model.activeTransfers.contains { $0.kind == .upload && $0.title == "Uploading file" && $0.detail == "Waiting" })
        #expect(model.activeTransfers.contains { $0.kind == .operation && $0.title == "Moving item" && $0.detail == "Attempt 2" })
        #expect(!model.activeTransfers.contains { $0.title == "Deleting item" })

        #expect(model.accountSummaries.count == 1)
        let summary = model.accountSummaries[0]
        #expect(summary.pushConnected)
        #expect(summary.pendingCount == 2)
        #expect(summary.needsALookCount == 1)
        #expect(summary.lastSync == now)
    }

    @Test("hides downloads while paused")
    func hidesDownloadsWhenPaused() {
        let account = makeAccount()
        let snap = StatusSnapshot(
            accountID: account.id,
            state: .paused,
            downloads: DownloadProgress(files: 1, bytesLeft: 2048)
        )
        let model = ActivityModel.build(accounts: [account], status: [account.id: snap], uploadLines: [:], freeingSpace: [:])
        #expect(model.activeTransfers.isEmpty)
        #expect(model.isIdle)
    }
}
