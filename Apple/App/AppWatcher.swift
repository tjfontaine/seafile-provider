/// The app watches the server for every account (review finding 72). The File Provider extension runs
/// only while the system has work for it: about five seconds after its last request fileproviderd ends
/// it, and its own watcher with it, so a change on the server reached Finder only while it happened to
/// run. The app runs as a login item (LoginItem), so it is there all the time, and tells the system when
/// something changed; the system then starts the extension, which catches up.
///
/// The app reads no extension state: each account's ServerWatch keeps its own small file of last-seen
/// heads in the app's container (Application Support/watch/<account>.json).
///
/// Energy: one GET of the library list per account every 30 s (it carries every library's head), plus the
/// notification server's websocket for the libraries the extension has opened (changes in about 2 s).
/// A failed poll doubles the wait, up to 5 minutes; nothing runs while the Mac sleeps, and waking polls
/// at once.
@MainActor
final class AppWatcher {
    private var watches: [String: ServerWatch] = [:]
    private var observers: [NSObjectProtocol] = []
    let log = Logger(subsystem: AppGroup.bundlePrefix, category: "watch")

    init() {
        #if os(macOS) || os(Linux)
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.pause() } }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.resume() } }
        })
        #elseif os(iOS)
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.pause() } }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.resume() } }
        })
        #endif
    }

    private func each(_ f: @escaping @Sendable (ServerWatch) async -> Void) {
        for w in watches.values { Task { await f(w) } }
    }

    static func headsFile(_ accountID: String) -> HeadsFile {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HeadsFile(url: base.appendingPathComponent("watch", isDirectory: true).appendingPathComponent("\(accountID).json"))
    }

    /// Watches exactly these accounts (signed-in ones; called after every change to the account list).
    func update(_ accounts: [AccountConfig], credentials: any CredentialStore) {
        let want = Set(accounts.map(\.id))
        for (id, w) in watches where !want.contains(id) { Task { await w.stop() }; watches[id] = nil }
        for a in accounts where watches[a.id] == nil {
            guard let token = try? credentials.read(a.credentialKey) else { continue } // signed out: nothing to watch
            let creds = ClientCredentials(store: credentials, accountKey: a.credentialKey)
            let client = a.makeClient(transport: URLSessionTransport(), token: token, credentials: credentials)
            let account = a, log = self.log
            let w = ServerWatch(client: client, file: Self.headsFile(a.id), pushableRepos: { creds.syncedRepos() }) { reason in
                if case .libraries(let c) = reason {
                    log.info("server changed: +\(c.added.count, privacy: .public) -\(c.removed.count, privacy: .public) ~\(c.moved.count, privacy: .public)")
                }
                // a push names the library: the extension syncs it as soon as it drains its inbox, ahead
                // of the catch-up's rate limit (finding 72b)
                if case .pushed = reason { log.info("server pushed a change") }
                // the extension also runs these from its own 15 s inbox loop and signals through its own
                // manager, so the change shows even if this signal is lost (findings 72b, 84)
                for c in WatchCommands.commands(for: reason) { try? AppGroup.inbox(account.id).post(c) }
                await DomainController.signal(account)
            }
            watches[a.id] = w
            Task { await w.start() }
        }
    }

    /// The app was activated, or the person asked: look now.
    func pollNow() { each { await $0.resume() } }

    /// Accounts whose token the server refused at the last poll (finding 154).
    func tokenRefused() async -> Set<String> {
        var out: Set<String> = []
        for (id, w) in watches where await w.tokenRefused { out.insert(id) }
        return out
    }

    /// Accounts whose server hasn't answered for a while (finding 137).
    func unreachable(now: Date = Date()) async -> Set<String> {
        var out: Set<String> = []
        for (id, w) in watches where await w.reach.isUnreachable(now: now) { out.insert(id) }
        return out
    }
}

