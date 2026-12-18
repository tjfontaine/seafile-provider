/// File Provider domains: one per account. Adding the domain makes Finder show "Seafile – <name>" under
/// Locations; removing it removes the local replica (files not yet uploaded are kept by the system).
enum DomainController {
    static func add(_ account: AccountConfig) async throws {
        let d = account.domain
        configure(d)
        try await NSFileProviderManager.add(d)
    }

    /// VERIFY-ON-MAC: `NSFileProviderDomain.supportsStringSearchRequest` (macOS 26): lets Finder and
    /// Spotlight search the server through the extension's NSFileProviderSearching conformance.
    static func configure(_ d: NSFileProviderDomain) {
        d.supportsStringSearchRequest = true
    }

    static func remove(_ account: AccountConfig) async throws {
        try await NSFileProviderManager.remove(account.domain)
    }

    static func registeredIDs() async -> Set<String> {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        return Set(domains.map(\.identifier.rawValue))
    }

    /// Makes sure every account has its domain (after an update or a reset) and no stale domain is left.
    static func reconcile(_ accounts: [AccountConfig]) async {
        let have = await registeredIDs()
        for a in accounts where !have.contains(a.id) { try? await add(a) }
        let wanted = Set(accounts.map(\.id))
        for id in have where !wanted.contains(id) {
            try? await NSFileProviderManager.remove(NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: id), displayName: id))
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
