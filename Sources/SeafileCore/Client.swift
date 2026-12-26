import Foundation

/// What Seafile needs to issue a token for this device alone (a "TokenV2"), as its desktop clients do.
/// Without it `api2/auth-token/` answers with the account's one shared token, which every other client
/// signed in the same way also holds: revoking it at sign-out would sign them all out (review finding 23).
public struct DeviceInfo: Sendable, Equatable {
    public var platform = "mac"           // one of Seafile's desktop platforms
    public var deviceID: String           // 40 hex, stable per account on this Mac
    public var deviceName: String
    public var clientVersion = "0.1"
    public var platformVersion = "macOS"

    public init(accountID: String, deviceName: String) {
        deviceID = SHA1.hexDigest(SHA1.digest(Array("seafile-provider:\(accountID)".utf8)))
        self.deviceName = deviceName.isEmpty ? "Mac" : deviceName
    }

    var formFields: [(String, String)] {
        [("platform", platform), ("device_id", deviceID), ("device_name", deviceName),
         ("client_version", clientVersion), ("platform_version", platformVersion)]
    }

    /// The same, as the query Seafile's SSO completion reads (`shib_` prefixed) to issue a device token.
    public func ssoLink(_ url: URL) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.percentEncodedQueryItems = (c.percentEncodedQueryItems ?? []) + FormEncoding.items(formFields.map { URLQueryItem(name: "shib_" + $0.0, value: $0.1) })
        return c.url!
    }
}

public struct ServerInfo: Sendable, Equatable {
    public var version: String
    public var features: [String]
    /// `file_id_version` (the house fork's stable ids; nil on stock servers).
    public var fileIDVersion: Int? = nil
    /// OIDC/SAML single sign-on through the system browser (Seafile's client SSO).
    public var supportsClientSSO: Bool { features.contains("client-sso-via-local-browser") }
    /// The house fork's conditional rename, move and delete (`expected_id`, 412 precondition_failed;
    /// finding 245, the fork's client contract).
    public var supportsConditionalOps: Bool { features.contains("conditional-ops") }
    public var supportsFileSHA256: Bool { features.contains("file-sha256-v1") }
    /// The fork's resumable upload sessions keyed by session id.
    public var supportsUploadSessions: Bool { features.contains("upload-sessions") }
    /// Libraries may be set to treat names that differ only in case as one (409 name_collision).
    public var supportsCaseInsensitiveNames: Bool { features.contains("case-insensitive-names") }
    /// Names outside the Basic Multilingual Plane (emoji) are accepted.
    public var supportsNonBMPNames: Bool { features.contains("non-bmp-names") }
}

public struct Library: Sendable, Equatable {
    public var id: RepoID
    public var name: String
    public var type: String          // "repo" (mine), "srepo" (shared with me), "grepo" (group)
    public var permission: String    // "rw" or "r"
    public var encrypted: Bool
    public var headCommitID: ObjectID?
    public var version: Int
    /// Last change, seconds since 1970 (`mtime` in /api2/repos/; ISO 8601 `last_modified`/`modified` in the
    /// v2.1 answers). Nil when the server gave none: the engine then uses the time it first saw the library,
    /// never the epoch (review finding 77).
    public var mtime: Int64? = nil
    /// The fork's per-library case setting as the library list carries it (finding 245); nil when the
    /// list says nothing (stock, or an older fork), and then repo info is asked.
    public var caseInsensitiveNames: Bool? = nil
    /// Display name or email of the library's owner (`owner_name` or `owner` from `/api2/repos/`).
    public var owner: String? = nil
    /// For callers outside the module (the app's SwiftUI previews); the engine builds these from the server.
    public init(id: RepoID, name: String, type: String, permission: String, encrypted: Bool = false,
                headCommitID: ObjectID? = nil, version: Int = 1, mtime: Int64? = nil, caseInsensitiveNames: Bool? = nil,
                owner: String? = nil) {
        self.id = id; self.name = name; self.type = type; self.permission = permission; self.encrypted = encrypted
        self.headCommitID = headCommitID; self.version = version; self.mtime = mtime; self.caseInsensitiveNames = caseInsensitiveNames
        self.owner = owner
    }
    public var isReadOnly: Bool { permission != "rw" }
    /// The signed-in person's own library (api2/repos/ type "repo"). Shared and group libraries, and a list
    /// entry with no type, are not: they are read-only in Finder unless the person allows changes (P0).
    public var isOwned: Bool { type == "repo" }

