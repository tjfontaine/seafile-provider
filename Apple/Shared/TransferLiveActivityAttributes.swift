#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

public struct SeafileTransferAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var title: String
        public var detail: String
        public var progress: Double
        public var activeCount: Int

        public init(title: String, detail: String, progress: Double, activeCount: Int) {
            self.title = title
            self.detail = detail
            self.progress = progress
            self.activeCount = activeCount
        }
    }

    public var accountName: String

    public init(accountName: String) {
        self.accountName = accountName
    }
}

@MainActor
public enum SeafileTransferActivity {
    /// Updates or starts the Dynamic Island / Lock Screen Live Activity when transfers are active,
    /// and ends it cleanly once all transfers finish.
    public static func sync(
        accountName: String,
        activeCount: Int,
        title: String,
        detail: String,
        progress: Double
    ) {
        guard activeCount > 0 else {
            let ids = Activity<SeafileTransferAttributes>.activities.map(\.id)
            guard !ids.isEmpty else { return }
            Task.detached {
                for activity in Activity<SeafileTransferAttributes>.activities where ids.contains(activity.id) {
                    await activity.end(nil, dismissalPolicy: .default)
                }
            }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = SeafileTransferAttributes.ContentState(
            title: title,
            detail: detail,
            progress: min(1.0, max(0.0, progress)),
            activeCount: activeCount
        )
        if let currentID = Activity<SeafileTransferAttributes>.activities.first?.id {
            Task.detached {
                if let current = Activity<SeafileTransferAttributes>.activities.first(where: { $0.id == currentID }) {
                    await current.update(ActivityContent(state: state, staleDate: .now.addingTimeInterval(30)))
                }
            }
        } else {
            _ = try? Activity.request(
                attributes: SeafileTransferAttributes(accountName: accountName),
                content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(30)),
                pushType: nil
            )
        }
    }
}
#endif
