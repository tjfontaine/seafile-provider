import AppIntents
import Foundation
import ProviderShared
import SeafileCore

struct SyncSeafileIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Seafile Now"
    static let description = IntentDescription("Signals all configured Seafile accounts to check for changes.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let accounts = (try? AppGroup.accounts.loadIfPresent()) ?? []
        guard !accounts.isEmpty else {
            return .result(dialog: "No Seafile accounts are set up yet.")
        }
        for a in accounts {
            await DomainController.signal(a)
        }
        return .result(dialog: "Started syncing \(Wording.count(accounts.count, "Seafile account")).")
    }
}

struct SetSeafilePausedIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause or Resume Seafile Syncing"
    static let description = IntentDescription("Pauses or resumes syncing for all Seafile accounts.")

    @Parameter(title: "Paused")
    var paused: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Set Seafile syncing paused to \(\.$paused)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try SyncPause(directory: AppGroup.container).set(paused)
        let accounts = (try? AppGroup.accounts.loadIfPresent()) ?? []
        for a in accounts {
            await DomainController.signal(a)
        }
        return .result(dialog: paused ? "Seafile syncing paused." : "Seafile syncing resumed.")
    }
}

struct OpenSeafileInFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Seafile in Files"
    static let description = IntentDescription("Opens the Files app to browse your Seafile libraries.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            PlatformOpen.filesApp()
        }
        return .result()
    }
}

struct SeafileShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncSeafileIntent(),
            phrases: [
                "Sync \(.applicationName) now",
                "Refresh \(.applicationName)"
            ],
            shortTitle: "Sync Now",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: OpenSeafileInFilesIntent(),
            phrases: [
                "Open \(.applicationName) in Files"
            ],
            shortTitle: "Open in Files",
            systemImageName: "folder"
        )
        AppShortcut(
            intent: SetSeafilePausedIntent(),
            phrases: [
                "Pause or resume \(.applicationName)"
            ],
            shortTitle: "Pause or Resume",
            systemImageName: "pause.circle"
        )
    }
}