/// Start at login, a setting that is on by default (finding 72). Since the Mac results for 3a1786e (item 4)
/// this is the app's own launch agent (KeepAlive in SeafileCore, Contents/Library/LaunchAgents), which
/// starts it at login and again after a crash or kill. The older SMAppService.mainApp login item is removed
/// once the agent is registered, and is used again only if registering the agent fails. Applied at every
/// launch with an account (fc99e08, item 1), from the setting, and at the end of setup; every change and
/// failure is logged ("login item: ...").
#if os(macOS) || os(Linux)
@MainActor
enum LoginItem {
    static let key = "startAtLogin"
    static var wanted: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static var agent: SMAppService { SMAppService.agent(plistName: KeepAlive.plistName) }
    static var agentEnabled: Bool { agent.status == .enabled }

    static func state(_ s: SMAppService.Status) -> LoginItemState {
        switch s {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        default: return .notRegistered
        }
    }

    /// What the person sees: the agent once it is registered, else the older login item.
    static var state: LoginItemState {
        let a = state(agent.status)
        return a == .enabled || a == .requiresApproval ? a : state(SMAppService.mainApp.status)
    }

    /// Makes the login item match the setting; returns whether the agent was registered just now (launchd
    /// then starts its own instance). `handingOver`: called before registering, so this instance quits once
    /// launchd's is up (launchd's asks it to anyway, KeepAlive.Launch.askOthersToQuit). Throws an
    /// OnboardingFailure(.loginItem) when neither service could be set as wanted.
    @discardableResult
    static func apply(handingOver: (() -> Void)? = nil) throws -> Bool {
        let a = agent, main = SMAppService.mainApp
        let steps = KeepAlive.loginSteps(wanted: wanted, agent: state(a.status), mainApp: state(main.status))
        var registered = false, agentFailed = false
        for step in steps {
            switch step {
            case .registerAgent:
                handingOver?()
                do {
                    try a.register()
                    registered = true
                    AppModel.log.notice("login item: launch agent registered (\(state(a.status).rawValue, privacy: .public))")
                } catch {
                    agentFailed = true
                    AppModel.log.error("login item: launch agent not registered: \(Redact.code(error), privacy: .public); the login item instead")
                }
            case .unregisterAgent:
                do { try a.unregister(); AppModel.log.notice("login item: launch agent removed") }
                catch { throw OnboardingFailure(.loginItem, error) }
            case .unregisterMainApp:
                guard !agentFailed else { continue } // kept: the only way the app starts at login now
                do { try main.unregister(); AppModel.log.notice("login item: older login item removed") }
                catch { AppModel.log.error("login item: older login item not removed: \(Redact.code(error), privacy: .public)") }
            }
        }
        if agentFailed, ![.enabled, .requiresApproval].contains(state(main.status)) {
            do { try main.register(); AppModel.log.notice("login item: registered (\(state(main.status).rawValue, privacy: .public))") }
            catch { throw OnboardingFailure(.loginItem, error) }
        }
        if steps.isEmpty { AppModel.log.notice("login item: \(wanted ? "launch agent \(state(a.status).rawValue)" : "off", privacy: .public)") }
        return registered
    }

    /// Asks launchd to start the agent's instance now: unregistering stops the job and registering it
    /// again loads it, which runs it (SuccessfulExit implies RunAtLoad). For an instance the person opened,
    /// which launchd wouldn't start again (KeepAlive.Launch.handOver).
    static func startAgentNow() throws {
        let a = agent
        guard a.status == .enabled else { return }
        try a.unregister()
        try a.register()
    }
}

/// Handing the session over to launchd's instance (KeepAlive.Launch), and the instance checks it needs.
@MainActor
enum Handover {
    /// Set at launch: this instance was opened by the person (not launchd, not the app's own relaunch), so
    /// registering the agent now may hand over to launchd's instance.
    static var mayHandOver = false

