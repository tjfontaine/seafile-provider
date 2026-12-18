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
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.pause() } }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.each { await $0.resume() } }
        })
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

/// Start at login (SMAppService.mainApp), a setting that is on by default (finding 72).
@MainActor
enum LoginItem {
    static let key = "startAtLogin"
    static var wanted: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static var state: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        default: return .notRegistered
        }
    }

    /// Makes the login item match the setting. Throws an OnboardingFailure(.loginItem) on failure.
    static func apply() throws {
        do {
            if wanted, state == .notRegistered || state == .notFound { try SMAppService.mainApp.register() }
            if !wanted, state == .enabled || state == .requiresApproval { try SMAppService.mainApp.unregister() }
        } catch {
            throw OnboardingFailure(.loginItem, error)
        }
    }
}
