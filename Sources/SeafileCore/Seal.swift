import Foundation

/// Integrity for what the app and the extension pass through the shared App Group container (review
/// finding 22). Anything running as the person can write that container, but only the app and the
/// extension can read the keychain access group that holds the key, so a sealed file or command that
/// verifies was written by one of them. HMAC-SHA-1 (RFC 2104) over the exact bytes: SHA-1's collision
/// weakness does not carry over to HMAC, and it reuses the SHA-1 the sync protocol already needs.
///
/// Trust on first seal: the app creates the key. Until a key exists (an install from before sealing),
/// unsealed files and commands are accepted; once it exists they never are, and nobody outside the
/// keychain group can delete it.
public struct ConfigSeal: Sendable, Equatable {
    public let key: [UInt8]
    public init(key: [UInt8]) { self.key = key }

    /// The credential-store entry that holds the key (hex).
    public static let credentialKey = "config-seal-key"

    /// The key in `store`, or nil when none was made yet. With `create`, makes one when missing
    /// (the app only); `created` tells the caller this is the first sealed run.
    public static func load(from store: any CredentialStore, create: Bool) throws -> (seal: ConfigSeal, created: Bool)? {
        if let hex = try store.read(credentialKey), let k = Self.bytes(hex: hex), k.count >= 16 { return (ConfigSeal(key: k), false) }
        guard create else { return nil }
        var g = SystemRandomNumberGenerator()
        let k = (0..<32).map { _ in UInt8.random(in: 0...255, using: &g) }
        try store.write(credentialKey, SHA1.hex(k))
        return (ConfigSeal(key: k), true)
    }

    public static func hmac(key: [UInt8], _ message: some DataProtocol) -> [UInt8] {
        let block = 64
        var k = key.count > block ? SHA1.digest(key) : key
        k += [UInt8](repeating: 0, count: block - k.count)
        let inner = SHA1.digest(k.map { $0 ^ 0x36 } + Array(message))
        return SHA1.digest(k.map { $0 ^ 0x5c } + inner)
    }

    public func mac(_ message: some DataProtocol) -> String { SHA1.hex(Self.hmac(key: key, message)) }

    /// Constant-time comparison of a hex MAC.
    public func verify(_ message: some DataProtocol, mac: String) -> Bool {
        let want = Array(self.mac(message).utf8), got = Array(mac.lowercased().utf8)
        guard want.count == got.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<want.count { diff |= want[i] ^ got[i] }
        return diff == 0
    }

    static func bytes(hex: String) -> [UInt8]? {
        let u = Array(hex.utf8)
        guard u.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(u.count / 2)
        var i = 0
        while i < u.count {
            guard let b = UInt8(String(decoding: u[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(b); i += 2
        }
        return out
    }
}

/// A sealed JSON document: the payload is kept as the exact string that was signed.
struct SealedEnvelope: Codable {
    var v: Int = 1
    var payload: String
    var mac: String
}

public enum SealError: Error, Equatable, Sendable {
    case unsealed        // a plain file or line where a sealed one is required
    case badSeal         // the MAC does not verify
    case noKey           // a sealed file, but no key to check it with
    case stale           // a sealed command older than the replay window
}

/// Account ids name files and folders in the shared container (`accounts/<id>`, `status-<id>.json`,
/// `commands-<id>.jsonl`), so they must be plain UUIDs (review finding 53).
public enum AccountID {
    public static func isValid(_ s: String) -> Bool {
        s.utf8.count == 36 && UUID(uuidString: s)?.uuidString.lowercased() == s.lowercased()
    }

    /// The id as a path component: the id itself when it is a UUID, otherwise a hash that cannot name
    /// anything outside the directory (callers refuse such ids first; this is the last line).
    public static func pathComponent(_ s: String) -> String {
        isValid(s) ? s.lowercased() : "invalid-" + SHA1.hex(SHA1.digest(Array(s.utf8)))
    }
}

/// Where the shared container is (review finding 51). The App Group container when the system gives
/// one; a private fallback only for builds that cannot have one (no group configured, the placeholder
/// team id, or a build that explicitly allows it). A configured, signed build without its container
/// is a setup error: falling back there would split accounts, status and state between the app and
/// the extension without anyone noticing.
public enum ContainerChoice {
    public struct Unavailable: Error, Equatable, Sendable, CustomStringConvertible {
        public let group: String
        public var description: String {
            "The App Group \(group) is not available to this build. Check the team id, the App Group entitlement and the signing of the app and its extensions."
        }
    }

    public static func resolve(groupURL: URL?, group: String?, allowFallback: Bool, fallback: URL) throws -> URL {
        if let groupURL { return groupURL }
        guard let group, !group.isEmpty, !group.hasPrefix("XXXXXXXXXX."), !allowFallback else { return fallback }
        throw Unavailable(group: group)
    }
}
