@main
enum SeafileAppMain {
    static func main() {
        #if os(macOS) && canImport(Network)
        if let mode = MCPStdioBridge.parseArgs(CommandLine.arguments) {
            LocalMCPHost.runStdioBridge(mode)
        }
        #endif
        SeafileProviderApp.main()
    }
}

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
        Window("Search Seafile", id: WindowID.search) {
            SearchView(model: model)
                .frame(minWidth: 460, idealWidth: 560, minHeight: 360, idealHeight: 480)
        }
        Window("Recent Activity", id: WindowID.activity) {
            RecentChangesView(model: model)
        }
        Settings {
            SettingsView(model: model)
        }
        // the content's minimum size is the window's: a saved smaller frame can't hide Restore Deleted
        // Files (finding 182: a saved 508 pt frame overrode the ideal height)
        .windowResizability(.contentMinSize)
    }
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
                // the system refused activation once the menu panel had closed (findings 165, 168, 172):
                // check, show the Dock icon if still refused, and make the window key
                Task { @MainActor in
                    await Activation.bringForward(request) {
                        NSApplication.shared.windows.first { $0.isVisible && MenuBarVisibility.isWindow(for: request, identifier: $0.identifier?.rawValue) }
                    }
                }
            }
            .task { model.launched() }
    }
}

/// Getting our windows in front of Finder (finding 172; ActivationPlan says why and in which order).
@MainActor enum Activation {
    /// Asked during the person's click in the menu, before the panel closes, so the request rides
    /// their event (cooperative activation).
    static func duringClick(_ request: String) {
        NSApplication.shared.activate()
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        AppModel.log.notice("activation \(request, privacy: .public): path=click active=\(NSApplication.shared.isActive) front=\(front, privacy: .public)")
    }

    /// Checks at 150, 300 and 600 ms; at the first check that finds the app refused, switches to the
    /// regular policy (Dock icon while the window is open) and asks again. `window` finds the window
    /// to make key (nil for a panel that runs on its own, such as the open panel).
    static func bringForward(_ request: String, window: @MainActor () -> NSWindow?) async {
        var path = "request"
        for wait in [150, 300, 600] {
            try? await Task.sleep(for: .milliseconds(wait))
            let app = NSApplication.shared
            let w = window()
            if app.isActive { w?.makeKeyAndOrderFront(nil) }
            let step = ActivationPlan.next(active: app.isActive, windowIsKey: w.map(\.isKeyWindow) ?? true,
                                           regular: app.activationPolicy() == .regular)
            AppModel.log.notice("\(ActivationPlan.logLine(request, path: path, active: app.isActive, key: app.keyWindow?.identifier?.rawValue, afterMS: wait), privacy: .public) found=\(w != nil) policy=\(app.activationPolicy() == .regular ? "regular" : "accessory", privacy: .public) next=\(step.rawValue, privacy: .public)")
            switch step {
            case .done: return
            case .promote:
                _ = app.setActivationPolicy(.regular)
                path = "regular"
                app.activate()
                w?.makeKeyAndOrderFront(nil)
            case .retry:
                app.activate()
                w?.makeKeyAndOrderFront(nil)
            }
        }
    }
}

