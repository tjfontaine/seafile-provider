@main
struct SeafileProviderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var model: AppModel { delegate.model }

    var body: some Scene {
        // Decision on finding 104 (owner, 2026-12-18): the menu bar extra stays a window, not a menu (it
        // shows progress, notices with buttons and per-account rows), with full keyboard support.
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            // our own glyph with a badge per state, never iCloud's (findings 102, 103); the label is
            // built at launch, so it is also where window requests are handled (finding 100)
            Image(nsImage: MenuBarGlyph.image(model.menuBarState))
                // the state only, no help: VoiceOver read the account count first (findings 159b, 166)
                .accessibilityLabel(model.menuLabel)
                .accessibilityIdentifier(A11yID.Menu.statusItem)
                .modifier(WindowRouter(model: model))
        }
        .menuBarExtraStyle(.window)

        Window("Set Up Seafile", id: WindowID.onboarding) {
            OnboardingView(model: model)
        }
        Window("Needs a Look", id: WindowID.needsALook) {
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

/// Opens the app's windows on request, from a view that exists from launch: the menu bar item's label.
/// Before (finding 100) this lived in the menu's content, which SwiftUI builds only when the menu is first
/// opened, so Services › Import, reopening the app and first-launch setup did nothing until then.
/// Every window is brought to the front (finding 101).
/// VERIFY-ON-MAC (handoff VERIFY 56): the label's handlers run before the menu is ever opened, and while
/// the menu bar item is hidden.
struct WindowRouter: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .showWindow)) { n in
                guard let request = n.object as? String else { return }
                NSApplication.shared.activate()
                if request == WindowID.settings { openSettings() } else { openWindow(id: request) }
                // the menu panel closing gave the previous app (Finder) the front again (finding 165):
                // activate once the window is up and make it key
                Task { @MainActor in
                    for wait in [150, 300, 600] {
                        try? await Task.sleep(for: .milliseconds(wait))
                        NSApplication.shared.activate()
                        let w = NSApplication.shared.windows.first { $0.isVisible && MenuBarVisibility.isWindow(for: request, identifier: $0.identifier?.rawValue) }
                        w?.makeKeyAndOrderFront(nil)
                        let app = NSApplication.shared
                        // finding 168: "made key" was logged while Finder stayed in front; log what is true
                        AppModel.log.notice("window \(request, privacy: .public): found=\(w != nil) active=\(app.isActive) key=\(app.keyWindow?.identifier?.rawValue ?? "none", privacy: .public) after \(wait) ms")
                        if app.isActive, w?.isKeyWindow == true { break }
                    }
                }
            }
            .task { model.launched() }
    }
}

extension WindowID {
    static let settings = "settings"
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
        model.notifier.install(model: model)
        model.checkMenuBarAtLaunch() // also from the label's task; whichever runs first (finding 157)
        // ⌘W on the last window: hand focus back to the previous app (finding 159d: VoiceOver landed on
        // the menu panel). VERIFY-ON-MAC (handoff VERIFY 89).
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            guard let object = n.object as AnyObject? else { return }
            let closingID = ObjectIdentifier(object)
            MainActor.assumeIsolated {
                let windows = NSApplication.shared.windows
                guard let closing = windows.first(where: { ObjectIdentifier($0) == closingID }) else { return }
                let rest = windows.filter { $0 !== closing && $0.isVisible }.map { String(describing: type(of: $0)) }
                if MenuBarVisibility.hidesAppAfterClosing(String(describing: type(of: closing)), remainingVisible: rest) {
                    NSApplication.shared.hide(nil)
                }
            }
        }
    }
    private var closeObserver: NSObjectProtocol?

    /// Opening the app again (Finder, Spotlight, the Dock while a window is open) shows Settings, or setup
    /// when there is no account (finding 100: it did nothing, and the menu bar item may be hidden).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        model.reopen()
        return false
    }

    /// seafile-provider://sign-in/<account>: the Finder action sheet's Sign In… button (finding 132).
    /// VERIFY-ON-MAC (handoff VERIFY 62).
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls {
            switch AppURL.parse(u) {
            case .signIn(let id):
                if let a = model.accounts.first(where: { $0.id == id }) { model.showSignIn(a) } else { model.reopen() }
            case .open: model.reopen()
            case nil: break
            }
        }
    }
}
