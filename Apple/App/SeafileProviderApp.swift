@main
struct SeafileProviderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var model: AppModel { delegate.model }

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            Image(systemName: model.symbolName)
        }
        .menuBarExtraStyle(.window)

        Window("Set up Seafile", id: WindowID.onboarding) {
            OnboardingView(model: model)
        }
        Window("Needs a look", id: WindowID.needsALook) {
            NeedsALookView(model: model)
        }
        Window("Import into Seafile", id: WindowID.importFolder) {
            ImportView(model: model)
        }
        Window("Diagnostics", id: WindowID.diagnostics) {
            DiagnosticsView(model: model)
        }
        Settings {
            SettingsView(model: model)
        }
    }
}

enum WindowID {
    static let onboarding = "onboarding"
    static let needsALook = "needs-a-look"
    static let importFolder = "import"
    static let diagnostics = "diagnostics"
}

/// Owns the model so the Services provider exists from launch (before any window is shown).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var services: ServicesProvider?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let s = ServicesProvider(model: model)
        services = s
        NSApplication.shared.servicesProvider = s
        NSUpdateDynamicServices()
    }
}
