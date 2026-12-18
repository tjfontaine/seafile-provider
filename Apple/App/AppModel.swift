/// The app's state: accounts, their status (read from the extension's status files), sign-in, imports.
/// The app never syncs files itself: the extension does. The app signs in, shows status and runs imports.
@MainActor @Observable
final class AppModel {
    var accounts: [AccountConfig] = []
    var status: [String: StatusSnapshot] = [:]
    var lastError: String?
    /// What each account still needs from the person (findings 73, 76): turn it on in System Settings,
    /// approve the login item, sign in again.
    var notices: [String: [SetupNotice]] = [:]
    var startAtLogin: Bool = LoginItem.wanted
    let imports = ImportController()
    @ObservationIgnored let watcher = AppWatcher()
    @ObservationIgnored private var enabledSince: [String: Date] = [:]
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    let credentials: any CredentialStore = KeychainCredentialStore()
    @ObservationIgnored private var refresher: Task<Void, Never>?
    @ObservationIgnored private var clients: [String: SeafileClient] = [:]
    @ObservationIgnored let sso = SSOSession()
    /// The account the onboarding window signs in again, pre-filled (finding 90); nil: a new account.
    var signInAccount: AccountConfig?

    init() {
        if let problem = AppGroup.setupProblem {
            lastError = problem // shown instead of running against a container the extension can't see (finding 51)
            return
        }
        do { try AppGroup.prepareSeal() } catch {
            // no seal, no domains: the extensions would refuse every file anyway (finding 67)
            lastError = "Can't set up the shared keychain item: \(Redact.error(error))"
            return
        }
        reload()
        refresher = Task { [weak self] in
            while !Task.isCancelled {
                self?.readStatus()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await DomainController.reconcile(try? AppGroup.accounts.loadIfPresent())
            await DomainController.upgrade(try? AppGroup.accounts.loadIfPresent()) // older domains (finding 82)
            self.reload() // names may have followed their domains (finding 99)
            self.imports.resumeUnfinished { self.client(for: $0) }
            do { try LoginItem.apply() } catch { self.lastError = "\(error)" } // on by default (finding 72)
            await self.checkSetup()
        }
        // the person may have just turned the domain on in System Settings: look again (finding 73)
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.checkSetup() }
                self.watcher.pollNow()
            }
        }
        Task { [weak self] in // and every 10 s while something is still missing
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                if self.notices.values.contains(where: { !$0.isEmpty }) || self.enabledSince.count < self.accounts.count { await self.checkSetup() }
            }
        }
    }

    /// Reads each domain's state, the login item and the extension's status, and updates `notices`.
    func checkSetup() async {
        var out: [String: [SetupNotice]] = [:]
        for a in accounts {
            let (registered, enabled) = await DomainController.state(a)
            if enabled == true, enabledSince[a.id] == nil { enabledSince[a.id] = Date() }
            if enabled == false { enabledSince[a.id] = nil }
            let signedIn = (try? credentials.read(a.credentialKey)) != nil && status[a.id]?.state != .signedOut
            let facts = Setup.Facts(signedIn: signedIn, domainRegistered: registered, userEnabled: enabled,
                                    extensionReported: status[a.id] != nil,
                                    enabledFor: enabledSince[a.id].map { Date().timeIntervalSince($0) })
            out[a.id] = Setup.notices(facts, startAtLogin: startAtLogin, loginItem: LoginItem.state)
        }
        if out != notices { notices = out }
        watcher.update(accounts.filter { (try? credentials.read($0.credentialKey)) != nil }, credentials: credentials)
    }

    func perform(_ action: SetupAction, account: AccountConfig) {
        switch action {
        case .openFileProviderSettings: if let u = URL(string: Setup.fileProviderSettingsURL) { NSWorkspace.shared.open(u) }
        case .openLoginItemsSettings: SMAppService.openSystemSettingsLoginItems()
        case .signIn: showSignIn(account)
        case .addDomainAgain:
            Task {
                do { try await DomainController.add(account) } catch { lastError = OnboardingFailure(.addDomain, error).description }
                await checkSetup()
            }
        }
    }

    func setStartAtLogin(_ on: Bool) {
        startAtLogin = on
        LoginItem.wanted = on
        do { try LoginItem.apply() } catch { lastError = "\(error)" }
        Task { await checkSetup() }
    }

    func reload() {
        do { accounts = try AppGroup.accounts.load() } catch { lastError = "Can't read accounts: \(Redact.error(error))" }
        readStatus()
    }

    func readStatus() {
        var s: [String: StatusSnapshot] = [:]
        for a in accounts { s[a.id] = AppGroup.status(a.id).read() }
        if s != status { status = s }
    }

    /// Menu bar summary across accounts.
    var menuLine: String {
        guard !accounts.isEmpty else { return "Not set up" }
        if accounts.count == 1, let a = accounts.first { return line(a) }
        let look = needsALookCount
        return look > 0 ? Wording.needsALook(look) : Wording.count(accounts.count, "account") // finding 92
    }

    /// Signed out: no token in the keychain, or the extension's gate is closed (finding 91).
    func isSignedOut(_ account: AccountConfig) -> Bool {
        (try? credentials.read(account.credentialKey)) == nil || status[account.id]?.state == .signedOut
    }

    /// The account's status line; "Signed out" whenever it is, never "Up to date" (finding 91).
    func line(_ account: AccountConfig) -> String {
        if (try? credentials.read(account.credentialKey)) == nil { return "Signed out" }
        return status[account.id]?.line() ?? "Starting…"
    }

    var needsALookCount: Int { status.values.reduce(0) { $0 + $1.needsALook.count } }

    var symbolName: String {
        let states = status.values.map(\.state)
        if accounts.isEmpty || states.contains(.signedOut) { return "exclamationmark.icloud" }
        if states.contains(.offline) { return "icloud.slash" }
        if needsALookCount > 0 { return "exclamationmark.icloud" }
        if states.contains(.syncing) { return "arrow.triangle.2.circlepath.icloud" }
        return "checkmark.icloud"
    }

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
        // the real home, not the sandbox container's
        let home = URL(fileURLWithPath: getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory())
        return (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library/CloudStorage").path)) ?? []
    }

    /// Opens the onboarding window: for `account`, pre-filled to sign in again (finding 90); for nil, a
    /// new account (finding 89).
    func showSignIn(_ account: AccountConfig?) {
        signInAccount = account
        NotificationCenter.default.post(name: .showOnboarding, object: nil)
    }

    /// Signs in and saves the account.
    /// - `again`: "Sign in…" for a stored account (finding 90). It always re-authenticates that account id:
    ///   the token goes to its slot and replaces the old one, the gate is opened, and its domain is
    ///   signalled. The new-account path never runs for it.
    /// - Otherwise the same server and user is still the stored account (AccountMatch). A new account
    ///   gets a name no other account or registered domain has (DomainNaming, findings 89 and 93) and is
    ///   kept only if its domain is added (NewAccount, finding 93).
    /// Returns the account as saved.
    @discardableResult
    func finishSignIn(_ typed: AccountConfig, password: String?, again: AccountConfig? = nil) async throws -> AccountConfig {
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
                client = try await flow.signIn(account, password: password)
            } else {
                let sso = self.sso
                defer { sso.close() } // also when sign-in fails or is cancelled (review finding 25)
                client = try await flow.signInWithSSO(account) { url in await sso.open(url) }
            }
        } catch { throw OnboardingFailure(.signIn, error) }
        // each step says what failed (finding 76): before, every failure read "Sign-in failed"
        do { try AppGroup.prepareSeal() } catch { throw OnboardingFailure(.keychain, error) } // before the account and its domain (finding 67)
        if isNew {
            // saved and added as one step: a failed add keeps no account and no token (finding 93)
            let saved = account
            try await NewAccount.commit(account, store: AppGroup.accounts,
                                        addDomain: { try await DomainController.add($0) },
                                        undoSignIn: { try? await flow.signOut(saved) })
            clients[account.id] = client
            reload()
        } else {
            clients[account.id] = client
            do { try AppGroup.accounts.upsert(account) } catch { throw OnboardingFailure(.saveAccount, error) }
            reload()
            if await DomainController.state(account).registered == false {
                do { try await DomainController.add(account) } catch { throw OnboardingFailure(.addDomain, detail: Setup.addDomainDetail(error)) }
            }
            // the domain stays; the extension opens its gate and the system retries what failed with
            // notAuthenticated (finding 91)
            do { try AppGroup.inbox(account.id).post(.signedIn) } catch { lastError = Redact.error(error) }
            await DomainController.signedIn(account)
        }
        await checkSetup() // shows "Turn on Seafile in System Settings" while the new domain is off (finding 73)
        return account
    }

    func signOut(_ account: AccountConfig) async {
        do { try await SignInFlow(transport: URLSessionTransport(), credentials: credentials).signOut(account) }
        catch { lastError = Redact.error(error) } // tells the person when the server could not revoke the token
        clients[account.id] = nil
        await DomainController.signal(account)
    }

    func remove(_ account: AccountConfig) async {
        _ = try? await DomainController.remove(account)
        do { try await SignInFlow(transport: URLSessionTransport(), credentials: credentials).signOut(account) }
        catch { lastError = Redact.error(error) }
        try? AppGroup.accounts.remove(account.id)
        clients[account.id] = nil
        reload()
    }

    func update(_ account: AccountConfig) {
        do {
            try account.validate()
            try AppGroup.accounts.upsert(account)
            try AppGroup.inbox(account.id).post(.setHiddenLibraries(account.hiddenLibraries.sorted()))
            reload()
            Task { await DomainController.signal(account) }
        } catch { lastError = Redact.error(error) }
    }

    // MARK: actions

    func post(_ c: AppCommand, to account: AccountConfig) {
        do { try AppGroup.inbox(account.id).post(c) } catch { lastError = Redact.error(error) }
        Task { await DomainController.signal(account) }
    }

    func syncNow() { for a in accounts { post(.syncNow, to: a) } }

    func openInFinder(_ account: AccountConfig) {
        Task { if let u = await DomainController.rootURL(account) { NSWorkspace.shared.open(u) } }
    }

    func openInBrowser(_ account: AccountConfig) { NSWorkspace.shared.open(account.primaryURL) }

    func perform(_ action: NeedsALookItem.Action, on item: NeedsALookItem, account: AccountConfig) {
        switch action {
        case .dismiss: post(.dismiss(needsALookID: item.id), to: account)
        case .retry: post(.retry(needsALookID: item.id), to: account)
        case .signIn: showSignIn(account)
        case .openInBrowser:
            if let repo = item.itemID.flatMap({ ItemID(raw: $0).libraryRepo }) {
                NSWorkspace.shared.open(WebLinks.url(server: account.primaryURL, repo: repo, libraryName: item.library, path: "/", kind: .library) ?? account.primaryURL)
            } else { NSWorkspace.shared.open(account.primaryURL) }
        case .revealInFinder:
            Task {
                if let id = item.itemID, let u = await DomainController.url(for: id, in: account) {
                    NSWorkspace.shared.activateFileViewerSelecting([u])
                }
            }
        }
    }

    // MARK: import

    var pendingImportFolder: URL?

    func beginImport(folder: URL? = nil) {
        pendingImportFolder = folder ?? imports.chooseFolder()
        if pendingImportFolder != nil { NotificationCenter.default.post(name: .showImport, object: nil) }
    }

    /// Libraries for the import picker (writable only) or for Settings (everything but encrypted ones).
    func libraries(for account: AccountConfig, writableOnly: Bool = true) async -> [Library] {
        guard let c = client(for: account.id) else { return [] }
        return ((try? await c.libraries()) ?? []).filter { !$0.encrypted && (!writableOnly || !$0.isReadOnly) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func startImport(account: AccountConfig, library: Library, destination: String) {
        guard let folder = pendingImportFolder, let c = client(for: account.id) else { return }
        do { try imports.start(folder: folder, account: account, client: c, library: library, destination: destination) }
        catch { lastError = "Can't import: \(Redact.error(error))" }
        pendingImportFolder = nil
    }

    // MARK: diagnostics

    func diagnosticsReport() -> String {
        var lines = ["seafile-provider diagnostics", "generated: \(Date())", ""]
        for a in accounts {
            lines.append("account \(a.displayName) (\(a.id))")
            lines.append("  primary: \(a.primaryURL.host ?? "?")  alternate: \(a.alternateURL?.host ?? "none")")
            if let s = status[a.id] {
                lines.append("  state: \(s.state.rawValue)  pending: \(s.pendingUploads)  push: \(s.pushConnected)")
                lines.append("  endpoint: \(s.endpoint ?? "?")  route: \(s.path?.summary ?? "?")  probes: \(s.path?.probeMillis ?? [:])")
                lines.append("  needs a look: \(s.needsALook.count)  updated: \(s.updated)")
            } else { lines.append("  no status from the extension yet") }
        }
        return lines.joined(separator: "\n")
    }
}

extension Notification.Name {
    static let showOnboarding = Notification.Name("seafile-provider.showOnboarding")
    static let showImport = Notification.Name("seafile-provider.showImport")
}
