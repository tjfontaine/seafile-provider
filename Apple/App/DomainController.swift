/// File Provider domains: one per account. Adding the domain makes Finder show "Seafile – <name>" under
/// Locations; removing it removes the local replica (files not yet uploaded are kept by the system).
enum DomainController {
    static func add(_ account: AccountConfig) async throws {
        let d = account.domain
        configure(d)
        try await NSFileProviderManager.add(d)
    }

    /// `NSFileProviderDomain.supportsStringSearchRequest` (macOS 26): lets Finder and
    /// Spotlight search the server through the extension's NSFileProviderSearching conformance.
    static func configure(_ d: NSFileProviderDomain) {
        d.supportsStringSearchRequest = true
        // no trash syncing: deletes go to the library's own trash on the server (finding 75)
        d.supportsSyncingTrash = ProviderContainers.syncsTrash
    }

    /// Whether the account's domain is registered, and whether the person turned it on in System Settings
    /// (a new domain starts off; every call then fails with domainDisabled, finding 73). nil: unknown.
    static func state(_ account: AccountConfig) async -> (registered: Bool?, enabled: Bool?) {
        guard let all = try? await NSFileProviderManager.domains() else { return (nil, nil) }
        guard let d = all.first(where: { $0.identifier.rawValue == account.id }) else { return (false, nil) }
        return (true, d.userEnabled)
    }

    /// Signing out: edits not yet uploaded are kept by the system (it returns where it put them).
    @discardableResult
    static func remove(_ account: AccountConfig) async throws -> URL? {
        try await NSFileProviderManager.remove(account.domain, mode: .preserveDirtyUserData)
    }

    /// Makes sure every account has its domain (after an update or a reset). A domain is removed only
    /// when its account is positively gone (DomainReconcile), and then with its unsynced edits kept.
    /// `accounts` is nil when the accounts file could not be read: then nothing is removed.
    static func reconcile(_ accounts: [AccountConfig]?) async {
        guard let have = try? await NSFileProviderManager.domains() else { return }
        let plan = DomainReconcile.plan(registered: Set(have.map(\.identifier.rawValue)), accounts: accounts)
        for a in accounts ?? [] where plan.add.contains(a.id) { try? await add(a) }
        for d in have where plan.remove.contains(d.identifier.rawValue) {
            _ = try? await NSFileProviderManager.remove(d, mode: .preserveDirtyUserData)
        }
    }

    static func signal(_ account: AccountConfig) async {
        try? await NSFileProviderManager(for: account.domain)?.signalEnumerator(for: .workingSet)
    }

    /// The folder Finder shows for the account's root.
    static func rootURL(_ account: AccountConfig) async -> URL? {
        try? await NSFileProviderManager(for: account.domain)?.getUserVisibleURL(for: .rootContainer)
    }

    static func url(for item: String, in account: AccountConfig) async -> URL? {
        try? await NSFileProviderManager(for: account.domain)?.getUserVisibleURL(for: NSFileProviderItemIdentifier(rawValue: item))
    }

    /// Tells the system the extension's state was reset (for example after "Reset local state" in Diagnostics).
    static func reimport(_ account: AccountConfig) async throws {
        try await NSFileProviderManager(for: account.domain)?.reimportItems(below: .rootContainer)
    }
}
