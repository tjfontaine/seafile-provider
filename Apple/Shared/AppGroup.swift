/// Identifiers shared by the app and its extensions. The App Group and keychain group come from
/// Info.plist (set from build settings in project.yml), so no team id is hard-coded in source.
public enum AppGroup {
    /// `SeafileAppGroup` in Info.plist, e.g. "group.$(TEAM_ID).org.example.seafile-provider".
    public static var identifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SeafileAppGroup") as? String ?? "group.seafile-provider.unconfigured"
    }

    /// `SeafileKeychainGroup` in Info.plist, e.g. "$(TEAM_ID).org.example.seafile-provider.shared".
    public static var keychainGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "SeafileKeychainGroup") as? String
    }

    /// The shared container; falls back to Application Support when unsigned (tests, CI).
    public static var container: URL {
        if let u = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) { return u }
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("seafile-provider", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    public static var accounts: AccountStore { AccountStore(directory: container) }
    public static func status(_ accountID: String) -> StatusFile { StatusFile(directory: container, accountID: accountID) }
    public static func inbox(_ accountID: String) -> CommandInbox { CommandInbox(directory: container, accountID: accountID) }
    public static func stateDirectory(_ accountID: String) -> URL {
        let u = container.appendingPathComponent("accounts/\(accountID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    public static let log = Logger(subsystem: "org.example.seafile-provider", category: "shared")
}

extension AccountConfig {
    public var domainIdentifier: NSFileProviderDomainIdentifier { NSFileProviderDomainIdentifier(rawValue: id) }
    public var domain: NSFileProviderDomain { NSFileProviderDomain(identifier: domainIdentifier, displayName: displayName) }
}
