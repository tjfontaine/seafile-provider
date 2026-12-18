/// Account tokens in the data-protection keychain, in an access group shared by the app and the
/// extension (keychain-access-groups entitlement). Never written to disk or logs anywhere else.
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    public let accessGroup: String?
    /// Items written before the service came from the bundle prefix (review finding 52) are read once
    /// from here and moved.
    static let legacyService = "org.example.seafile-provider"

    public init(service: String = AppGroup.bundlePrefix, accessGroup: String? = AppGroup.keychainGroup) {
        self.service = service; self.accessGroup = accessGroup
    }

    func base(_ key: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func read(_ key: String) throws -> String? {
        if let v = try readOnly(key) { return v }
        guard service != Self.legacyService else { return nil }
        let legacy = KeychainCredentialStore(service: Self.legacyService, accessGroup: accessGroup)
        guard let v = try legacy.readOnly(key) else { return nil }
        try write(key, v)
        try? legacy.delete(key)
        return v
    }

    func readOnly(_ key: String) throws -> String? {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess, let d = out as? Data else { throw KeychainError(status: st) }
        return String(data: d, encoding: .utf8)
    }

    public func write(_ key: String, _ value: String) throws {
        let data = Data(value.utf8)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] // never in a backup or on another Mac (finding 26)
        var st = SecItemUpdate(base(key) as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound {
            var add = base(key); add.merge(attrs) { $1 }
            st = SecItemAdd(add as CFDictionary, nil)
        }
        guard st == errSecSuccess else { throw KeychainError(status: st) }
    }

    public func delete(_ key: String) throws {
        let st = SecItemDelete(base(key) as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw KeychainError(status: st) }
    }
}

public struct KeychainError: Error, CustomStringConvertible {
    public let status: OSStatus
    public var description: String { "keychain error \(status)" }
}
