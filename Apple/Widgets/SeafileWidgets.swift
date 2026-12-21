import ActivityKit
import AppIntents
import Foundation
import ProviderShared
import SeafileCore
import SwiftUI
import WidgetKit

// MARK: - Sync Status Widget

struct SeafileStatusEntry: TimelineEntry {
    let date: Date
    let accountCount: Int
    let pendingCount: Int
    let needsALookCount: Int
    let isPaused: Bool
    let title: String
    let symbol: String
    let isHealthy: Bool
}

struct SeafileStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> SeafileStatusEntry {
        SeafileStatusEntry(
            date: .now,
            accountCount: 1,
            pendingCount: 0,
            needsALookCount: 0,
            isPaused: false,
            title: "Up to date",
            symbol: "checkmark.circle.fill",
            isHealthy: true
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (SeafileStatusEntry) -> Void) {
        completion(Self.readEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SeafileStatusEntry>) -> Void) {
        let entry = Self.readEntry()
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: .now) ?? .now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    static func readEntry() -> SeafileStatusEntry {
        let accounts = (try? AppGroup.accounts.loadIfPresent()) ?? []
        let paused = SyncPause(directory: AppGroup.container).isPaused
        var pending = 0
        var needs = 0
        var states: [StatusSnapshot.State?] = []
        var signedOut = 0
        for a in accounts {
            if let s = AppGroup.status(a.id).read() {
                pending += s.pendingUploads
                needs += s.needsALook.count
                states.append(s.state)
                if s.state == .signedOut { signedOut += 1 }
            }
        }
        let bar = MenuBarState.derive(
            accounts: accounts.count,
            signedOut: signedOut,
            needsALook: needs,
            states: states
        )
        let title: String = {
            if accounts.isEmpty { return "Not set up" }
            if paused { return "Paused" }
            return bar.title(needsALook: needs)
        }()
        let symbol: String = {
            if accounts.isEmpty { return "externaldrive" }
            if paused { return "pause.circle.fill" }
            return bar.panelSymbol
        }()
        return SeafileStatusEntry(
            date: .now,
            accountCount: accounts.count,
            pendingCount: pending,
            needsALookCount: needs,
            isPaused: paused,
            title: title,
            symbol: symbol,
            isHealthy: !paused && bar == .upToDate
        )
    }
}

struct SeafileStatusWidgetView: View {
    let entry: SeafileStatusEntry
    @Environment(\.widgetFamily) private var family

    private var tint: Color {
        if entry.accountCount == 0 { return .secondary }
        if entry.isPaused || entry.needsALookCount > 0 { return .orange }
        return entry.isHealthy ? .green : .accentColor
    }

    var body: some View {
        switch family {
        case .accessoryInline:
            Label(entry.title, systemImage: entry.symbol)
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: entry.symbol).font(.title3)
            }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("Seafile", systemImage: entry.symbol)
                    .font(.caption.weight(.semibold))
                Text(entry.title).font(.headline)
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: entry.symbol)
                        .font(.title2)
                        .foregroundStyle(tint)
                    Spacer()
                    Text("Seafile")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(entry.title)
                    .font(.headline)
                    .lineLimit(2)
                if entry.pendingCount > 0 {
                    Text("\(entry.pendingCount) pending")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if entry.accountCount > 0 {
                    Text(Wording.count(entry.accountCount, "account"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .containerBackground(for: .widget) {
                Color(.systemBackground)
            }
        }
    }
}

struct SeafileStatusWidget: Widget {
    let kind = "com.atxconsulting.seafile.status"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SeafileStatusProvider()) { entry in
            SeafileStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("Seafile Status")
        .description("Check sync status and pending items at a glance.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

// MARK: - Control Center Pause / Resume Toggle

struct ToggleSeafilePauseIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Pause Seafile Syncing"

    @Parameter(title: "Paused")
    var value: Bool

    func perform() async throws -> some IntentResult {
        try? SyncPause(directory: AppGroup.container).set(value)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

struct SeafilePauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.atxconsulting.seafile.pause-control") {
            ControlWidgetToggle(
                "Pause Syncing",
                isOn: SyncPause(directory: AppGroup.container).isPaused,
                action: ToggleSeafilePauseIntent()
            ) { isPaused in
                Label(isPaused ? "Paused" : "Syncing", systemImage: isPaused ? "pause.fill" : "arrow.triangle.2.circlepath")
            }
        }
        .displayName("Pause Seafile")
        .description("Pause or resume Seafile syncing from Control Center.")
    }
}

// MARK: - Live Activity / Dynamic Island

struct SeafileTransferLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SeafileTransferAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.title3)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title).font(.headline)
                    Text(context.state.detail).font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                        .tint(.blue)
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "externaldrive.connected.to.line.below")
                        .foregroundStyle(.teal)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.title).font(.headline).lineLimit(1)
                        Text(context.state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                        .tint(.teal)
                }
            } compactLeading: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.teal)
            } compactTrailing: {
                Text("\(context.state.activeCount)")
                    .font(.caption2.monospacedDigit())
            } minimal: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.teal)
            }
        }
    }
}

// MARK: - Bundle

@main
struct SeafileWidgetsBundle: WidgetBundle {
    var body: some Widget {
        SeafileStatusWidget()
        SeafilePauseControl()
        SeafileTransferLiveActivity()
    }
}