    static func otherInstances() -> [NSRunningApplication] {
        guard let id = Bundle.main.bundleIdentifier else { return [] }
        let me = NSRunningApplication.current.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0.processIdentifier != me }
    }

    static func begin() { UserDefaults.standard.set(Date().timeIntervalSinceReferenceDate, forKey: KeepAlive.handoverKey) }
    static func end() { UserDefaults.standard.removeObject(forKey: KeepAlive.handoverKey) }
    static var startedAt: Date? {
        (UserDefaults.standard.object(forKey: KeepAlive.handoverKey) as? Double).map { Date(timeIntervalSinceReferenceDate: $0) }
    }

    /// Stops this instance's work before it quits (uploads and leases, at most 3 s); set by the delegate.
    static var stopWork: (() async -> Void)?

    /// Quits this instance (one the person opened) after stopping its work. Not `terminate(nil)`: from
    /// the handover's task it never reached applicationShouldTerminate (cd8f1ea), and two instances
    /// stayed up. Exit status 0: this instance isn't launchd's.
    static func quitNow(_ why: String) async {
        AppModel.log.notice("launch: quitting (\(why, privacy: .public))")
        await stopWork?()
        AppModel.log.notice("quit: uploads stopped")
        exit(0)
    }

    static var quitRequest: NSNotification.Name { NSNotification.Name((Bundle.main.bundleIdentifier ?? "seafile") + KeepAlive.quitRequestSuffix) }

    /// A window of the app's own is open (setup, Settings, Needs a Look...), status bar windows aside.
    static func hasOpenWindow(except closing: NSWindow? = nil) -> Bool {
        NSApplication.shared.windows.contains { w in
            w !== closing && w.isVisible && !MenuBarVisibility.isStatusWindow(typeName: String(describing: type(of: w)))
        }
    }

    /// launchd asked this instance (one the person opened) to quit, while a window was open: it quits when
    /// the last one closes (the delegate's close observer).
    static var quitWhenWindowsClose = false
    private static var quitObserver: NSObjectProtocol?

    /// An instance the person opened listens for launchd's instance asking it to quit.
    static func listenForQuitRequests() {
        quitObserver = DistributedNotificationCenter.default().addObserver(forName: quitRequest, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if hasOpenWindow() {
                    quitWhenWindowsClose = true
                    AppModel.log.notice("launch: launchd's instance asked this one to quit; after its window closes")
                } else {
                    Task { await quitNow("launchd's instance asked") }
                }
            }
        }
    }

    /// launchd's instance beside another: it stays, and asks the others to quit. If they don't within
    /// othersQuitWait, it exits with a status that isn't 0, so launchd starts it again and it asks again.
    static func askOthersToQuit() async {
        DistributedNotificationCenter.default().postNotificationName(quitRequest, object: nil, userInfo: nil, deliverImmediately: true)
        let start = ContinuousClock.now
        while !otherInstances().isEmpty, ContinuousClock.now - start < KeepAlive.othersQuitWait {
            try? await Task.sleep(for: .milliseconds(200))
        }
        end()
        if otherInstances().isEmpty {
            AppModel.log.notice("launch: the other instance quit; this one (launchd's) runs")
            return
        }
        AppModel.log.notice("launch: another instance is still running; exiting \(KeepAlive.stillTwoExitStatus, privacy: .public) so launchd tries again")
        await stopWork?()
        exit(KeepAlive.stillTwoExitStatus)
    }

    /// This instance once launchd has been asked to start its own (begin() already called): quits when
    /// that one is up; keeps running, as before the agent, if it doesn't appear.
    static func quitWhenLaunchdsIsUp() async {
        let start = ContinuousClock.now
        while otherInstances().isEmpty, ContinuousClock.now - start < KeepAlive.handoverWait {
            try? await Task.sleep(for: .milliseconds(200))
        }
        if otherInstances().isEmpty {
            end()
            AppModel.log.error("launch: launchd's instance didn't start; this one keeps running")
            return
        }
        await quitNow("handing over to launchd's instance")
    }

    /// An instance the person opened, with the agent on: launchd starts its own (kept alive).
    static func handOver() async {
        begin()
        do { try LoginItem.startAgentNow() } catch {
            end()
            AppModel.log.error("launch: handover not started: \(Redact.code(error), privacy: .public)")
            return
        }
        await quitWhenLaunchdsIsUp()
    }
}
#endif
