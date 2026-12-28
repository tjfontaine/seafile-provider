/// The app's state: accounts, their status (read from the extension's status files), sign-in, imports.
/// The app never syncs files itself: the extension does. The app signs in, shows status and runs imports.
@MainActor @Observable
final class AppModel {
    var accounts: [AccountConfig] = []
    var status: [String: StatusSnapshot] = [:]
    /// Peak active download bytes / file count for Live Activity progress bars (reset when idle).
    #if os(iOS)
    private var peakTransferBytes: Int64 = 0
    private var peakTransferFiles: Int = 0
    #endif
    /// A problem shown in the menu until the next success or until closed (finding 107).
    var problem: AppProblem?
    /// Free Up Space while it runs, per account: the progress line (Mac results for 081c225: 6 s with
    /// nothing shown).
    var freeingSpace: [String: String] = [:]
    /// The last Free Up Space result, shown as its own row (success or info, not a problem) until closed.
    /// Not a "needs a look" item and never counted as one.
    var spaceResult: SpaceResult?
    /// Accounts whose Finder extension is missing or turned off (ExtensionHealth): from the domain list,
    /// a probe at launch and every 30 s, and Free Up Space when it fails that way. Shown as not syncing.
    var extensionOff: Set<String> = []
    struct SpaceResult: Equatable { let accountID: String; let level: EvictionSummary.Level; let text: String }
    /// Where removing an account saved its changes not yet uploaded (finding 119).
    /// What Remove Account kept (finding 142); nil while no alert is due.
    var removed: RemovedAccount?
    nonisolated static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "app")
    @ObservationIgnored let notifier = Notifier()
    /// What each account still needs from the person (findings 73, 76): turn it on in System Settings,
    /// approve the login item, sign in again.
    var notices: [String: [SetupNotice]] = [:]
    #if os(macOS) || os(Linux)
    var startAtLogin: Bool = LoginItem.wanted
    let imports: ImportController
    #endif
    #if os(iOS)
    enum iOSTab: Hashable { case accounts, activity, needsALook, settings }
    var selectedTab: iOSTab = .accounts
    var showOnboardingSheet = false
    var showDiagnosticsSheet = false
    #endif
    @ObservationIgnored let watcher = AppWatcher()
    /// Large writes answered early, uploaded by the app (AppUploads); its menu lines are observed.
    let uploads = AppUploads()
    /// The person's Pause (SyncPause in the App Group container): held across launches, followed by every
    /// extension within a second and by the app's uploads at once.
    @ObservationIgnored let pause = SyncPause(directory: AppGroup.container)
    var paused = false
    @ObservationIgnored private var enabledSince: [String: Date] = [:]
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    let credentials: any CredentialStore
    /// Previews only (DEBUG): sample state, nothing read from or written to the shared container, the
    /// keychain, the server or the system. See Previews/PreviewData.swift.
    @ObservationIgnored private(set) var isPreview = false
    @ObservationIgnored private var refresher: Task<Void, Never>?
    @ObservationIgnored private var clients: [String: SeafileClient] = [:]
    @ObservationIgnored let sso = SSOSession()
    #if os(macOS) || os(Linux)
    @ObservationIgnored var localMCP: LocalMCPHost?
    #endif
    /// The account the onboarding window signs in again, pre-filled (finding 90); nil: a new account.
    var signInAccount: AccountConfig?

    init() {
        credentials = KeychainCredentialStore()
        #if os(macOS) || os(Linux)
        imports = ImportController()
        #endif
        if let problem = AppGroup.setupProblem {
            self.problem = AppProblem(problem) // shown instead of running against a container the extension can't see (finding 51)
            return
        }
        do { try AppGroup.prepareSeal() } catch {
            // no seal, no domains: the extensions would refuse every file anyway (finding 67)
            Self.log.error("seal: \(Redact.code(error), privacy: .public)")
            problem = .keychain
            return
        }
        reload()
        paused = pause.isPaused
        #if os(macOS) || os(Linux)
        let mcpHost = LocalMCPHost(model: self)
        localMCP = mcpHost
        mcpHost.start()
        imports.onEnd = { [weak self] job in
            self?.notifier.importEnded(job)
            self?.localMCP?.notifyImportEnded(job)
        }
        #endif
        refresher = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    let before = self.unreachable
                    self.unreachable = ServerReach.spread(await self.watcher.unreachable(), accounts: self.accounts) // finding 148
                    // back online: the system may have paused the domain on serverUnreachable
                    for a in self.accounts where before.contains(a.id) && !self.unreachable.contains(a.id) && !self.paused {
                        Task { await DomainController.serverReachable(a, why: "back online") }
                    }
                    self.tokenRefused = await self.watcher.tokenRefused()
                }
                self?.readStatus()
                if let self { self.uploads.addMissing(self.accounts, credentials: self.credentials) } // a store the extension made since
                self?.uploads.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        Task { [weak self] in
            guard let self else { return }
            // a domain list the system can't give is shown, not passed over as Up to date (finding 246b)
            let unlisted = await DomainController.reconcile(try? AppGroup.accounts.loadIfPresent())
            // older domains (finding 82); a folder macOS kept meanwhile is shown in the menu (finding 184)
            if let kept = await DomainController.upgrade(try? AppGroup.accounts.loadIfPresent()).first ?? unlisted { problem = kept }
            self.reload() // names may have followed their domains (finding 99)
            // paused before this launch: still paused, the system's side included (SyncPause)
            if self.paused {
                await self.uploads.setPaused(true)
                for a in self.accounts { await DomainController.setPaused(a, true) }
            }
            // a pause on serverUnreachable from before this launch is cleared (a trial Mac, 2026-12-20)
            for a in self.accounts where !self.unreachable.contains(a.id) && !self.paused { await DomainController.serverReachable(a, why: "launch") }
            #if os(macOS) || os(Linux)
            self.imports.resumeUnfinished { self.client(for: $0) }
            // registered once setup is done, where the checkbox is shown, never at a first launch (finding 110);
            // then at every launch, so an upgraded install moves to the launch agent (fc99e08, item 1). An
            // instance the person opened hands over to launchd's when it registers the agent just now.
            if !self.accounts.isEmpty { self.applyLoginItem(atLaunch: true) }
            #endif
            await self.checkSetup()
        }
        // the person may have just turned the domain on in System Settings or Files: look again (finding 73)
        #if os(macOS) || os(Linux)
        let activeName = NSApplication.didBecomeActiveNotification
        #elseif os(iOS)
        let activeName = UIApplication.didBecomeActiveNotification
        #endif
        activeObserver = NotificationCenter.default.addObserver(forName: activeName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.checkSetup() }
                self.watcher.pollNow()
            }
        }
        Task { [weak self] in // and every 10 s while something is still missing, else every 30 s (the
            // extension can be turned off in System Settings at any time: shown within a minute)
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                ticks += 1
                if ticks % 3 == 0 { await self.checkSetup(); continue }
                if self.notices.values.contains(where: { !$0.isEmpty }) || self.enabledSince.count < self.accounts.count { await self.checkSetup() }
            }
        }
    }

    #if DEBUG
    /// Libraries each preview account lists (by account id), in place of the server's answer.
    @ObservationIgnored var previewLibraries: [String: [Library]] = [:]
    /// Server storage quota/usage shown for preview accounts (by account id).
    @ObservationIgnored var previewStorage: [String: SeafileClient.AccountStorageInfo] = [:]
    /// Preview accounts whose library list fails with a plain error (Settings' "couldn't load" state).
    @ObservationIgnored var previewLibraryFailure: Set<String> = []
    /// Preview accounts whose library list never arrives (Settings' loading state).
    @ObservationIgnored var previewLibrarySlow: Set<String> = []

    /// Previews: the state given, and nothing else. No App Group, keychain, server, domains, login item or
    /// timers; tokens live in memory, so `signedIn` decides which accounts read as signed in.
    init(preview accounts: [AccountConfig], status: [String: StatusSnapshot] = [:], signedIn: Set<String>? = nil,
         notices: [String: [SetupNotice]] = [:], problem: AppProblem? = nil, libraries: [String: [Library]] = [:],
         storage: [String: SeafileClient.AccountStorageInfo] = [:],
         imports: [ImportJob] = []) {
        let store = InMemoryCredentialStore()
        for a in accounts where signedIn?.contains(a.id) ?? true { try? store.write(a.credentialKey, "preview") }
        credentials = store
        #if os(macOS) || os(Linux)
        self.imports = ImportController(preview: imports)
        #endif
        isPreview = true
        self.accounts = accounts; self.status = status; self.notices = notices; self.problem = problem
        previewLibraries = libraries
        previewStorage = storage
    }
    #endif

    /// The accounts whose extension is off now; logged publicly when it changes, and the menu redrawn.
    func noteExtension(off: Set<String>) {
        guard off != extensionOff else { return }
        Self.log.notice("finder extension: off for \(off.sorted().joined(separator: ","), privacy: .public) (was \(self.extensionOff.sorted().joined(separator: ","), privacy: .public))")
        extensionOff = off
        readStatus()
    }

    /// Reads each domain's state, the login item and the extension's status, and updates `notices`.
    func checkSetup() async {
        var out: [String: [SetupNotice]] = [:]
        var off: Set<String> = []
        for a in accounts {
            let (registered, enabled) = await DomainController.state(a)
            let missing = registered == true ? await DomainController.extensionMissing(a) : false
            if missing || enabled == false { off.insert(a.id) }
            if enabled == true, enabledSince[a.id] == nil { enabledSince[a.id] = Date() }
            if enabled == false { enabledSince[a.id] = nil }
            let signedIn = (try? credentials.read(a.credentialKey)) != nil && status[a.id]?.state != .signedOut
            let facts = Setup.Facts(signedIn: signedIn, domainRegistered: registered, userEnabled: enabled,
                                    extensionReported: status[a.id] != nil,
                                    enabledFor: enabledSince[a.id].map { Date().timeIntervalSince($0) },
                                    extensionOff: missing)
            #if os(macOS) || os(Linux)
            out[a.id] = Setup.notices(facts, startAtLogin: startAtLogin, loginItem: LoginItem.state)
            #else
            out[a.id] = Setup.notices(facts, startAtLogin: false, loginItem: .notFound)
            #endif
        }
        if out != notices { notices = out }
        noteExtension(off: off)
        watcher.update(accounts.filter { (try? credentials.read($0.credentialKey)) != nil }, credentials: credentials)
        uploads.update(accounts.filter { (try? credentials.read($0.credentialKey)) != nil }, credentials: credentials)
    }

    func perform(_ action: SetupAction, account: AccountConfig) {
        if isPreview { return }
        switch action {
        case .openFileProviderSettings:
            #if os(macOS) || os(Linux)
            if let u = URL(string: Setup.fileProviderSettingsURL) { NSWorkspace.shared.open(u) }
            #endif
        case .openLoginItemsSettings:
            #if os(macOS) || os(Linux)
            SMAppService.openSystemSettingsLoginItems()
            #endif
        case .signIn: showSignIn(account)
        case .reveal(let u): PlatformOpen.reveal(u)
        case .addDomainAgain:
            Task {
                do { try await DomainController.add(account); clearProblem() } catch { problem = AppProblem(OnboardingFailure(.addDomain, error).description) }
                await checkSetup()
            }
        }
    }

    #if os(macOS) || os(Linux)
    func setStartAtLogin(_ on: Bool) {
        if isPreview { return }
        startAtLogin = on
        LoginItem.wanted = on
        applyLoginItem()
        Task { await checkSetup() }
    }

    func applyLoginItem(atLaunch: Bool = false) {
        let handingOver = atLaunch && Handover.mayHandOver
        do {
            let registered = try LoginItem.apply(handingOver: handingOver ? { Handover.begin() } : nil)
            if problem == .loginItem { problem = nil }
            if handingOver {
                if registered { Task { await Handover.quitWhenLaunchdsIsUp() } } else { Handover.end() }
            }
        } catch {
            if handingOver { Handover.end() }
            Self.log.error("login item: \(Redact.code(error), privacy: .public)"); problem = .loginItem
        }
    }
    #endif

    /// The next success clears the last problem (finding 107: it stayed until the app quit).
    func clearProblem() { problem = nil }

    // MARK: windows (findings 100, 101)

    /// Asks the window router (on the menu bar item's label, built at launch) to open and bring forward a window.
    func show(_ window: String) {
        #if os(macOS) || os(Linux)
        NotificationCenter.default.post(name: .showWindow, object: window)
        #elseif os(iOS)
        switch window {
        case WindowID.onboarding: showOnboardingSheet = true
        case WindowID.needsALook: selectedTab = .needsALook
        case WindowID.settings: selectedTab = .settings
        case WindowID.diagnostics: selectedTab = .settings; showDiagnosticsSheet = true
        default: selectedTab = .accounts
        }
        #endif
    }

    /// The Needs a Look list, from the header or the footer badge. Logs which rows were counted, by kind
    /// and id (no names), so a count can be matched to its rows (Mac results for 081c225: "2 items need
    /// a look" with one row anyone could find).
    func showNeedsALook() {
        let ids = accounts.map(\.id)
        Self.log.notice("needs a look: \(self.needsALookCount, privacy: .public) shown: \(NeedsALookCount.logLine(accounts: ids, status: self.status), privacy: .public)")
        show(WindowID.needsALook)
    }

    @ObservationIgnored private var didLaunch = false
    /// First launch with no account: setup opens by itself. With accounts and the menu bar item hidden
    /// (System Settings › Menu Bar), Settings opens instead, so a launch never shows nothing (finding 157).
    func launched() {
        guard !didLaunch else { return }
        didLaunch = true
        if accounts.isEmpty, problem == nil { showSignIn(nil); return }
        #if os(macOS) || os(Linux)
        checkMenuBarAtLaunch()
        #endif
    }

    #if os(macOS) || os(Linux)
    @ObservationIgnored private var checkedMenuBar = false
    /// Run from the label's task and from applicationDidFinishLaunching, whichever comes first: a hidden
    /// item's label may never be built.
    func checkMenuBarAtLaunch() {
        guard !checkedMenuBar else { return }
        checkedMenuBar = true
        // started again by a reopen (finding 164): Settings, as the reopen asked
        let asked = UserDefaults.standard.bool(forKey: MenuBarVisibility.settingsAtNextLaunchKey)
        UserDefaults.standard.removeObject(forKey: MenuBarVisibility.settingsAtNextLaunchKey)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2)) // the status item's window exists by then
            guard let self, !self.accounts.isEmpty else { return }
            if asked || self.menuBarVisibility().opensSettingsAtLaunch { self.show(WindowID.settings) }
        }
    }
    #endif

    @ObservationIgnored private let launchedAt = Date()

    /// The app was opened again: Settings, or setup with no account. With the item still reading hidden,
    /// the app starts itself again (finding 164: macOS shows an item turned back on in System Settings only
    /// to a new process; removing and re-adding it, 157, didn't bring it back). The new process opens
    /// Settings, so the person sees the same thing either way.
    func reopen() {
        #if os(macOS) || os(Linux)
        if !accounts.isEmpty, MenuBarVisibility.relaunchesOnReopen(menuBarVisibility(), runningFor: Date().timeIntervalSince(launchedAt)) {
            relaunch(); return
        }
        accounts.isEmpty ? showSignIn(nil) : show(WindowID.settings)
        #elseif os(iOS)
        if accounts.isEmpty { showSignIn(nil) } else { selectedTab = .accounts }
        #endif
    }

    #if os(macOS) || os(Linux)
    /// VERIFY-ON-MAC (handoff VERIFY 94).
    func relaunch() {
        Self.log.notice("menu bar item: hidden on reopen, starting again")
        UserDefaults.standard.set(true, forKey: MenuBarVisibility.settingsAtNextLaunchKey)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { [weak self] _, error in
            Task { @MainActor in
                if let error {
                    AppModel.log.error("relaunch failed: \(Redact.code(error), privacy: .public)")
                    UserDefaults.standard.removeObject(forKey: MenuBarVisibility.settingsAtNextLaunchKey)
                    self?.show(WindowID.settings)
                } else {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    /// Reads the app's status bar windows and logs what it saw, so the Mac run can measure the signal.
    func menuBarVisibility() -> MenuBarVisibility {
        let windows = NSApplication.shared.windows.filter { MenuBarVisibility.isStatusWindow(typeName: String(describing: type(of: $0))) }
        let seen = windows.map { $0.isVisible && $0.occlusionState.contains(.visible) }
        let verdict = MenuBarVisibility.judge(statusWindows: seen)
        Self.log.notice("menu bar item: \(verdict.rawValue, privacy: .public) windows=\(windows.count) visible=\(windows.map { $0.isVisible }.description, privacy: .public) occluded=\(windows.map { !$0.occlusionState.contains(.visible) }.description, privacy: .public)")
        return verdict
    }
    #endif

    var menuBarState: MenuBarState {
        if accounts.contains(where: { extensionOff.contains($0.id) }) { return .cantSync } // nothing syncs for it
        return MenuBarState.derive(accounts: accounts.count, signedOut: accounts.filter(isSignedOut).count,
                            needsALook: needsALookCount, states: accounts.map { status[$0.id]?.state })
    }

    func reload() {
        do {
            let loaded = try AppGroup.accounts.load()
            let ids = Set(loaded.map(\.id))
            if ids != Set(accounts.map(\.id)) {
                pendingCheck?.cancel()
                pendingCheck = nil
                pendingCheckedAt = .distantPast
                pendingActivity = pendingActivity.filter { ids.contains($0.key) }
                updateStatus = updateStatus.filter { ids.contains($0.key) }
            }
            accounts = loaded
            accountsLoaded = true
        } catch {
            accountsLoaded = false
            Self.log.error("accounts: \(Redact.code(error), privacy: .public)")
            problem = .accounts
        }
        readStatus()
    }

    /// Accounts the watcher can't reach (finding 137): their status shows that, whatever the extension
    /// last wrote.
    @ObservationIgnored var unreachable: Set<String> = []
    /// Accounts whose token the watcher saw refused (finding 154): shown signed out within one poll.
    @ObservationIgnored var tokenRefused: Set<String> = []
    /// When each account was last signed in again here (finding 166).
    @ObservationIgnored var signedInAt: [String: Date] = [:]

    /// The system's pending set per account (finding 203), counted at most every 30 s (it is enumerated).
    @ObservationIgnored var pendingActivity: [String: PendingObservation] = [:]
    // Only actual status files can clear the gate, not synthetic pause/sign-in snapshots.
    @ObservationIgnored var updateStatus: [String: StatusSnapshot] = [:]
    @ObservationIgnored var accountsLoaded = false
    @ObservationIgnored var pendingCheckedAt: Date = .distantPast
    @ObservationIgnored var pendingCheck: Task<Void, Never>?
    /// When each account's extension was last woken for writes it left waiting (ExtensionWake).
    @ObservationIgnored var wokenAt: [String: Date] = [:]

    func readStatus() {
        // every 5 s while anything is waiting or syncing, else every 30 s (finding 261: a copy of 30 files
        // read "Up to date" while the system still held them)
        let busy = pendingActivity.values.contains { $0.current?.total != 0 } || status.values.contains { $0.state == .syncing }
        if Date().timeIntervalSince(pendingCheckedAt) >= (busy ? 5 : 30), pendingCheck == nil {
            pendingCheckedAt = Date()
            let list = accounts
            pendingCheck = Task { [weak self] in
                for a in list {
                    let summary = await DomainController.pendingSummary(a)
                    guard !Task.isCancelled else { return }
                    self?.pendingActivity[a.id, default: PendingObservation()].record(summary)
                }
                // refused-here rows whose item was removed on this Mac go (finding 260): the system tells
                // the extension nothing about an item it never had
                for a in list {
                    guard !Task.isCancelled else { return }
                    let rows = self?.updateStatus[a.id]?.needsALook.filter { $0.kind == .refusedHere } ?? []
                    guard !rows.isEmpty, let root = await DomainController.rootURL(a) else { continue }
                    let gone = RefusalSweep.gone(rows, root: root) { FileManager.default.fileExists(atPath: $0.path) }
                    for id in gone { self?.post(.dismiss(needsALookID: id), to: a) }
                    if !gone.isEmpty { AppModel.log.notice("refused rows cleared: \(gone.count, privacy: .public) item(s) no longer on this Mac") }
                }
                if !Task.isCancelled { self?.pendingCheck = nil }
            }
        }
        var s: [String: StatusSnapshot] = [:]
        for a in accounts {
            let since = signedInAt[a.id]
            // the watcher's refusal from before a new sign-in no longer counts (its next poll clears it)
            let refused = tokenRefused.contains(a.id) && (since.map { Date().timeIntervalSince($0) > 60 } ?? true)
            let raw = AppGroup.status(a.id).read()
            updateStatus[a.id] = raw
            let pending = pendingActivity[a.id]?.current
            // a detached chunk waiting or in flight: the extension was ended mid-upload, woken sooner
            let inFlight = raw.map { $0.pendingUploads > 0 } == true && ChunkFiles.inFlight(root: AppGroup.container, accountID: a.id)
            // paused: nothing is meant to move, so the extension is not woken for waiting writes
            if !paused, ExtensionWake.shouldWake(raw, now: Date(), lastWake: wokenAt[a.id], chunksInFlight: inFlight) {
                wokenAt[a.id] = Date()
                AppModel.log.notice("extension wake: \(raw?.pendingUploads ?? 0, privacy: .public) write(s) waiting and no status for \(Int(Date().timeIntervalSince(raw?.updated ?? Date())), privacy: .public) s\(inFlight ? " (a chunk in flight)" : "", privacy: .public); signalling the working set")
                Task { await DomainController.signal(a) }
            }
            let snap = raw ?? (refused ? StatusSnapshot(accountID: a.id, state: .signedOut) : nil)
            let base = snap ?? (paused ? StatusSnapshot(accountID: a.id, state: .paused) : nil)
                ?? (extensionOff.contains(a.id) ? StatusSnapshot(accountID: a.id, state: .error) : nil)
            let alive = StatusSnapshot.isProcessAlive(raw?.pid)
            s[a.id] = base?
                .shown(serverUnreachable: unreachable.contains(a.id), tokenRefused: refused, signedInAt: since,
                       systemPending: pending?.active, paused: paused, extensionOff: extensionOff.contains(a.id),
                       writerAlive: alive, held: pending.map { $0.total - $0.active } ?? 0)
        }
        if s != status {
            for a in accounts { if let snap = s[a.id], snap != status[a.id] { notifier.statusChanged(account: a, snapshot: snap) } }
            // what the menu shows, in the clear, when it changes (261): state and counts, no names
            for a in accounts {
                let n = s[a.id], o = status[a.id]
                if n?.state != o?.state || n?.pendingUploads != o?.pendingUploads {
                    AppModel.log.notice("menu status: \(n?.state.rawValue ?? "none", privacy: .public) pending \(n?.pendingUploads ?? 0, privacy: .public) system \(self.pendingActivity[a.id]?.current?.total ?? -1, privacy: .public)")
                }
                // the downloads part of the menu, like the uploads' "menu line" (fc99e08: never seen)
                if n?.downloads?.line != o?.downloads?.line {
                    AppModel.log.notice("menu line: \(n?.downloads?.line ?? "nothing to download", privacy: .public)")
                }
            }
            status = s
            #if os(iOS) && canImport(ActivityKit)
            let active = accounts.compactMap { s[$0.id] }
            let uploading = active.reduce(0) { $0 + $1.pendingUploads }
            let downloading = active.reduce(0) { $0 + ($1.downloads?.files ?? 0) }
            let bytesLeft = active.reduce(Int64(0)) { $0 + ($1.downloads?.bytesLeft ?? 0) }
            let totalActive = uploading + downloading
            let progress: Double
            if totalActive == 0 {
                peakTransferBytes = 0
                peakTransferFiles = 0
                progress = 1.0
            } else if bytesLeft > 0 {
                peakTransferBytes = max(peakTransferBytes, bytesLeft)
                progress = peakTransferBytes > 0 ? Double(peakTransferBytes - bytesLeft) / Double(peakTransferBytes) : 0.0
            } else {
                peakTransferFiles = max(peakTransferFiles, totalActive)
                progress = peakTransferFiles > 0 ? Double(peakTransferFiles - totalActive) / Double(peakTransferFiles) : 0.0
            }
            let firstAccount = accounts.first?.displayName ?? "Seafile"
            let title = uploading > 0 && downloading > 0 ? "Syncing files" : uploading > 0 ? "Uploading" : "Downloading"
            let detail = active.compactMap { $0.downloads?.line }.first ?? (Wording.count(totalActive, "file") + " remaining")
            SeafileTransferActivity.sync(
                accountName: firstAccount,
                activeCount: totalActive,
                title: title,
                detail: detail,
                progress: progress
            )
            #endif
            #if os(iOS) && canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        }
    }

    /// The menu bar item's label and help, with the overall state (findings 103, 148).
    /// The status item's VoiceOver label: the state the glyph shows (finding 159b).
    var menuLabel: String {
        ExtensionHealth.header(off: accounts.filter { extensionOff.contains($0.id) }.count, accounts: accounts.count)
            ?? menuBarState.title(needsALook: needsALookCount)
    }
    /// Signed out: no token in the keychain, or the extension's gate is closed (finding 91).
    func isSignedOut(_ account: AccountConfig) -> Bool {
        (try? credentials.read(account.credentialKey)) == nil || status[account.id]?.state == .signedOut
    }

    /// The account's status line; "Signed out" whenever it is, never "Up to date" (finding 91).
    func line(_ account: AccountConfig) -> String {
        if (try? credentials.read(account.credentialKey)) == nil { return "Signed out" }
        let base = status[account.id]?.line() ?? "Starting…"
        // what the app is uploading, in bytes the server accepted (honest progress)
        if let u = uploads.lines[account.id] { return base + " · " + u }
        return base
    }

    /// Only the listed accounts' items: the Needs a Look window shows exactly these rows (a status file
    /// left by a removed account counted before and had no row). Free Up Space's result row isn't one.
    var needsALookCount: Int { NeedsALookCount.count(accounts: accounts.map(\.id), status: status) }

    func client(for accountID: String) -> SeafileClient? {
        if let c = clients[accountID] { return c }
        guard let a = accounts.first(where: { $0.id == accountID }),
              let c = try? SignInFlow(transport: URLSessionTransport(), credentials: credentials).restore(a) else { return nil }
        clients[accountID] = c
        return c
    }

    // MARK: onboarding

    func inspect(_ account: AccountConfig) async throws -> SignInFlow.ServerSummary {
        try await SignInFlow(transport: URLSessionTransport(), credentials: credentials).inspect(account)
    }

    /// Folder names in ~/Library/CloudStorage (finding 93b: a leftover folder makes a domain add fail with
    /// 516). Empty when it can't be read.
    static func cloudStorageFolders() -> [String] {
        #if os(macOS) || os(Linux)
        // the real home, not the sandbox container's
        let home = URL(fileURLWithPath: getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory())
        return (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library/CloudStorage").path)) ?? []
        #else
        return []
        #endif
    }

    /// Opens the onboarding window: for `account`, pre-filled to sign in again (finding 90); for nil, a
    /// new account (finding 89).
    func showSignIn(_ account: AccountConfig?) {
        if isPreview { return }
        signInAccount = account
        signInRequest += 1 // the form starts over each time (finding 138)
        show(WindowID.onboarding)
    }

    /// Bumped on every request to open the sign-in form, so the form clears even when it is already open.
    var signInRequest = 0

    /// Signs in and saves the account.
    /// - `again`: "Sign in…" for a stored account (finding 90). It always re-authenticates that account id:
    ///   the token goes to its slot and replaces the old one, the gate is opened, and its domain is
    ///   signalled. The new-account path never runs for it.
    /// - Otherwise the same server and user is still the stored account (AccountMatch). A new account
    ///   gets a name no other account or registered domain has (DomainNaming, findings 89 and 93) and is
    ///   kept only if its domain is added (NewAccount, finding 93).
    /// Returns the account as saved.
    @discardableResult
    func finishSignIn(_ typed: AccountConfig, password: String?, otpCode: String? = nil, trustDevice: Bool = false, again: AccountConfig? = nil) async throws -> AccountConfig {
        var account: AccountConfig
        let isNew: Bool
        if let again {
            // signing in again keeps the account's name, id, domain and token slot (findings 90, 98)
            account = again
            account.alternateURL = typed.alternateURL
            account.allowInsecureHTTPAlternate = typed.allowInsecureHTTPAlternate
            isNew = false
        } else {
            // Add account: an existing server and user changes nothing (99); a taken name is refused,
            // never replaced (93b). Decided before any sign-in.
            let reserved = await DomainController.registeredNames(excluding: Set(accounts.map(\.id)))
                .union(DomainNaming.namesFromFolders(Self.cloudStorageFolders()))
            switch AddAccount.check(typed, among: accounts, reserved: reserved, isSignedOut: { self.isSignedOut($0) }) {
            case .success(let a): account = a
            case .failure(let p): throw p
            }
            isNew = true
        }
        let flow = SignInFlow(transport: URLSessionTransport(), credentials: credentials)
        let client: SeafileClient
        do {
            if let password {
                client = try await flow.signIn(account, password: password, otpCode: otpCode, trustDevice: trustDevice)
            } else {
                let sso = self.sso
                defer { sso.close() } // also when sign-in fails or is cancelled (review finding 25)
                client = try await flow.signInWithSSO(account, endsWhenClosed: true) { url in await sso.open(url) } // 241
            }
        } catch { throw OnboardingFailure(.signIn, error) }
        // each step says what failed (finding 76): before, every failure read "Sign-in failed"
        do { try AppGroup.prepareSeal() } catch { throw OnboardingFailure(.keychain, error) } // before the account and its domain (finding 67)
        if isNew {
            // saved and added as one step: a failed add keeps no account and no token (finding 93)
            let saved = account
            try await NewAccount.commit(account, store: AppGroup.accounts,
                                        addDomain: { try await DomainController.add($0) },
                                        undoSignIn: { try? await flow.signOut(saved) },
                                        folder: { a in
                                            // the folder the system really made (Mac re-test 93b); logged so the Mac can check it
                                            let name = await DomainController.rootURL(a)?.lastPathComponent
                                            Self.log.notice("new domain folder: \(name ?? "unknown", privacy: .private)")
                                            return name
                                        },
                                        removeDomain: { a in _ = try? await DomainController.remove(a) })
            clients[account.id] = client
            reload()
            #if os(macOS) || os(Linux)
            applyLoginItem() // the checkbox is on screen now, under "Finish setting up" (finding 110)
            #endif
        } else {
            clients[account.id] = client
            do { try AppGroup.accounts.upsert(account) } catch { throw OnboardingFailure(.saveAccount, error) }
            reload()
            if await DomainController.state(account).registered == false {
                do { try await DomainController.add(account) } catch { throw OnboardingFailure(.addDomain, detail: Setup.addDomainDetail(error)) }
            }
            // the domain stays; the extension opens its gate and the system retries what failed with
            // notAuthenticated (finding 91)
            do { try AppGroup.inbox(account.id).post(.signedIn) } catch { Self.log.error("inbox: \(Redact.code(error), privacy: .public)"); problem = .inbox }
            await DomainController.signedIn(account)
            // shown signed in at once, not at the extension's next status write (finding 166)
            signedInAt[account.id] = Date()
            tokenRefused.remove(account.id)
            watcher.pollNow()
            readStatus()
        }
        if problem == .inbox || problem == .accounts { problem = nil }
        await checkSetup() // shows "Turn on Seafile in System Settings" while the new domain is off (finding 73)
        return account
    }

    func signOut(_ account: AccountConfig) async {
        if isPreview { return }
        do { try await SignInFlow(transport: URLSessionTransport(), credentials: credentials).signOut(account) }
        catch { Self.log.error("sign out: \(Redact.code(error), privacy: .public)"); problem = .signOut } // the server could not revoke the token
        clients[account.id] = nil
        // the extension and the app's watcher stop using the token they hold (finding 231)
        post(.signedOut, to: account)
        watcher.update(accounts.filter { (try? credentials.read($0.credentialKey)) != nil }, credentials: credentials)
        uploads.update(accounts.filter { (try? credentials.read($0.credentialKey)) != nil }, credentials: credentials)
    }

    /// Changes not uploaded yet, for the Remove confirmation (finding 119); nil when unknown.
    func pendingChanges(_ account: AccountConfig) -> Int? {
        let system = pendingActivity[account.id]?.safetyCount
        let journal = updateStatus[account.id]?.pendingUploads
        let count = max(system ?? 0, journal ?? 0)
        return count > 0 || (system != nil && journal != nil) ? count : nil
    }
    /// Items that couldn't be uploaded, for the same confirmation (272).
    func notUploaded(_ account: AccountConfig) -> Int {
        DomainFormat.unsynced(pendingUploads: 0, needsALook: status[account.id]?.needsALook ?? [])
    }

    /// Removes the account and its domain. The system keeps changes not yet uploaded in a folder it
    /// returns; that folder is kept and shown (finding 119: it was discarded).
    func remove(_ account: AccountConfig) async {
        if isPreview { return }
        // the account's folder, read before it goes: the kept files land in a dated folder beside it (272)
        let folder = await DomainController.rootURL(account)
        let since = Date()
        do {
            let url = try await DomainController.remove(account)
            // Apple documents neither the returned URL nor when the folder is filled: look a few times
            var outcome = RemovedAccount.outcome(url, accountFolder: folder, since: since)
            for _ in 0..<5 where outcome == .nothingKept {
                try? await Task.sleep(for: .seconds(1))
                outcome = RemovedAccount.outcome(url, accountFolder: folder, since: since)
            }
            removed = outcome
            Self.log.notice("\(outcome.logLine, privacy: .public) (returned \(url == nil ? "none" : "a URL", privacy: .public))")
        } catch { Self.log.error("remove domain: \(Redact.code(error), privacy: .public)") }
        do { try await SignInFlow(transport: URLSessionTransport(), credentials: credentials).signOut(account) }
        catch { Self.log.error("sign out on remove: \(Redact.code(error), privacy: .public)") }
        try? AppGroup.accounts.remove(account.id)
        clients[account.id] = nil
        reload()
    }

    func update(_ account: AccountConfig) {
        if isPreview { if let i = accounts.firstIndex(where: { $0.id == account.id }) { accounts[i] = account }; return }
        do {
            try account.validate()
            try AppGroup.accounts.upsert(account)
            try AppGroup.inbox(account.id).post(.setHiddenLibraries(account.hiddenLibraries.sorted()))
            try AppGroup.inbox(account.id).post(.setWritableShared(account.writableSharedLibraries.sorted())) // P0
            reload()
            clearProblem()
            Task { await DomainController.signal(account) }
        } catch { Self.log.error("update: \(Redact.code(error), privacy: .public)"); problem = .inbox }
    }

    // MARK: actions

    func post(_ c: AppCommand, to account: AccountConfig) {
        if isPreview { return }
        do { try AppGroup.inbox(account.id).post(c); if problem == .inbox { problem = nil } }
        catch { Self.log.error("inbox: \(Redact.code(error), privacy: .public)"); problem = .inbox }
        Task { await DomainController.signal(account) }
    }

    func syncNow() {
        for a in accounts { post(.syncNow, to: a) }
        pendingCheckedAt = .distantPast
        readStatus()
    }

    /// Pause Syncing / Resume Syncing (the menu's footer): no download or upload until Resume, also after
    /// a restart. The flag file is the switch (the extensions read it at every request and every second);
    /// the app's own uploads stop at once; each domain is disconnected from the system for the time being.
    func setPaused(_ on: Bool) {
        if isPreview { paused = on; return }
        do { try pause.set(on) } catch {
            Self.log.error("pause: flag not written: \(Redact.code(error), privacy: .public)")
            problem = AppProblem("Seafile couldn't \(on ? "pause" : "resume"). Try again.")
            return
        }
        paused = on
        Self.log.notice("\(on ? "paused" : "resumed", privacy: .public) from the menu")
        let list = accounts
        Task {
            await uploads.setPaused(on)
            for a in list { await DomainController.setPaused(a, on) }
            readStatus()
        }
    }

    /// Free Up Space for one account: the local copies of its libraries go (NSFileProviderManager.evictItem,
    /// recursive); what is pinned, not yet uploaded or open stays. Progress shows in the panel while it
    /// runs; the outcome goes to a notification at once and to a result row that stays until closed.
    /// Only a run that freed nothing is a problem (Mac results for 081c225: a 23-of-24 run showed as a
    /// warning, found only when the panel was opened again).
    func freeUpSpace(_ account: AccountConfig) {
        if isPreview { return }
        guard freeingSpace[account.id] == nil else { return }
        let id = account.id
        freeingSpace[id] = "Freeing up space…"
        spaceResult = nil
        Task {
            defer { freeingSpace[id] = nil }
            let hidden = Set(account.hiddenLibraries)
            let libs = await libraries(for: account, writableOnly: false).filter { !hidden.contains($0.id.value) }
            guard !libs.isEmpty else { problem = AppProblem("Seafile couldn't list the libraries to free up. Try again when the server can be reached."); return }
            let before = Self.availableBytes()
            var summary = await DomainController.evict(libs.map { (ItemID.library($0.id), $0.name) }, in: account) { [weak self] done, total in
                self?.freeingSpace[id] = EvictionSummary.progressLine(done: done, total: total)
            }
            // eviction can finish just after the call returns
            try? await Task.sleep(for: .seconds(1))
            if let before, let after = Self.availableBytes() { summary.bytesFreed = after - before }
            // counted as the row counts them: freed whole, and the ones that kept items (f3a5357 logged 24 of 24)
            Self.log.notice("free up space: \(summary.fullyFreed, privacy: .public) of \(summary.libraries.count, privacy: .public) libraries freed whole, \(summary.kept.count, privacy: .public) kept items, level \(summary.level.rawValue, privacy: .public)")
            if summary.extensionOff { noteExtension(off: extensionOff.union([id])); await checkSetup() }
            if summary.level == .problem { problem = AppProblem(summary.sentence, action: summary.extensionOff ? .openFileProviderSettings : nil,
                                                                button: summary.extensionOff ? "Open System Settings" : nil) }
            else { spaceResult = SpaceResult(accountID: id, level: summary.level, text: summary.sentence) }
            notifier.spaceFreed(summary.notice(accountID: id))
        }
    }

    /// Free space for important use on the home volume, where the domains live.
    static func availableBytes() -> Int64? {
        DiskReading.of(URL(fileURLWithPath: NSHomeDirectory()))?.available
    }

    /// Local cache and state directory size for an account (in bytes).
    func localCacheBytes(for account: AccountConfig) async -> Int64 {
        #if DEBUG
        if isPreview { return 48_200_000 }
        #endif
        let stateDir = AppGroup.stateDirectory(account.id)
        return await Task.detached(priority: .utility) {
            DiskReading.directorySize(at: stateDir)
        }.value
    }

    func openInFinder(_ account: AccountConfig) {
        if isPreview { return }
        #if os(macOS) || os(Linux)
        Task { if let u = await DomainController.rootURL(account) { Self.openFolder(u) } }
        #elseif os(iOS)
        PlatformOpen.filesApp()
        #endif
    }

    #if os(macOS) || os(Linux)
    /// The root URL from getUserVisibleURL is security-scoped: a sandboxed app that opens it without
    /// starting access gets Finder's "does not have permission to open" alert (Mac check, 2026-12-19).
    static func openFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let opened = NSWorkspace.shared.open(url)
        log.notice("open in finder: scoped \(scoped, privacy: .public) opened \(opened, privacy: .public)")
    }
    #endif

    func openInBrowser(_ account: AccountConfig) { if !isPreview { PlatformOpen.url(account.primaryURL) } }

    func perform(_ action: NeedsALookItem.Action, on item: NeedsALookItem, account: AccountConfig) {
        if isPreview { return }
        // public, no names: whether a press reached the model (finding 267, VERIFY 136)
        Self.log.notice("needs a look: \(action.rawValue, privacy: .public) on \(item.id, privacy: .public) pressed")
        switch action {
        // Both clear the item; Don't Upload is confirmed by the view first (finding 123).
        case .dismiss, .markResolved, .dontUpload: post(.dismiss(needsALookID: item.id), to: account)
        case .retry: post(.retry(needsALookID: item.id), to: account)
        case .signIn: showSignIn(account)
        case .openInBrowser:
            if let repo = item.itemID.flatMap({ ItemID(raw: $0).libraryRepo }) {
                PlatformOpen.url(WebLinks.url(server: account.primaryURL, repo: repo, libraryName: item.library, path: "/", kind: .library) ?? account.primaryURL)
            } else { PlatformOpen.url(account.primaryURL) }
        case .revealInFinder:
            if let id = item.itemID { reveal(id, in: account) }
        case .freeUpSpace: freeUpSpace(account)
        }
    }

    func reveal(_ itemID: String, in account: AccountConfig) {
        if isPreview { return }
        Task {
            if let u = await DomainController.url(for: itemID, in: account) { PlatformOpen.reveal(u) }
        }
    }

    /// A library's trash on the website, where deleted files are restored (finding 133).
    func openTrash(_ library: Library, account: AccountConfig) {
        if isPreview { return }
        PlatformOpen.url(WebLinks.trashURL(server: account.primaryURL, repo: library.id) ?? account.primaryURL)
    }

    // MARK: import

    #if os(macOS) || os(Linux)
    var pendingImportFolder: URL?

    func beginImport(folder: URL? = nil) {
        if isPreview { return }
        if let folder {
            pendingImportFolder = folder
            show(WindowID.importFolder)
            return
        }
        // the open panel came up behind Finder (finding 172): the same activation as our windows first
        NSApplication.shared.activate()
        Task { @MainActor in
            await Activation.bringForward("import-panel") { nil }
            Self.log.notice("import panel: opening (active=\(NSApplication.shared.isActive))")
            pendingImportFolder = imports.chooseFolder()
            Self.log.notice("import panel: \(self.pendingImportFolder == nil ? "cancelled" : "chose a folder", privacy: .public)")
            if pendingImportFolder != nil { show(WindowID.importFolder) }
        }
    }
    #endif

    /// Libraries for the import picker (writable only) or for Settings (all, encrypted ones too: 248).
    func libraries(for account: AccountConfig, writableOnly: Bool = true) async -> [Library] {
        (try? await loadLibraries(for: account, writableOnly: writableOnly)) ?? []
    }

    struct NotSignedIn: Error {}

    /// Throws when signed out (NotSignedIn) or when the list can't be read (finding 120 shows each).
    func loadLibraries(for account: AccountConfig, writableOnly: Bool) async throws -> [Library] {
        #if DEBUG
        if isPreview {
            if isSignedOut(account) { throw NotSignedIn() }
            if previewLibraryFailure.contains(account.id) { throw URLError(.cannotConnectToHost) }
            if previewLibrarySlow.contains(account.id) { try await Task.sleep(for: .seconds(3600)) }
            return Library.choices(previewLibraries[account.id] ?? [], writableOnly: writableOnly)
        }
        #endif
        guard let c = client(for: account.id) else { throw NotSignedIn() }
        return Library.choices(try await c.libraries(), writableOnly: writableOnly)
    }

    /// True when the derived AES key for an encrypted library is saved in Keychain.
    func isLibraryUnlocked(_ repoID: RepoID) -> Bool {
        ((try? credentials.read(SeafileCrypt.keychainKey(repoID: repoID))) ?? nil) != nil
    }

    /// Verifies an encrypted library password locally against `magic` and `random_key`, then saves the
    /// derived `(version, key, iv)` JSON in Keychain. Never sends the password to the server.
    func unlockEncryptedLibrary(_ library: Library, account: AccountConfig, password: String) async throws {
        #if DEBUG
        if isPreview { return }
        #endif
        guard let c = client(for: account.id) else { throw NotSignedIn() }
        guard let info = try await c.encryptedRepoInfo(library.id) else { return }
        if !info.magic.isEmpty {
            let valid = try SeafileCrypt.verifyPassword(
                password,
                repoID: library.id.value,
                magic: info.magic,
                version: info.encVersion,
                repoSalt: info.salt
            )
            guard valid else { throw SeafileCryptError.wrongPassword }
        }
        let crypt: SeafileCrypt
        if !info.randomKey.isEmpty {
            crypt = try SeafileCrypt.decryptRepoKey(
                password: password,
                randomKey: info.randomKey,
                version: info.encVersion,
                repoSalt: info.salt
            )
        } else {
            let (key, iv) = try SeafileCrypt.deriveKey(
                data: Data(password.utf8),
                version: info.encVersion,
                repoSalt: info.salt
            )
            crypt = SeafileCrypt(version: info.encVersion, key: key, iv: iv)
        }
        let data = try JSONEncoder().encode(crypt)
        guard let json = String(data: data, encoding: .utf8) else {
            throw SeafileCryptError.invalidHex
        }
        try credentials.write(SeafileCrypt.keychainKey(repoID: library.id), json)
        Task { _ = await DomainController.signalRoot(account) }
    }

    /// Removes the saved decryption key for an encrypted library from Keychain.
    func lockEncryptedLibrary(_ repoID: RepoID, account: AccountConfig? = nil) {
        try? credentials.delete(SeafileCrypt.keychainKey(repoID: repoID))
        if let account {
            Task { _ = await DomainController.signalRoot(account) }
        }
    }

    /// Server storage usage and quota for an account; nil when signed out or unavailable.
    func fetchStorage(for account: AccountConfig) async -> SeafileClient.AccountStorageInfo? {
        #if DEBUG
        if isPreview {
            guard !isSignedOut(account) else { return nil }
            return previewStorage[account.id]
        }
        #endif
        guard !isSignedOut(account), let c = client(for: account.id) else { return nil }
        return try? await c.accountStorage()
    }

    /// Recent change events from the server's activity feed (empty if events are disabled or signed out).
    func fetchActivities(for account: AccountConfig, limit: Int = 20) async -> [ServerActivityEvent] {
        #if DEBUG
        if isPreview { return [] }
        #endif
        guard !isSignedOut(account), let c = client(for: account.id) else { return [] }
        return (try? await c.serverActivities(page: 1, perPage: limit)) ?? []
    }

    /// Searches files and folders across visible libraries of an account.
    func searchAllLibraries(for account: AccountConfig, query: String) async -> [LibrarySearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSignedOut(account) else { return [] }
        #if DEBUG
        if isPreview { return [] }
        #endif
        guard let c = client(for: account.id) else { return [] }
        let libs = (try? await c.libraries())?.filter { !account.hiddenLibraries.contains($0.id.value) && !$0.encrypted } ?? []
        var hits: [LibrarySearchResult] = []
        await withTaskGroup(of: [LibrarySearchResult].self) { group in
            for lib in libs.prefix(12) {
                group.addTask {
                    (try? await c.searchFiles(in: lib, query: trimmed)) ?? []
                }
            }
            for await batch in group {
                hits.append(contentsOf: batch)
            }
        }
        return hits.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    /// Makes a library on the server (finding 205: the only place one is made) and tells the extension.
    func createLibrary(named name: String, description: String? = nil, password: String? = nil, for account: AccountConfig) async throws {
        if isPreview { return }
        guard let c = client(for: account.id) else { throw NotSignedIn() }
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await c.createLibrary(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: trimmedDesc?.isEmpty == true ? nil : trimmedDesc,
            password: password?.isEmpty == true ? nil : password
        )
        post(.refreshLibraries, to: account) // Finder shows it now, not at the next 5-minute refresh
    }

    /// Top-level folders of a library, for the import destination pop-up (finding 127).
    func topFolders(_ library: Library, account: AccountConfig) async -> [String] {
        if isPreview { return ["Documents", "Photos", "Projects"] }
        guard let c = client(for: account.id) else { return [] }
        return ((try? await c.listDirectory(library.id, path: "/")) ?? []).filter(\.isDirectory).map(\.name)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    #if os(macOS) || os(Linux)
    func startImport(account: AccountConfig, library: Library, destination: String) {
        if isPreview { return }
        guard let folder = pendingImportFolder, let c = client(for: account.id) else { return }
        do { try imports.start(folder: folder, account: account, client: c, library: library, destination: destination) }
        catch { Self.log.error("import: \(Redact.code(error), privacy: .public)"); problem = .importFailed(ImportText.reason(error)) }
        pendingImportFolder = nil
    }
    #endif

    // MARK: diagnostics

    func diagnosticsReport() -> String {
        var lines = ["seafile-provider diagnostics", "generated: \(Date())",
                     "app: \(BuildInfo.current.line)  user agent: \(BuildInfo.current.userAgent)"]
        #if (os(macOS) || os(Linux)) && !APP_STORE
        lines.append(Updater.diagnosticsLine(self)) // Updater.swift
        #endif
        lines.append("\(HostPlatform.current.osName): \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("")
        for a in accounts {
            lines.append("account \(a.displayName) (\(a.id))")
            lines.append("  primary: \(a.primaryURL.host ?? "?")  alternate: \(a.alternateURL?.host ?? "none")")
            if let s = status[a.id] {
                lines.append("  state: \(s.state.rawValue)  pending: \(s.pendingUploads)  push: \(s.pushConnected)")
                lines.append("  endpoint: \(s.endpoint ?? "?")  route: \(s.path?.summary ?? "?")  probes: \(s.path?.probeMillis ?? [:])")
                lines.append("  needs a look: \(s.needsALook.count)  updated: \(s.updated)")
                // the journal by state and each open or failed write (finding 204)
                lines.append(contentsOf: s.journal?.lines ?? ["  journal: not in this status file (older extension)"])
            } else { lines.append("  no status from the extension yet") }
        }
        return lines.joined(separator: "\n")
    }
}

extension Notification.Name {
    /// object: the WindowID to open (WindowRouter).
    static let showWindow = Notification.Name("seafile-provider.showWindow")
}
