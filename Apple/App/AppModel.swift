/// The app's state: accounts, their status (read from the extension's status files), sign-in, imports.
/// The app never syncs files itself: the extension does. The app signs in, shows status and runs imports.
@MainActor @Observable
final class AppModel {
    var accounts: [AccountConfig] = []
    var status: [String: StatusSnapshot] = [:]
    var lastError: String?
    let imports = ImportController()
    let credentials: any CredentialStore = KeychainCredentialStore()
    @ObservationIgnored private var refresher: Task<Void, Never>?
    @ObservationIgnored private var clients: [String: SeafileClient] = [:]
    @ObservationIgnored let sso = SSOSession()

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
            self.imports.resumeUnfinished { self.client(for: $0) }
        }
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
        if accounts.count == 1, let a = accounts.first { return status[a.id]?.line() ?? "Starting…" }
        let look = needsALookCount
        return look > 0 ? "\(look) item\(look == 1 ? "" : "s") need a look" : "\(accounts.count) accounts"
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

    func finishSignIn(_ account: AccountConfig, password: String?) async throws {
        let flow = SignInFlow(transport: URLSessionTransport(), credentials: credentials)
        let client: SeafileClient
        if let password {
            client = try await flow.signIn(account, password: password)
        } else {
            let sso = self.sso
            defer { sso.close() } // also when sign-in fails or is cancelled (review finding 25)
            client = try await flow.signInWithSSO(account) { url in await sso.open(url) }
        }
        clients[account.id] = client
        try AppGroup.prepareSeal() // the seal exists before the account is written and its domain registered (finding 67)
        try AppGroup.accounts.upsert(account)
        reload()
        try await DomainController.add(account)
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
        case .signIn: NotificationCenter.default.post(name: .showOnboarding, object: nil)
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
