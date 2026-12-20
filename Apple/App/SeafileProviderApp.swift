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
        // the content's minimum size is the window's: a saved smaller frame can't hide Restore Deleted
        // Files (finding 182: a saved 508 pt frame overrode the ideal height)
        .windowResizability(.contentMinSize)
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

extension WindowID {
    static let settings = "settings"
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
        let launch = Self.launchDecision()
        if launch == .leaveToOther {
            // the other instance keeps running; exit status 0, so launchd doesn't start this one again
            Self.otherInstances().first?.activate()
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
        let u = Updater(gate: { model.updateGate() })
        Updater.current = u // holds it: Sparkle keeps its delegate weakly
        u.start()

        let s = ServicesProvider(model: model)
        services = s
        NSApplication.shared.servicesProvider = s
        NSUpdateDynamicServices()
        model.notifier.install(model: model)
        model.checkMenuBarAtLaunch() // also from the label's task; whichever runs first (finding 157)
        switch launch {
        case .waitForOther: Task { await Self.waitForOthersToQuit() }
        case .handOver: Task { await Self.handOver() }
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
            }
        }
    }
    private var closeObserver: NSObjectProtocol?

    // MARK: keeping the app running (KeepAlive; "Keeping the app running" in ARCHITECTURE.md)

    static var underLaunchd: Bool { ProcessInfo.processInfo.environment[KeepAlive.environmentKey] == "1" }

    static func otherInstances() -> [NSRunningApplication] {
        guard let id = Bundle.main.bundleIdentifier else { return [] }
        let me = NSRunningApplication.current.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0.processIdentifier != me }
    }

    static func launchDecision() -> KeepAlive.Launch {
        let d = UserDefaults.standard
        let at = (d.object(forKey: KeepAlive.handoverKey) as? Double).map { Date(timeIntervalSinceReferenceDate: $0) }
        let launch = KeepAlive.atLaunch(underLaunchd: underLaunchd, othersRunning: !otherInstances().isEmpty,
                                        relaunch: d.bool(forKey: MenuBarVisibility.settingsAtNextLaunchKey),
                                        agentEnabled: LoginItem.agentEnabled, handoverAt: at)
        AppModel.log.notice("\(KeepAlive.logLine(launch, underLaunchd: underLaunchd), privacy: .public)")
        return launch
    }

    /// launchd's instance during a handover: the instance the person opened quits once it sees this one.
    static func waitForOthersToQuit() async {
        let start = ContinuousClock.now
        while !otherInstances().isEmpty, ContinuousClock.now - start < KeepAlive.handoverWait {
            try? await Task.sleep(for: .milliseconds(200))
        }
        UserDefaults.standard.removeObject(forKey: KeepAlive.handoverKey)
        AppModel.log.notice("launch: handover \(otherInstances().isEmpty ? "done" : "still two instances", privacy: .public)")
    }

    /// An instance the person opened, with the agent on: launchd starts its own (kept alive) and this one
    /// quits when it is up. If launchd's doesn't appear, this one keeps running, as before the agent.
    static func handOver() async {
        let d = UserDefaults.standard
        d.set(Date().timeIntervalSinceReferenceDate, forKey: KeepAlive.handoverKey)
        do { try LoginItem.startAgentNow() } catch {
            d.removeObject(forKey: KeepAlive.handoverKey)
            AppModel.log.error("launch: handover not started: \(Redact.code(error), privacy: .public)")
            return
        }
        let start = ContinuousClock.now
        while otherInstances().isEmpty, ContinuousClock.now - start < KeepAlive.handoverWait {
            try? await Task.sleep(for: .milliseconds(200))
        }
        if otherInstances().isEmpty {
            d.removeObject(forKey: KeepAlive.handoverKey)
            AppModel.log.error("launch: launchd's instance didn't start; this one keeps running")
            return
        }
        AppModel.log.notice("launch: handing over to launchd's instance")
        NSApplication.shared.terminate(nil)
    }

    /// Quit (or log out): stop the app's uploads and drop their leases first, and wake each extension that
    /// had one, so it takes the writes over at once (Mac results for 3a1786e, item 3: on Quit the
    /// heartbeat and leases stayed fresh). At most 3 s.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let uploads = model.uploads
        Task { @MainActor in
            let (stream, done) = AsyncStream<Void>.makeStream()
            Task { @MainActor in await uploads.stopAll(); done.yield() }
            Task { try? await Task.sleep(for: .seconds(3)); done.yield() }
            for await _ in stream { break }
            AppModel.log.notice("quit: uploads stopped")
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
