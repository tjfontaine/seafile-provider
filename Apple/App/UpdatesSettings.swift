/// Settings › General: the build (BuildInfo) and, when this build has a feed, Check for Updates….
/// Its own file and one line in SettingsView, so the settings layout can change around it.
struct UpdatesSection: View {
    var body: some View {
        Section {
            LabeledContent("Version", value: BuildInfo.current.line)
                .textSelection(.enabled)
                .accessibilityIdentifier(UpdatesA11yID.version)
            #if !APP_STORE
            if let u = Updater.current, u.enabled {
                Button("Check for Updates…") { u.checkForUpdates() }
                    .accessibilityIdentifier(UpdatesA11yID.checkForUpdates)
            }
            #endif
        } footer: {
            #if !APP_STORE
            if Updater.current?.enabled == true {
                Text("Updates install by themselves when nothing is waiting to upload.").font(.callout).secondaryText()
            }
            #endif
        }
    }
}

/// Kept beside the view (not in A11yID) while the settings views are being redesigned; same scheme.
enum UpdatesA11yID {
    static let version = "seafile.settings.version"
    static let checkForUpdates = "seafile.settings.checkForUpdates"
}