    /// The libraries a list in the app offers, by name. Import (writableOnly): libraries files can be
    /// copied into, never encrypted ones. Settings › Show in Finder: every library, encrypted ones too, so
    /// they can be hidden (finding 248, Mac VERIFY 134: they were left out, and their Needs a look row
    /// could not be hidden).
    public static func choices(_ all: [Library], writableOnly: Bool) -> [Library] {
        all.filter { !writableOnly || (!$0.encrypted && !$0.isReadOnly) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The library's time from one entry of a library list, whichever form the endpoint uses.
    public static func decodeMtime(_ o: [String: Any]) -> Int64? {
        if let n = o["mtime"] as? NSNumber, n.int64Value > 0 { return n.int64Value }
        if let s = o["mtime"] as? String, let n = Int64(s), n > 0 { return n }
        for k in ["last_modified", "modified"] {
            guard let s = o[k] as? String else { continue }
            if let d = ISO8601DateFormatter.seafileParse(s) { return Int64(d.timeIntervalSince1970) }
        }
        return nil
    }
}

/// Where a client finds its secrets: the account token (re-read after a 401, so a new sign-in in the app
/// takes effect in a running extension, review finding 28) and the per-library sync tokens, kept across
/// launches so `download-info` does not mint a new token on the server every launch.
public struct ClientCredentials: Sendable {
    public let store: any CredentialStore
    public let accountKey: String
    public init(store: any CredentialStore, accountKey: String) { self.store = store; self.accountKey = accountKey }
    /// One keychain item holds every sync token of the account (JSON object, repo id -> token).
    public static func syncKey(_ accountKey: String) -> String { accountKey + ":sync" }
    var syncKey: String { Self.syncKey(accountKey) }

    func token() -> String? { try? store.read(accountKey) }
    func syncTokens() -> [String: String] {
        guard let s = try? store.read(syncKey), let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return [:] }
        return o
    }
    /// Libraries this account holds a sync token for (the ones the extension has opened): the app watches
    /// only those for push, and never asks for new tokens itself (review finding 72).
    public func syncedRepos() -> Set<RepoID> { Set(syncTokens().keys.compactMap(RepoID.init)) }
    func setSyncToken(_ repo: RepoID, _ token: String?) {
        var all = syncTokens()
        all[repo.value] = token
        if all.isEmpty { try? store.delete(syncKey); return }
        if let d = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) { try? store.write(syncKey, String(decoding: d, as: UTF8.self)) }
    }
    func repoCrypt(_ repo: RepoID) -> SeafileCrypt? {
        guard let s = try? store.read(SeafileCrypt.keychainKey(repoID: repo)),
              let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SeafileCrypt.self, from: d)
    }
}

