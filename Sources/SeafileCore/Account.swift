import Foundation
import Synchronization

/// One Seafile account = one File Provider domain. Stored as JSON in the shared App Group container so
/// the app and the extension read the same thing; the token lives in the keychain (CredentialStore).
public struct AccountConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: String                 // also the File Provider domain identifier
    public var displayName: String        // shown in Finder's sidebar
    public var primaryURL: URL            // e.g. the server's LAN or public name
    public var alternateURL: URL?         // optional second route, e.g. a VPN name; tried when the primary fails
    public var username: String           // email / login id, for display and token lookup
    public var deviceName: String         // used in keep-both copy names
    public var allowInsecureHTTP: Bool    // plain http to the primary (non-loopback) host; off unless the person turns it on
    /// Plain http to the alternate host, consented to separately: allowing http for one address must not
    /// let the token go in the clear to the other (review finding 17).
    public var allowInsecureHTTPAlternate: Bool
    public var hiddenLibraries: Set<String> // repo ids the person chose not to show
    /// Libraries the person doesn't own that they allowed changes to from this Mac (P0); others are read-only.
    public var writableSharedLibraries: Set<String> = []

    public init(id: String = UUID().uuidString.lowercased(), displayName: String, primaryURL: URL, alternateURL: URL? = nil,
                username: String, deviceName: String, allowInsecureHTTP: Bool = false, allowInsecureHTTPAlternate: Bool = false,
                hiddenLibraries: Set<String> = []) {
        self.id = id; self.displayName = displayName; self.primaryURL = primaryURL; self.alternateURL = alternateURL
        self.username = username; self.deviceName = deviceName; self.allowInsecureHTTP = allowInsecureHTTP
        self.allowInsecureHTTPAlternate = allowInsecureHTTPAlternate
        self.hiddenLibraries = hiddenLibraries
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName, primaryURL, alternateURL, username, deviceName, allowInsecureHTTP, allowInsecureHTTPAlternate, hiddenLibraries
        case writableSharedLibraries
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        primaryURL = try c.decode(URL.self, forKey: .primaryURL)
        alternateURL = try c.decodeIfPresent(URL.self, forKey: .alternateURL)
        username = try c.decode(String.self, forKey: .username)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        allowInsecureHTTP = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureHTTP) ?? false
        // An account saved before the per-address flag existed never consented for the alternate.
        allowInsecureHTTPAlternate = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureHTTPAlternate) ?? false
        hiddenLibraries = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenLibraries) ?? []
        // none allowed for an account saved before this setting: shared libraries start read-only (P0)
        writableSharedLibraries = try c.decodeIfPresent(Set<String>.self, forKey: .writableSharedLibraries) ?? []
    }

    /// Endpoints in the order to try them.
    public var endpoints: [URL] { [primaryURL] + (alternateURL.map { [$0] } ?? []) }

    /// Plain-http origins the person allowed (one per address, by its own flag).
    public var insecureOrigins: Set<String> {
        var o = Set<String>()
        if allowInsecureHTTP, let s = OriginPolicy.origin(primaryURL) { o.insert(s) }
        if allowInsecureHTTPAlternate, let a = alternateURL, let s = OriginPolicy.origin(a) { o.insert(s) }
        return o
    }

    /// The client for this account, with the plain-http guard for exactly the addresses allowed.
    public func makeClient(transport: any HTTPTransport, token: String? = nil, credentials: (any CredentialStore)? = nil,
                           probeTimeout: TimeInterval = 3) -> SeafileClient {
        let policy = OriginPolicy(allowedInsecure: insecureOrigins)
        return SeafileClient(endpoints: EndpointSelector(candidates: endpoints, transport: transport, probeTimeout: probeTimeout, policy: policy),
                             transport: transport, accountToken: token, policy: policy,
                             credentials: credentials.map { ClientCredentials(store: $0, accountKey: credentialKey) })
    }

    /// Keychain account name for this account's token.
    public var credentialKey: String { Self.credentialKey(id: id) }
    public static func credentialKey(id: String) -> String { "token:\(id)" }

    public enum Problem: Error, Equatable, Sendable {
        case notHTTP(String)
        case insecure(String)
        case noHost(String)
        case sameAsPrimary
        case badID(String)
    }

    /// Cleans what the person typed ("seafile.example.org" → "https://seafile.example.org") and checks it.
    public static func normalize(_ typed: String, allowInsecureHTTP: Bool = false) throws -> URL {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased() else { throw Problem.noHost(typed) }
        guard scheme == "https" || scheme == "http" else { throw Problem.notHTTP(typed) }
        guard let host = u.host, !host.isEmpty else { throw Problem.noHost(typed) }
        if scheme == "http" && !allowInsecureHTTP && !isLoopback(host) { throw Problem.insecure(typed) }
        return u
    }

    public func validate() throws {
        guard AccountID.isValid(id) else { throw Problem.badID(id) }
        _ = try Self.normalize(primaryURL.absoluteString, allowInsecureHTTP: allowInsecureHTTP)
        if let a = alternateURL {
            _ = try Self.normalize(a.absoluteString, allowInsecureHTTP: allowInsecureHTTPAlternate)
            if a == primaryURL { throw Problem.sameAsPrimary }
        }
    }

    static func isLoopback(_ host: String) -> Bool { OriginPolicy.isLoopback(host) }
}

