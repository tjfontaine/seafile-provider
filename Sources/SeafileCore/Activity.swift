import Foundation

/// Pure view model for the in-app Activity & Transfers view, aggregated from status snapshots,
/// app-managed upload lines, and active Free Up Space operations.
public struct ActivityModel: Sendable, Equatable {
    public struct ActiveTransfer: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable, Equatable { case upload, download, freeingSpace, operation }
        public let id: String
        public let accountID: String
        public let accountName: String
        public let title: String
        public let detail: String
        public let kind: Kind
        public let updated: Date?

        public init(id: String, accountID: String, accountName: String, title: String, detail: String, kind: Kind, updated: Date? = nil) {
            self.id = id
            self.accountID = accountID
            self.accountName = accountName
            self.title = title
            self.detail = detail
            self.kind = kind
            self.updated = updated
        }
    }

    public struct AccountSyncSummary: Sendable, Equatable, Identifiable {
        public var id: String { accountID }
        public let accountID: String
        public let accountName: String
        public let state: StatusSnapshot.State?
        public let lastSync: Date?
        public let pushConnected: Bool
        public let pendingCount: Int
        public let needsALookCount: Int

        public init(accountID: String, accountName: String, state: StatusSnapshot.State?, lastSync: Date?, pushConnected: Bool, pendingCount: Int, needsALookCount: Int) {
            self.accountID = accountID
            self.accountName = accountName
            self.state = state
            self.lastSync = lastSync
            self.pushConnected = pushConnected
            self.pendingCount = pendingCount
            self.needsALookCount = needsALookCount
        }
    }

    public let activeTransfers: [ActiveTransfer]
    public let accountSummaries: [AccountSyncSummary]
    public let totalNeedsALook: Int

    public var activeCount: Int { activeTransfers.count }
    public var isIdle: Bool { activeTransfers.isEmpty }
    public var hasSyncHistory: Bool { accountSummaries.contains { $0.lastSync != nil } }

    public static func build(
        accounts: [AccountConfig],
        status: [String: StatusSnapshot],
        uploadLines: [String: String],
        freeingSpace: [String: String]
    ) -> ActivityModel {
        var transfers: [ActiveTransfer] = []
        var summaries: [AccountSyncSummary] = []
        var totalNeedsALook = 0

        for account in accounts {
            let snap = status[account.id]
            if let freeLine = freeingSpace[account.id], !freeLine.isEmpty {
                transfers.append(ActiveTransfer(
                    id: "free-\(account.id)",
                    accountID: account.id,
                    accountName: account.displayName,
                    title: "Freeing up space",
                    detail: freeLine,
                    kind: .freeingSpace
                ))
            }
            if let uploadLine = uploadLines[account.id], !uploadLine.isEmpty {
                transfers.append(ActiveTransfer(
                    id: "upload-\(account.id)",
                    accountID: account.id,
                    accountName: account.displayName,
                    title: "Uploading",
                    detail: uploadLine,
                    kind: .upload,
                    updated: snap?.updated
                ))
            }
            if let snap, snap.state != .paused, let dlLine = snap.downloads?.line, !dlLine.isEmpty {
                transfers.append(ActiveTransfer(
                    id: "download-\(account.id)",
                    accountID: account.id,
                    accountName: account.displayName,
                    title: "Downloading",
                    detail: dlLine,
                    kind: .download,
                    updated: snap.updated
                ))
            }
            if let entries = snap?.journal?.entries {
                for (index, entry) in entries.enumerated() where entry.state == "pending" || entry.state == "sent" {
                    let (title, kind) = describeJournalKind(entry.kind)
                    let detail = entry.attempts > 1 ? "Attempt \(entry.attempts)" : (entry.state == "sent" ? "In flight" : "Waiting")
                    transfers.append(ActiveTransfer(
                        id: "journal-\(account.id)-\(index)-\(entry.kind)",
                        accountID: account.id,
                        accountName: account.displayName,
                        title: title,
                        detail: detail,
                        kind: kind,
                        updated: entry.updated
                    ))
                }
            }
            let needs = snap?.needsALook.count ?? 0
            totalNeedsALook += needs
            summaries.append(AccountSyncSummary(
                accountID: account.id,
                accountName: account.displayName,
                state: snap?.state,
                lastSync: snap?.lastSync,
                pushConnected: snap?.pushConnected ?? false,
                pendingCount: snap?.pendingUploads ?? 0,
                needsALookCount: needs
            ))
        }

        return ActivityModel(activeTransfers: transfers, accountSummaries: summaries, totalNeedsALook: totalNeedsALook)
    }

    private static func describeJournalKind(_ kind: String) -> (String, ActiveTransfer.Kind) {
        switch kind {
        case "createFile", "modify", "modifyPackage": ("Uploading file", .upload)
        case "createDirectory": ("Creating folder", .operation)
        case "move", "moveAcross": ("Moving item", .operation)
        case "delete": ("Deleting item", .operation)
        default: ("Syncing change", .operation)
        }
    }
}
