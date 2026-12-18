import Foundation

/// One Seafile account = one File Provider domain. Stored as JSON in the shared App Group container so
/// the app and the extension read the same thing; the token lives in the keychain (CredentialStore).
public struct AccountConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: String                 // also the File Provider domain identifier
    public var displayName: String        // shown in Finder's sidebar
    public var primaryURL: URL            // e.g. the server's LAN or public name
    public var alternateURL: URL?         // optional second route, e.g. a VPN name; tried when the primary fails
    public var username: String           // email / login id, for display and token lookup
    public var deviceName: String         // used in keep-both copy names
    public var allowInsecureHTTP: Bool    // plain http to a non-loopback host; off unless the person turns it on
    public var hiddenLibraries: Set<String> // repo ids the person chose not to show

    public init(id: String = UUID().uuidString.lowercased(), displayName: String, primaryURL: URL, alternateURL: URL? = nil,
                username: String, deviceName: String, allowInsecureHTTP: Bool = false, hiddenLibraries: Set<String> = []) {
        self.id = id; self.displayName = displayName; self.primaryURL = primaryURL; self.alternateURL = alternateURL
        self.username = username; self.deviceName = deviceName; self.allowInsecureHTTP = allowInsecureHTTP
        self.hiddenLibraries = hiddenLibraries
    }

    /// Endpoints in the order to try them.
    public var endpoints: [URL] { [primaryURL] + (alternateURL.map { [$0] } ?? []) }

    /// Keychain account name for this account's token.
    public var credentialKey: String { "token:\(id)" }

    public enum Problem: Error, Equatable, Sendable {
        case notHTTP(String)
        case insecure(String)
        case noHost(String)
        case sameAsPrimary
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
        _ = try Self.normalize(primaryURL.absoluteString, allowInsecureHTTP: allowInsecureHTTP)
        if let a = alternateURL {
            _ = try Self.normalize(a.absoluteString, allowInsecureHTTP: allowInsecureHTTP)
            if a == primaryURL { throw Problem.sameAsPrimary }
        }
    }

    static func isLoopback(_ host: String) -> Bool { host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" }
}

/// Where the account list lives (a JSON file in the App Group container on the Mac).
public struct AccountStore: Sendable {
    public let file: URL
    public init(directory: URL) { file = directory.appendingPathComponent("accounts.json") }

    public func load() throws -> [AccountConfig] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([AccountConfig].self, from: Data(contentsOf: file))
    }

    public func save(_ accounts: [AccountConfig]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(accounts).write(to: file, options: .atomic)
    }

    /// nil when there is no accounts file (a fresh or unreachable container), as opposed to an empty list.
    public func loadIfPresent() throws -> [AccountConfig]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try load()
    }

    public func account(_ id: String) throws -> AccountConfig? { try load().first { $0.id == id } }

    public func upsert(_ a: AccountConfig) throws {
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
    }

    let transport: any HTTPTransport
    let credentials: any CredentialStore
    public init(transport: any HTTPTransport, credentials: any CredentialStore) {
        self.transport = transport; self.credentials = credentials
    }

    nonisolated public func client(for account: AccountConfig, token: String? = nil) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: account.endpoints, transport: transport), transport: transport, accountToken: token)
    }

    /// Asks each endpoint for server-info. Fails only if none answers.
    public func inspect(_ account: AccountConfig) async throws -> ServerSummary {
        var reachable: [URL] = [], info: ServerInfo?
        for u in account.endpoints {
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [u], transport: transport, probeTimeout: 4), transport: transport)
            if let i = try? await c.serverInfo() { reachable.append(u); info = info ?? i }
        }
        guard let info else { throw SeafileError.unreachable(account.endpoints.compactMap(\.host)) }
        return ServerSummary(version: info.version, method: info.supportsClientSSO ? .both : .password, reachable: reachable)
    }

    public func signIn(_ account: AccountConfig, password: String) async throws -> SeafileClient {
        let c = client(for: account)
        let token = try await c.signIn(username: account.username, password: password)
        try credentials.write(account.credentialKey, token)
        return c
    }

    /// SSO: `open` shows the link (ASWebAuthenticationSession on the Mac) and returns when the person
    /// closes it or it is cancelled; meanwhile we poll. Gives up after `timeout`.
    public func signInWithSSO(_ account: AccountConfig, timeout: Duration = .seconds(600), pollEvery: Duration = .seconds(2),
                              open: @escaping @Sendable (URL) async -> Void) async throws -> SeafileClient {
        let c = client(for: account)
        let (url, poll) = try await c.clientSSOLink()
        let opener = Task { await open(url) }
        defer { opener.cancel() }
        let clock = ContinuousClock(), deadline = clock.now + timeout
        while clock.now < deadline {
            try Task.checkCancellation()
            if let token = try? await c.pollClientSSO(poll) {
                try credentials.write(account.credentialKey, token)
                return c
            }
            try await Task.sleep(for: pollEvery)
        }
        throw SeafileError.unauthorized
    }

    /// A client for an account already signed in, or nil if there is no token.
    nonisolated public func restore(_ account: AccountConfig) throws -> SeafileClient? {
        guard let t = try credentials.read(account.credentialKey) else { return nil }
        return client(for: account, token: t)
    }

    nonisolated public func signOut(_ account: AccountConfig) throws { try credentials.delete(account.credentialKey) }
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
