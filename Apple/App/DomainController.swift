/// File Provider domains: one per account. Adding the domain makes Finder show "Seafile – <name>" under
/// Locations; removing it removes the local replica (files not yet uploaded are kept by the system).
enum DomainController {
    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "domain")

    static func add(_ account: AccountConfig) async throws {
        let d = account.domain
        configure(d)
        try await NSFileProviderManager.add(d)
        // made with the current properties: nothing to upgrade at the next launch (finding 82)
        UserDefaults.standard.set(DomainFormat.current, forKey: DomainFormat.key(account.id))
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

    /// Brings domains made by an older build up to date, once per format (finding 82; DomainFormat in
    /// Core decides). The gentlest step first: `add` again with the current properties (the domain stays
    /// on and keeps its files), then `reimportItems(below: .rootContainer)`, which re-matches every item
    /// (createItem with mayAlreadyExist: same content or a name with no local content is the existing
    /// item) and so clears what an older build left half-fetched (finding 78's photo.png). Apple does not
    /// say whether `add` changes the properties of a domain that exists; if the registered domain still
    /// reports trash syncing at the next launch, it is removed (edits not yet uploaded kept) and added
    /// again, once, and the person is asked to turn it back on (Setup notices, finding 73).
    /// VERIFY-ON-MAC (handoff VERIFY 38).
    static func upgrade(_ accounts: [AccountConfig]?) async {
        guard let accounts, let have = try? await NSFileProviderManager.domains() else { return }
        let defaults = UserDefaults.standard
        for a in accounts {
            let key = DomainFormat.key(a.id), resetKey = DomainFormat.escalatedKey(a.id)
            let registered = have.first { $0.identifier.rawValue == a.id }
            let stored = defaults.object(forKey: key) as? Int
            let steps = DomainFormat.plan(registered: registered != nil, stored: stored, escalated: defaults.bool(forKey: resetKey),
                                          registeredSyncsTrash: registered?.supportsSyncingTrash)
            var ok = true
            for step in steps {
                do {
                    switch step {
                    case .reAdd: try await add(a)
                    case .reimport: try await reimport(a)
                    case .removeAndAdd:
                        _ = try await remove(a)
                        try await add(a)
                        defaults.set(true, forKey: resetKey)
                    }
                    log.info("domain upgrade: \(step.rawValue, privacy: .public) done")
                } catch {
                    ok = false
                    log.error("domain upgrade: \(step.rawValue, privacy: .public) failed: \(Redact.code(error), privacy: .public)")
                    break
                }
            }
            // tried again at the next launch if a step failed (add records the current format itself)
            defaults.set(ok ? DomainFormat.current : (stored ?? 1), forKey: key)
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
