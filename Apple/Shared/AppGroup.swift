/// Identifiers shared by the app and its extensions. The App Group, keychain group and bundle prefix come
/// from Info.plist (set from Config/Signing.xcconfig), so no team id or bundle prefix is hard-coded in
/// source (review finding 52).
public enum AppGroup {
    /// `SeafileAppGroup` in Info.plist, e.g. "$(TEAM_ID).$(BUNDLE_PREFIX)".
    public static var identifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SeafileAppGroup") as? String ?? "group.seafile-provider.unconfigured"
    }

    /// `SeafileKeychainGroup` in Info.plist, e.g. "$(TEAM_ID).$(BUNDLE_PREFIX).shared".
    public static var keychainGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "SeafileKeychainGroup") as? String
    }

    /// `SeafileBundlePrefix` in Info.plist ($(BUNDLE_PREFIX)): log subsystem, keychain service, background
    /// session and Finder action identifiers all derive from it.
    public static var bundlePrefix: String {
        Bundle.main.object(forInfoDictionaryKey: "SeafileBundlePrefix") as? String ?? "org.example.seafile-provider"
    }

    /// `SeafileAllowContainerFallback` in Info.plist (YES only in a development build that cannot have the
    /// App Group, set in Signing.local.xcconfig).
    static var allowContainerFallback: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "SeafileAllowContainerFallback") as? String)?.uppercased() == "YES"
    }

    static var fallbackContainer: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("seafile-provider", isDirectory: true)
    }

    static func resolveContainer() throws -> URL {
        let u = try ContainerChoice.resolve(groupURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier),
                                            group: Bundle.main.object(forInfoDictionaryKey: "SeafileAppGroup") as? String,
                                            allowFallback: allowContainerFallback, fallback: fallbackContainer)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Why the shared container is unavailable, in words to show; nil when it is fine. The app checks this
    /// at launch and shows it instead of running with a container the extension cannot see (finding 51).
    public static var setupProblem: String? {
        do { _ = try resolveContainer(); return nil } catch { return String(describing: error) }
    }

    /// The shared container. A signed build without its App Group stops here, loudly, instead of quietly
    /// using a private folder the other side never reads (review finding 51).
    public static var container: URL {
        do { return try resolveContainer() } catch {
            log.fault("\(String(describing: error), privacy: .public)")
            fatalError(String(describing: error))
        }
    }

    /// The seal for shared files and commands, if the app has made one (review finding 22).
    public static var seal: ConfigSeal? { (try? ConfigSeal.load(from: KeychainCredentialStore(), create: false))?.seal }

    /// App only, at launch: makes the seal on the first run of a sealing build and seals the accounts
    /// file the person already has (the only time a plain file is accepted once a key exists).
    @discardableResult
    public static func prepareSeal() throws -> ConfigSeal {
        guard let (seal, created) = try ConfigSeal.load(from: KeychainCredentialStore(), create: true) else { throw SealError.noKey }
        if created {
            let plain = AccountStore(directory: container, seal: seal, acceptUnsealed: true)
            if let existing = try plain.loadIfPresent() { try plain.save(existing) }
        }
        return seal
    }

    public static var accounts: AccountStore { AccountStore(directory: container, seal: seal) }
    /// The extensions' view: sealed files and commands only; no seal yet means nothing is trusted (finding 67).
    public static var extensionAccounts: AccountStore { ExtensionView.accounts(directory: container, seal: seal) }
    public static func extensionInbox(_ accountID: String) -> CommandInbox { ExtensionView.inbox(directory: container, accountID: accountID, seal: seal) }
    public static func status(_ accountID: String) -> StatusFile { StatusFile(directory: container, accountID: accountID) }
    public static func inbox(_ accountID: String) -> CommandInbox { CommandInbox(directory: container, accountID: accountID, seal: seal) }
    public static func stateDirectory(_ accountID: String) -> URL {
        let u = container.appendingPathComponent("accounts/\(AccountID.pathComponent(accountID))", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// The app's own files (not shared with the extension, not writable by it): import jobs and their
    /// security-scoped bookmarks (review finding 22).
    public static var appPrivateDirectory: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundlePrefix, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    public static let log = Logger(subsystem: bundlePrefix, category: "shared")
}

extension AccountConfig {
    public var domainIdentifier: NSFileProviderDomainIdentifier { NSFileProviderDomainIdentifier(rawValue: id) }
    public var domain: NSFileProviderDomain { NSFileProviderDomain(identifier: domainIdentifier, displayName: displayName) }
}