/// Where the account list lives (a JSON file in the App Group container on the Mac). With a seal, the
/// file is written sealed and read only if it verifies; every account is validated on load, and a file
/// with an invalid account fails as a whole (a failed read never removes a domain: DomainReconcile).
public struct AccountStore: Sendable {
    public let file: URL
    public let seal: ConfigSeal?
    /// Accept a plain (unsealed) file: only before any key exists, or on the app's first sealed run.
    public let acceptUnsealed: Bool

    public init(directory: URL, seal: ConfigSeal? = nil, acceptUnsealed: Bool? = nil) {
        file = directory.appendingPathComponent("accounts.json")
        self.seal = seal
        self.acceptUnsealed = acceptUnsealed ?? (seal == nil)
    }

    public func load() throws -> [AccountConfig] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        let accounts: [AccountConfig]
        if let env = try? JSONDecoder().decode(SealedEnvelope.self, from: data) {
            guard let seal else { throw SealError.noKey }
            guard seal.verify(Data(env.payload.utf8), mac: env.mac) else { throw SealError.badSeal }
            accounts = try JSONDecoder().decode([AccountConfig].self, from: Data(env.payload.utf8))
        } else {
            guard acceptUnsealed else { throw SealError.unsealed }
            accounts = try JSONDecoder().decode([AccountConfig].self, from: data)
        }
        for a in accounts { try a.validate() }
        return accounts
    }

    public func save(_ accounts: [AccountConfig]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plain = try e.encode(accounts)
        guard let seal else { try plain.write(to: file, options: .atomic); return }
        let payload = String(decoding: plain, as: UTF8.self)
        try e.encode(SealedEnvelope(payload: payload, mac: seal.mac(plain))).write(to: file, options: .atomic)
    }

    /// nil when there is no accounts file (a fresh or unreachable container), as opposed to an empty list.
    public func loadIfPresent() throws -> [AccountConfig]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try load()
    }

    public func account(_ id: String) throws -> AccountConfig? { try load().first { $0.id == id } }

    public func upsert(_ a: AccountConfig) throws {
        try a.validate()
        var all = try load()
        if let i = all.firstIndex(where: { $0.id == a.id }) { all[i] = a } else { all.append(a) }
        try save(all)
    }

    public func remove(_ id: String) throws { try save(try load().filter { $0.id != id }) }
}

/// Secret storage seam: the keychain (shared access group) on the Mac, memory in tests.
public protocol CredentialStore: Sendable {
    func read(_ key: String) throws -> String?
    func write(_ key: String, _ value: String) throws
    func delete(_ key: String) throws
}