/// Seafile's web API (`/api2`, `/api/v2.1`) with the account token, plus the sync protocol (`/seafhttp`)
/// with per-library sync tokens. Reads use the sync protocol; writes use the server-built upload/update
/// APIs (ARCHITECTURE.md, "Protocol choice"). Sendable and safe to share; sync tokens are cached.
public actor SeafileClient {
    public let endpoints: EndpointSelector
    let transport: any HTTPTransport
    let retry: RetryPolicy
    private var accountToken: String?
    private var syncTokens: [RepoID: String] = [:]
    private var checksumSupport = false
    private(set) var journalSupport = false
    private var encryptedRepos: Set<RepoID> = []

    func rememberEncryption(_ libraries: [Library]) {
        for library in libraries where library.encrypted { encryptedRepos.insert(library.id) }
    }

    func requirePlaintextRepo(_ repo: RepoID) throws {
        guard !encryptedRepos.contains(repo), repoCrypt(repo) == nil else { throw EngineError.encryptedLibrary }
    }

    func checksumsEnabled(_ repo: RepoID) -> Bool {
        checksumSupport && !encryptedRepos.contains(repo) && repoCrypt(repo) == nil
    }

    private var repoCrypts: [RepoID: SeafileCrypt] = [:]
    let credentials: ClientCredentials?
    /// `seafile-provider/<marketing> (<build>; <sha>)` from the bundle (BuildInfo), so the server log names the build.
    public nonisolated let userAgent = BuildInfo.current.userAgent

    /// `policy`: which plain-http origins requests may go to (loopback and https always); every request,
    /// including server-provided upload links, passes through it. `credentials`: where the token is
    /// (re-)read from and sync tokens are kept; without it, only `accountToken` and memory.
    public init(endpoints: EndpointSelector, transport: any HTTPTransport, accountToken: String? = nil, retry: RetryPolicy = .default,
                policy: OriginPolicy = OriginPolicy(), credentials: ClientCredentials? = nil) {
        self.endpoints = endpoints; self.transport = GuardedTransport(transport, policy: policy)
        self.accountToken = accountToken ?? credentials?.token(); self.retry = retry
        self.credentials = credentials
    }

    public func setAccountToken(_ token: String?) { accountToken = token; syncTokens.removeAll() }

    /// Sets or clears the in-memory decryption key for an encrypted library.
    public func setRepoCrypt(_ repo: RepoID, _ crypt: SeafileCrypt?) {
        if crypt != nil { encryptedRepos.insert(repo) }
        repoCrypts[repo] = crypt
    }

    /// Returns the decryption key for an encrypted library (in-memory first, then shared Keychain).
    public func repoCrypt(_ repo: RepoID) -> SeafileCrypt? {
        if let c = repoCrypts[repo] { return c }
        let crypt = credentials?.repoCrypt(repo)
        if crypt != nil { encryptedRepos.insert(repo) }
        return crypt
    }

    // MARK: plumbing

    enum Auth { case none, account, sync(RepoID) }

    func send(_ path: String, method: String = "GET", query: [URLQueryItem] = [], auth: Auth = .account,
              headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 60,
              idempotent: Bool? = nil, maxResponseBytes: Int = HTTPRequest.defaultMaxResponseBytes,
              redirectMeansDone: Bool = false) async throws -> HTTPResponse {
        do {
            return try await sendOnce(path, method: method, query: query, auth: auth, headers: headers, body: body, timeout: timeout,
                                      idempotent: idempotent, maxResponseBytes: maxResponseBytes, redirectMeansDone: redirectMeansDone)
        } catch SeafileError.unauthorized where reloadAccountToken() {
            // the keychain holds a newer token than ours (signed in again in the app): one more try with it
            return try await sendOnce(path, method: method, query: query, auth: auth, headers: headers, body: body, timeout: timeout,
                                      idempotent: idempotent, maxResponseBytes: maxResponseBytes, redirectMeansDone: redirectMeansDone)
        }
    }

    /// Re-reads the account token; true when it differs from the one just refused.
    func reloadAccountToken() -> Bool {
        guard let fresh = credentials?.token(), fresh != accountToken else { return false }
        accountToken = fresh
        return true
    }

    /// A cancelled request is the caller's decision, not an outage (review finding 30).
    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let u = error as? URLError, u.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func sendOnce(_ path: String, method: String, query: [URLQueryItem], auth: Auth, headers: [String: String], body: Data?,
                          timeout: TimeInterval, idempotent: Bool?, maxResponseBytes: Int, redirectMeansDone: Bool) async throws -> HTTPResponse {
        var h = headers
        h["User-Agent"] = userAgent
        switch auth {
        case .none: break
        case .account:
            guard let accountToken else { throw SeafileError.unauthorized }
            h["Authorization"] = "Token \(accountToken)"
        case .sync(let repo):
            h["Seafile-Repo-Token"] = try await syncToken(repo)
        }
        let base = try await endpoints.select()
        var comps = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.percentEncodedQueryItems = FormEncoding.items(query) }
        let req = HTTPRequest(method: method, url: comps.url!, headers: h, body: body, timeout: timeout, maxResponseBytes: maxResponseBytes)
        let t = transport
        let r: HTTPResponse
        do {
            r = try await retry.run(idempotent: idempotent ?? req.isIdempotent) { try await t.send(req) }
        } catch let e where Self.isCancellation(e) {
            throw CancellationError() // the endpoint is fine: keep it
        } catch SeafileError.insecureTransport(let host) {
            throw SeafileError.insecureTransport(host) // a refusal, not an outage: keep the endpoint
        } catch {
            await endpoints.invalidate() // the path may have changed: probe again next time
            throw SeafileError.network(error, host: base.host ?? "") ?? SeafileError.transport(Redact.error(error))
        }
        // backstop for transports that cannot cut a response off while it streams (fakes, background)
        guard r.body.count <= maxResponseBytes else { throw SeafileError.corrupt("response larger than \(maxResponseBytes) bytes") }
        switch r.status {
        case 200..<300: return r
        // Redirects are never followed (review finding 18). A few api2 writes (mkdir, rename) answer
        // success with a 301 to the new item; those callers say so.
        case 301...303 where redirectMeansDone: return r
        case 400:
            if r.headers.first(where: { $0.key.lowercased() == "x-seafile-otp" })?.value
                .trimmingCharacters(in: .whitespaces).lowercased() == "required" {
                throw SeafileError.twoFactorRequired
            }
            throw SeafileError.server(status: r.status, body: Redact.text(String(decoding: r.body.prefix(300), as: UTF8.self)))
        case 401: throw SeafileError.unauthorized
        case 403:
            if case .sync(let repo) = auth { syncTokens[repo] = nil; credentials?.setSyncToken(repo, nil) }
            throw SeafileError.forbidden
        case 404: throw SeafileError.notFound
        case 409, 412: throw Self.refusal(r)
        case 444: throw SeafileError.libraryDeleted // SEAF_HTTP_RES_REPO_DELETED
        default: throw SeafileError.server(status: r.status, body: Redact.text(String(decoding: r.body.prefix(300), as: UTF8.self)))
        }
    }

    /// A 409 or 412 from the web API: the fork's precondition and name refusals by their error_code
    /// (finding 245), anything else a plain conflict as before.
    static func refusal(_ r: HTTPResponse) -> SeafileError {
        let o = (try? JSONSerialization.jsonObject(with: r.body.prefix(4096))) as? [String: Any]
        switch o?["error_code"] as? String {
        case "precondition_failed":
            let header = r.headers.first(where: { $0.key.lowercased() == "x-seafile-current-id" })?.value
            return .preconditionFailed(currentID: (o?["current_id"] as? String).flatMap(ObjectID.init) ?? header.flatMap { ObjectID($0.trimmingCharacters(in: .whitespaces)) })
        case "name_collision":
            return .nameCollision(existing: o?["existing"] as? String)
        default:
            return .conflict(serverFileID: nil)
        }
    }

    func json(_ r: HTTPResponse) throws -> Any {
        do { return try JSONSerialization.jsonObject(with: r.body, options: [.fragmentsAllowed]) } catch {
            throw SeafileError.corrupt("expected JSON")
        }
    }

    // MARK: web API

    public func serverInfo() async throws -> ServerInfo {
        let o = try json(try await send("api2/server-info/", auth: .none)) as? [String: Any] ?? [:]
        let info = ServerInfo(version: o["version"] as? String ?? "", features: o["features"] as? [String] ?? [],
                          fileIDVersion: (o["file_id_version"] as? NSNumber)?.intValue)
        checksumSupport = info.supportsFileSHA256
        journalSupport = info.features.contains("provider-journal-v1")
        return info
    }

    /// Username/password sign-in (with optional TOTP/2FA code and trusted-device session token).
    @discardableResult
    public func signIn(username: String, password: String, device: DeviceInfo? = nil) async throws -> String {
        try await signInWithOTP(username: username, password: password, device: device).token
    }

    /// Sign in with optional `X-Seafile-OTP` code, `X-SEAFILE-2FA-TRUST-DEVICE`, or saved `X-SEAFILE-S2FA` token.
    public func signInWithOTP(
        username: String,
        password: String,
        device: DeviceInfo? = nil,
        otpCode: String? = nil,
        trustDevice: Bool = false,
        s2faToken: String? = nil
    ) async throws -> (token: String, s2faToken: String?) {
        var headers = ["Content-Type": "application/x-www-form-urlencoded"]
        if let otp = otpCode?.trimmingCharacters(in: .whitespacesAndNewlines), !otp.isEmpty {
            headers["X-Seafile-OTP"] = otp
        }
        if trustDevice {
            headers["X-SEAFILE-2FA-TRUST-DEVICE"] = "1"
        }
        if let s2fa = s2faToken?.trimmingCharacters(in: .whitespacesAndNewlines), !s2fa.isEmpty {
            headers["X-SEAFILE-S2FA"] = s2fa
        }
        let body = FormEncoding.body([("username", username), ("password", password)] + (device?.formFields ?? []))
        let r = try await send("api2/auth-token/", method: "POST", auth: .none, headers: headers, body: body)
        guard let token = (try json(r) as? [String: Any])?["token"] as? String else { throw SeafileError.unauthorized }
        let remembered = r.headers.first(where: { $0.key.lowercased() == "x-seafile-s2fa" })?.value
        setAccountToken(token)
        return (token, remembered)
    }

    /// Revokes the account token on the server (`api2/logout-device/`) and forgets it here.
    /// Seafile offers no call that revokes the per-library sync tokens of a client other than its own
    /// desktop daemon (review finding 23): those stay valid on the server.
    public func signOut() async throws {
        defer { setAccountToken(nil) }
        _ = try await send("api2/logout-device/", method: "POST", idempotent: false)
    }

    /// Client SSO, step 1: a link to open in the system browser (ASWebAuthenticationSession on the Mac).
    /// VERIFY-ON-SERVER: not yet exercised against a server with SSO configured (the test server has none).
    public func clientSSOLink() async throws -> (url: URL, pollToken: String) {
        let o = try json(try await send("api2/client-sso-link/", method: "POST", auth: .none, idempotent: false)) as? [String: Any]
        guard let s = o?["link"] as? String, let url = URL(string: s) else { throw SeafileError.corrupt("no sso link") }
        // The person signs in on the page this opens: it must be the server we are talking to, over https
        // (or the plain http the person allowed for it), never a page the answer chose (review finding 25).
        // Seafile builds the link from its configured SERVICE_URL; like upload links, it is put on the
        // endpoint we chose, so the page opened is always this server, never a host the answer named.
        let base = try await endpoints.select()
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let b = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = b.scheme; c.host = b.host; c.port = b.port; c.user = nil; c.password = nil; c.query = nil; c.fragment = nil
        guard let onBase = c.url, endpoints.policy.allows(onBase) else { throw SeafileError.corrupt("sso link not usable") }
        let token = onBase.lastPathComponent
        guard Self.isPollToken(token), onBase.path.hasSuffix("/client-sso/\(token)/") || onBase.path.hasSuffix("/client-sso/\(token)") else {
            throw SeafileError.corrupt("sso link has no usable token")
        }
        return (onBase, token)
    }

    /// Seafile's poll tokens are short url-safe strings; anything else is not put into a request path.
    static func isPollToken(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" }
    }

    /// Client SSO, step 2: poll until the person finishes signing in; returns the account token when done.
    /// VERIFY-ON-SERVER (see above).
    public func pollClientSSO(_ pollToken: String) async throws -> String? {
        guard Self.isPollToken(pollToken) else { throw SeafileError.corrupt("bad sso poll token") }
        let o = try json(try await send("api2/client-sso-link/\(pollToken)/", auth: .none)) as? [String: Any]
        guard (o?["status"] as? String) == "success", let t = o?["apiToken"] as? String else { return nil }
        setAccountToken(t)
        return t
    }

    /// Server-side storage quota and usage for an account (`api2/account/info/`).
    public struct AccountStorageInfo: Sendable, Equatable {
        public var usage: Int64
        /// `nil` when the server reports no quota limit (`total < 0`).
        public var total: Int64?

        public init(usage: Int64, total: Int64?) {
            self.usage = max(0, usage)
            if let total, total >= 0 {
                self.total = total
            } else {
                self.total = nil
            }
        }

        public var fractionUsed: Double? {
            guard let total, total > 0 else { return nil }
            return min(1.0, max(0.0, Double(usage) / Double(total)))
        }

        public var available: Int64? {
            total.map { max(0, $0 - usage) }
        }

        public var isNearFull: Bool { (fractionUsed ?? 0) >= 0.85 }
        public var isCritical: Bool { (fractionUsed ?? 0) >= 0.95 }

        public var summaryLine: String {
            let used = ByteCountFormatter.string(fromByteCount: usage, countStyle: .file)
            if let total {
                let cap = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                return "\(used) of \(cap) used"
            }
            return "\(used) used on server"
        }
    }

    /// Storage quota and current usage (`api2/account/info/`).
    public func accountStorage() async throws -> AccountStorageInfo {
        let o = try json(try await send("api2/account/info/")) as? [String: Any] ?? [:]
        let total = (o["total"] as? NSNumber)?.int64Value ?? -2
        let usage = (o["usage"] as? NSNumber)?.int64Value ?? 0
        return AccountStorageInfo(usage: usage, total: total < 0 ? nil : total)
    }

    /// Bytes the account may still store (`api2/account/info/`); nil when it has no quota (total < 0).
    public func spaceLeft() async throws -> Int64? {
        try await accountStorage().available
    }

    public func libraries() async throws -> [Library] {
        let list = try json(try await send("api2/repos/")) as? [[String: Any]] ?? []
        return list.compactMap { o in
            guard let id = (o["id"] as? String).flatMap(RepoID.init) else { return nil }
            let enc: Bool = (o["encrypted"] as? Bool) ?? ((o["encrypted"] as? NSNumber)?.boolValue ?? false)
            if enc { encryptedRepos.insert(id) }
            let ownerName = (o["owner_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ownerRaw = (o["owner"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = (ownerName?.isEmpty == false ? ownerName : nil) ?? (ownerRaw?.isEmpty == false ? ownerRaw : nil)
            return Library(id: id, name: o["name"] as? String ?? "", type: o["type"] as? String ?? "",
                           permission: o["permission"] as? String ?? "r", encrypted: enc,
                           headCommitID: (o["head_commit_id"] as? String).flatMap(ObjectID.init),
                           version: (o["version"] as? NSNumber)?.intValue ?? 1, mtime: Library.decodeMtime(o),
                           caseInsensitiveNames: o["case_insensitive_names"] as? Bool, owner: owner)
        }
    }

    /// The per-library sync token (`download-info`). Creates a token on the server the first time: never
    /// call this against a server with real data from tests.
    public func syncToken(_ repo: RepoID) async throws -> String {
        if let t = syncTokens[repo] { return t }
        // kept from an earlier launch: each download-info call makes the server issue (and keep) a new one
        if let t = credentials?.syncTokens()[repo.value], !t.isEmpty { syncTokens[repo] = t; return t }
        let o = try json(try await send("api2/repos/\(repo.value)/download-info/")) as? [String: Any]
        if (o?["encrypted"] as? NSNumber)?.boolValue == true { encryptedRepos.insert(repo) }
        guard let t = o?["token"] as? String, !t.isEmpty else { throw SeafileError.forbidden }
        syncTokens[repo] = t
        credentials?.setSyncToken(repo, t)
        return t
    }

    /// Encryption metadata from `api2/repos/<repo_id>/download-info/`, or `nil` if the library is not encrypted.
    /// Also caches the sync token if returned so no extra `download-info` call is wasted.
    public func encryptedRepoInfo(_ repo: RepoID) async throws -> EncryptedRepoInfo? {
        let o = try json(try await send("api2/repos/\(repo.value)/download-info/")) as? [String: Any] ?? [:]
        if let t = o["token"] as? String, !t.isEmpty {
            syncTokens[repo] = t
            credentials?.setSyncToken(repo, t)
        }
        let isEncrypted = (o["encrypted"] as? Bool) ?? (((o["encrypted"] as? NSNumber)?.intValue ?? 0) != 0)
        guard isEncrypted else { return nil }
        encryptedRepos.insert(repo)
        let encVersion = (o["enc_version"] as? NSNumber)?.intValue ?? 2
        return EncryptedRepoInfo(
            repoID: repo,
            encVersion: encVersion,
            salt: o["salt"] as? String ?? "",
            magic: o["magic"] as? String ?? "",
            randomKey: o["random_key"] as? String ?? "",
            pwdHash: o["pwd_hash"] as? String ?? "",
            pwdHashAlgo: o["pwd_hash_algo"] as? String ?? "",
            pwdHashParams: o["pwd_hash_params"] as? String ?? ""
        )
    }

    // MARK: sync protocol reads

    /// Cap for the big sync-protocol answers (fs-id-list, pack-fs): ~6 million ids, or a pack of objects.
    static let maxListingBytes = 256 << 20

    public func headCommitID(_ repo: RepoID) async throws -> ObjectID {
        let o = try json(try await send("seafhttp/repo/\(repo.value)/commit/HEAD", auth: .sync(repo))) as? [String: Any]
        if (o?["is_corrupted"] as? NSNumber)?.intValue == 1 { throw SeafileError.corrupt("server reports library corrupted") }
        guard let id = (o?["head_commit_id"] as? String).flatMap(ObjectID.init) else { throw SeafileError.corrupt("no head commit") }
        return id
    }

    /// Head commits of many libraries in one request (cheap polling while no notification server runs).
    public func headCommits(_ repos: [RepoID]) async throws -> [RepoID: ObjectID] {
        let body = try JSONSerialization.data(withJSONObject: repos.map(\.value))
        let o = try json(try await send("seafhttp/repo/head-commits-multi/", method: "POST", auth: .none, body: body, idempotent: true)) as? [String: String] ?? [:]
        var out: [RepoID: ObjectID] = [:]
        for (k, v) in o { if let r = RepoID(k), let c = ObjectID(v) { out[r] = c } }
        return out
    }

    public func commit(_ repo: RepoID, _ id: ObjectID) async throws -> Commit {
        let c = try Commit.parse(try await send("seafhttp/repo/\(repo.value)/commit/\(id.hex)", auth: .sync(repo)).body)
        guard c.id == id else { throw SeafileError.corrupt("asked for commit \(id), got \(c.id)") }
        return c
    }

    /// Ids of the fs objects in `head` that are not in `known` (all of them when `known` is nil).
    public func fsIDList(_ repo: RepoID, head: ObjectID, known: ObjectID? = nil, dirOnly: Bool = false) async throws -> [ObjectID] {
        var q = [URLQueryItem(name: "server-head", value: head.hex)]
        if let known { q.append(.init(name: "client-head", value: known.hex)) }
        if dirOnly { q.append(.init(name: "dir-only", value: "1")) }
        let list = try json(try await send("seafhttp/repo/\(repo.value)/fs-id-list/", query: q, auth: .sync(repo), timeout: 300,
                                     maxResponseBytes: Self.maxListingBytes)) as? [String] ?? []
        return try list.map { guard let id = ObjectID($0) else { throw SeafileError.corrupt("bad fs id") }; return id }
    }

    /// Fetches fs objects in packs; every object is verified against its id before it is returned.
    public func fsObjects(_ repo: RepoID, _ ids: [ObjectID], repoVersion: Int = 1, batch: Int = 2000) async throws -> [ObjectID: FSObject] {
        var out: [ObjectID: FSObject] = [:]
        var todo = ids.filter { !$0.isEmpty }
        while !todo.isEmpty {
            let ask = Array(todo.prefix(batch))
            let body = try JSONSerialization.data(withJSONObject: ask.map(\.hex))
            let r = try await send("seafhttp/repo/\(repo.value)/pack-fs/", method: "POST", auth: .sync(repo), body: body, idempotent: true,
                                 maxResponseBytes: Self.maxListingBytes)
            let objs = try PackFS.parse(r.body)
            guard !objs.isEmpty else { throw SeafileError.corrupt("empty pack-fs answer") }
            let asked = Set(ask)
            for (id, raw) in objs {
                guard asked.contains(id) else { throw SeafileError.corrupt("pack-fs sent an object we did not ask for") }
                do { out[id] = try FSObject.parse(raw, repoVersion: repoVersion, verifying: repoVersion >= 1 ? id : nil) } catch {
                    throw SeafileError.corrupt("fs object \(id): \(error)")
                }
            }
            todo.removeAll { out[$0] != nil } // the server stops a pack early when it gets big
        }
        return out
    }

    public func blockMap(_ repo: RepoID, file: ObjectID) async throws -> [Int64] {
        guard let a = try json(try await send("seafhttp/repo/\(repo.value)/block-map/\(file.hex)", auth: .sync(repo))) as? [NSNumber] else {
            throw SeafileError.corrupt("bad block map")
        }
        return a.map(\.int64Value)
    }

    /// One block, verified: blocks of unencrypted libraries are named by the SHA-1 of their bytes.
    public func block(_ repo: RepoID, _ id: ObjectID) async throws -> Data {
        let d = try await send("seafhttp/repo/\(repo.value)/block/\(id.hex)", auth: .sync(repo), timeout: 120).body
        guard SHA1.objectID(d) == id else { throw SeafileError.corrupt("block \(id) does not match its id") }
        return d
    }
}

/// Directory objects by id, least recently used dropped first, within a byte budget (review finding 55).
struct DirectoryCache {
    let budget: Int
    private(set) var bytes = 0
    private var items: [ObjectID: (dir: Directory, size: Int, tick: UInt64)] = [:]
    private var order: [(ObjectID, UInt64)] = [] // use order (lazy: stale ticks are skipped)
    private var tick: UInt64 = 0
    init(budget: Int) { self.budget = budget }

    var count: Int { items.count }

    /// A rough size: each entry's name and fields, plus the object itself.
    static func size(_ d: Directory) -> Int { 64 + d.entries.reduce(0) { $0 + 96 + $1.name.utf8.count + ($1.modifier?.utf8.count ?? 0) } }

    mutating func get(_ id: ObjectID) -> Directory? {
        guard let e = items[id] else { return nil }
        tick += 1
        items[id]?.tick = tick
        order.append((id, tick))
        return e.dir
    }

    mutating func put(_ id: ObjectID, _ d: Directory) {
        let size = Self.size(d)
        guard size <= budget else { return }
        if let old = items[id] { bytes -= old.size }
        tick += 1
        items[id] = (d, size, tick)
        order.append((id, tick))
        bytes += size
        var i = 0
        while bytes > budget, i < order.count {
            let (oid, t) = order[i]; i += 1
            if let e = items[oid], e.tick == t { items[oid] = nil; bytes -= e.size }
        }
        if i > 0 { order.removeFirst(i) }
        if order.count > items.count * 4 + 1024 { // compact the stale ticks
            order = order.filter { items[$0.0]?.tick == $0.1 }
        }
    }
}

/// A DirectorySource over the server with a small cache (fs objects are immutable, so caching is safe).
public actor RemoteDirectorySource: DirectorySource {
    let client: SeafileClient
    let repo: RepoID
    private var cache: DirectoryCache
    /// The default budget: enough for the directories of a large library tree walk, bounded for the extension.
    public static let defaultCacheBytes = 64 << 20

    public init(client: SeafileClient, repo: RepoID, cacheBytes: Int = RemoteDirectorySource.defaultCacheBytes) {
        self.client = client; self.repo = repo; cache = DirectoryCache(budget: cacheBytes)
    }

    /// Warms the cache with every directory object reachable from `head` and new since `known`, in packs.
    public func prefetch(head: ObjectID, known: ObjectID?) async throws {
        let ids = try await client.fsIDList(repo, head: head, known: known, dirOnly: true)
        for (id, o) in try await client.fsObjects(repo, ids.filter { cache.get($0) == nil }) {
            if case .directory(let d) = o { cache.put(id, d) }
        }
    }

    public func directory(_ id: ObjectID) async throws -> Directory {
        if id.isEmpty { return Directory(entries: []) }
        if let d = cache.get(id) { return d }
        guard case .directory(let d)? = try await client.fsObjects(repo, [id])[id] else { throw SeafileError.corrupt("\(id) is not a directory") }
        cache.put(id, d)
        return d
    }
}