/// Owns the model so the Services provider exists from launch (before any window is shown).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var services: ServicesProvider?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return }
        let launch = Self.launchDecision()
        if launch == .leaveToOther {
            // an instance the person opened beside a running one: that one keeps running
            Handover.otherInstances().first?.activate()
            exit(0)
        }
        // a new build's first launch: say so, and have each domain look again (the domain upgrade itself
        // runs in the model's start-up); then Sparkle, which installs only when nothing is pending
        let model = self.model, defaults = UserDefaults.standard
        if let line = UpdateRecord.launched(previous: defaults.string(forKey: UpdateRecord.key), current: .current) {
            AppModel.log.notice("\(line, privacy: .public)")
            model.syncNow()
        }
        defaults.set(BuildInfo.current.build, forKey: UpdateRecord.key)
        #if !APP_STORE
        let u = Updater(gate: { model.updateGate() })
        Updater.current = u // holds it: Sparkle keeps its delegate weakly
        u.start()
        #endif

        let s = ServicesProvider(model: model)
        services = s
        NSApplication.shared.servicesProvider = s
        NSUpdateDynamicServices()
        model.notifier.install(model: model)
        model.checkMenuBarAtLaunch() // also from the label's task; whichever runs first (finding 157)
        let uploads = model.uploads
        Handover.stopWork = { await Self.stopUploads(uploads) }
        if !Self.underLaunchd { Handover.listenForQuitRequests() }
        switch launch {
        case .askOthersToQuit: Task { await Handover.askOthersToQuit() }
        case .handOver: Task { await Handover.handOver() }
        case .run, .leaveToOther: break
        }
        // ⌘W on the last window: hand focus back to the previous app (finding 159d: VoiceOver landed on
        // the menu panel). VERIFY-ON-MAC (handoff VERIFY 89).
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            guard let object = n.object as AnyObject? else { return }
            let closingID = ObjectIdentifier(object)
            MainActor.assumeIsolated {
                let windows = NSApplication.shared.windows
                guard let closing = windows.first(where: { ObjectIdentifier($0) == closingID }) else { return }
                let rest = windows.filter { $0 !== closing && $0.isVisible }.map { String(describing: type(of: $0)) }
                let name = String(describing: type(of: closing))
                if MenuBarVisibility.hidesAppAfterClosing(name, remainingVisible: rest) {
                    NSApplication.shared.hide(nil)
                }
                // the Dock icon shown to get a window to the front goes with the last window (finding 172)
                if ActivationPlan.demotesAfterClosing(name, remainingVisible: rest, regular: NSApplication.shared.activationPolicy() == .regular) {
                    _ = NSApplication.shared.setActivationPolicy(.accessory)
                    AppModel.log.notice("activation: back to accessory (no window open)")
                }
                // launchd's instance asked this one to quit while this window was open (Handover)
                if Handover.quitWhenWindowsClose, !Handover.hasOpenWindow(except: closing) {
                    Task { await Handover.quitNow("launchd's instance asked; the window closed") }
                }
            }
        }
    }
    private var closeObserver: NSObjectProtocol?

    // MARK: keeping the app running (KeepAlive; "Keeping the app running" in ARCHITECTURE.md)

    static var underLaunchd: Bool { ProcessInfo.processInfo.environment[KeepAlive.environmentKey] == "1" }

    static func launchDecision() -> KeepAlive.Launch {
        let relaunch = UserDefaults.standard.bool(forKey: MenuBarVisibility.settingsAtNextLaunchKey)
        let launch = KeepAlive.atLaunch(underLaunchd: underLaunchd, othersRunning: !Handover.otherInstances().isEmpty,
                                        relaunch: relaunch, agentEnabled: LoginItem.agentEnabled, handoverAt: Handover.startedAt)
        Handover.mayHandOver = launch == .run && !underLaunchd && !relaunch
        AppModel.log.notice("\(KeepAlive.logLine(launch, underLaunchd: underLaunchd), privacy: .public)")
        return launch
    }

    /// Quit (or log out): stop the app's uploads and drop their leases first, and wake each extension that
    /// had one, so it takes the writes over at once (Mac results for 3a1786e, item 3: on Quit the
    /// heartbeat and leases stayed fresh). At most 3 s.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let uploads = model.uploads
        Task { @MainActor in
            await Self.stopUploads(uploads)
            AppModel.log.notice("quit: uploads stopped")
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Stops every upload and wakes the extensions that had one; returns within 3 s either way.
    static func stopUploads(_ uploads: AppUploads) async {
        let (stream, done) = AsyncStream<Void>.makeStream()
        Task { @MainActor in await uploads.stopAll(); done.yield() }
        Task { try? await Task.sleep(for: .seconds(3)); done.yield() }
        for await _ in stream { break }
    }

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