public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    public init() {}
    public func read(_ key: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return items[key] }
    public func write(_ key: String, _ value: String) throws { lock.lock(); items[key] = value; lock.unlock() }
    public func delete(_ key: String) throws { lock.lock(); items[key] = nil; lock.unlock() }
}

/// Onboarding: find out what the server offers, sign in by password or by SSO, keep the token.
public actor SignInFlow {
    public enum Method: Sendable, Equatable { case password, sso, both }
    public struct ServerSummary: Sendable, Equatable {
        public var version: String
        public var method: Method
        public var reachable: [URL]
        public init(version: String, method: Method, reachable: [URL]) {
            self.version = version; self.method = method; self.reachable = reachable
        }
    }

    let transport: any HTTPTransport
    let credentials: any CredentialStore
    public init(transport: any HTTPTransport, credentials: any CredentialStore) {
        self.transport = transport; self.credentials = credentials
    }

    nonisolated public func client(for account: AccountConfig, token: String? = nil) -> SeafileClient {
        account.makeClient(transport: transport, token: token)
    }

    /// Asks each endpoint for server-info. Fails only if none answers.
    public func inspect(_ account: AccountConfig) async throws -> ServerSummary {
        var reachable: [URL] = [], info: ServerInfo?, primaryFailure: SeafileError?
        for (n, u) in account.endpoints.enumerated() {
            let policy = OriginPolicy(allowedInsecure: account.insecureOrigins)
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [u], transport: transport, probeTimeout: 4, policy: policy),
                                  transport: transport, policy: policy)
            do { let i = try await c.serverInfo(); reachable.append(u); info = info ?? i }
            catch { if n == 0 { primaryFailure = SeafileError.network(error, host: u.host ?? "") } }
        }
        // the primary's failure by name when it has one (P1: a name that doesn't resolve, a refusal)
        guard let info else { throw primaryFailure ?? SeafileError.unreachable(account.endpoints.compactMap(\.host)) }
        return ServerSummary(version: info.version, method: info.supportsClientSSO ? .both : .password, reachable: reachable)
    }

    public func signIn(_ account: AccountConfig, password: String, otpCode: String? = nil, trustDevice: Bool = false) async throws -> SeafileClient {
        let c = client(for: account)
        let s2faKey = "s2fa.\(account.id)"
        let savedS2FA = try? credentials.read(s2faKey)
        let res = try await c.signInWithOTP(
            username: account.username,
            password: password,
            device: Self.device(account),
            otpCode: otpCode,
            trustDevice: trustDevice,
            s2faToken: savedS2FA
        )
        try credentials.write(account.credentialKey, res.token)
        try credentials.write(Self.deviceTokenKey(account), "1")
        if let remembered = res.s2faToken, !remembered.isEmpty {
            try? credentials.write(s2faKey, remembered)
        }
        return c
    }

    /// SSO: `open` shows the link (ASWebAuthenticationSession on the Mac) and returns when the person
    /// closes it or it is cancelled; meanwhile we poll. Gives up after `timeout`.
    /// `endsWhenClosed`: `open` returns when the person closes the sign-in sheet (the app's
    /// ASWebAuthenticationSession), and the polling stops then with CancellationError (finding 241: it went
    /// on for up to ten minutes after the sheet was gone).
    public func signInWithSSO(_ account: AccountConfig, timeout: Duration = .seconds(600), pollEvery: Duration = .seconds(2),
                              endsWhenClosed: Bool = false,
                              open: @escaping @Sendable (URL) async -> Void) async throws -> SeafileClient {
        let c = client(for: account)
        let (url, poll) = try await c.clientSSOLink()
        let closed = Mutex(false)
        let opener = Task { await open(Self.device(account).ssoLink(url)); closed.withLock { $0 = true } }
        defer { opener.cancel() }
        let clock = ContinuousClock(), deadline = clock.now + timeout
        while clock.now < deadline {
            try Task.checkCancellation()
            if endsWhenClosed, closed.withLock({ $0 }) { throw CancellationError() }
            do {
                if let token = try await c.pollClientSSO(poll) {
                    try credentials.write(account.credentialKey, token)
                    // VERIFY-ON-SERVER: with the shib_ device fields Seafile issues a device token (views/sso.py)
                    try credentials.write(Self.deviceTokenKey(account), "1")
                    return c
                }
            } catch let e as SeafileError where Self.isTransient(e) {
                // the network or the server hiccuped: keep polling until the deadline
            }
            // anything else (the server refused the token, a 4xx, a malformed answer) ends the sign-in now
            // instead of being swallowed for the whole ten minutes (review finding 25)
            try await Task.sleep(for: pollEvery)
        }
        throw SeafileError.unauthorized
    }

    static func isTransient(_ e: SeafileError) -> Bool {
        switch e {
        case .transport, .unreachable, .hostNotFound, .connectionRefused, .localNetworkDenied: return true
        case .server(let status, _): return status >= 500 || status == 429 || status == 408
        default: return false
        }
    }

    /// A client for an account already signed in, or nil if there is no token.
    nonisolated public func restore(_ account: AccountConfig) throws -> SeafileClient? {
        guard let t = try credentials.read(account.credentialKey) else { return nil }
        return client(for: account, token: t)
    }

    /// What sign-out could not do on the server; the local token is gone either way.
    public struct SignOutIncomplete: Error, Equatable, Sendable, CustomStringConvertible {
        public let reason: String
        public var description: String {
            "Signed out on this Mac, but the server could not be told (\(reason)). The token stays valid until it is removed under Devices in Seafile's web settings."
        }
    }

    nonisolated static func device(_ a: AccountConfig) -> DeviceInfo { DeviceInfo(accountID: a.id, deviceName: a.deviceName) }
    /// Set when the stored token was issued for this device alone (sign-ins from this version on).
    nonisolated static func deviceTokenKey(_ a: AccountConfig) -> String { a.credentialKey + ":device" }

    /// Revokes this device's token on the server, then removes it here. When the server could not be
    /// told, or the token is the account's shared one (a sign-in from before device tokens: revoking it
    /// would sign out every other device using it), the local token is still removed and
    /// `SignOutIncomplete` says so, so the person can remove it in Seafile's web settings (finding 23).
    public func signOut(_ account: AccountConfig) async throws {
        var problem: String?
        let own = (try? credentials.read(Self.deviceTokenKey(account))) == "1"
        if let c = try restore(account) {
            if own {
                do { try await c.signOut() } catch SeafileError.unauthorized {
                    // already revoked or expired on the server: nothing left to revoke
                } catch { problem = Redact.error(error) }
            } else {
                problem = "this Mac used the account's shared token, which other devices may hold"
            }
        }
        try credentials.delete(account.credentialKey)
        try? credentials.delete(Self.deviceTokenKey(account))
        try? credentials.delete(ClientCredentials.syncKey(account.credentialKey)) // sync tokens kept for this account
        if let problem { throw SignOutIncomplete(reason: problem) }
    }
}

/// What the app does with File Provider domains at launch. Removing a domain throws away its local
/// replica, so it is only done for a domain whose account is positively gone: the accounts file was
/// read, is not empty (an empty or missing list is what a reset or unreachable container looks like;
/// signing out removes its domain itself) and does not name it. Callers remove with
/// `.preserveDirtyUserData` so edits not yet uploaded are kept.
public enum DomainReconcile {
    public struct Plan: Equatable, Sendable {
        public var add: [String]
        public var remove: [String]
    }

    /// `accounts`: nil when the accounts file is missing or could not be read.
    public static func plan(registered: Set<String>, accounts: [AccountConfig]?) -> Plan {
        guard let accounts else { return Plan(add: [], remove: []) }
        let wanted = Set(accounts.map(\.id))
        let add = accounts.map(\.id).filter { !registered.contains($0) }
        let remove = accounts.isEmpty ? [] : registered.subtracting(wanted).sorted()
        return Plan(add: add, remove: remove)
    }
}
