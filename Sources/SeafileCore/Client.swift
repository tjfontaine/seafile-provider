import Foundation

public struct ServerInfo: Sendable, Equatable {
    public var version: String
    public var features: [String]
    /// OIDC/SAML single sign-on through the system browser (Seafile's client SSO).
    public var supportsClientSSO: Bool { features.contains("client-sso-via-local-browser") }
}

public struct Library: Sendable, Equatable {
    public var id: RepoID
    public var name: String
    public var type: String          // "repo" (mine), "srepo" (shared with me), "grepo" (group)
    public var permission: String    // "rw" or "r"
    public var encrypted: Bool
    public var headCommitID: ObjectID?
    public var version: Int
    public var isReadOnly: Bool { permission != "rw" }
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
    public nonisolated let userAgent = "seafile-provider/0.1 (SeafileCore)"

    public init(endpoints: EndpointSelector, transport: any HTTPTransport, accountToken: String? = nil, retry: RetryPolicy = .default) {
        self.endpoints = endpoints; self.transport = transport; self.accountToken = accountToken; self.retry = retry
    }

    public func setAccountToken(_ token: String?) { accountToken = token; syncTokens.removeAll() }

    // MARK: plumbing

    enum Auth { case none, account, sync(RepoID) }

    func send(_ path: String, method: String = "GET", query: [URLQueryItem] = [], auth: Auth = .account,
              headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 60,
              idempotent: Bool? = nil) async throws -> HTTPResponse {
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
        if !query.isEmpty { comps.queryItems = query }
        let req = HTTPRequest(method: method, url: comps.url!, headers: h, body: body, timeout: timeout)
        let t = transport
        let r: HTTPResponse
        do {
            r = try await retry.run(idempotent: idempotent ?? req.isIdempotent) { try await t.send(req) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await endpoints.invalidate() // the path may have changed: probe again next time
            throw SeafileError.transport(String(describing: error))
        }
        switch r.status {
        case 200..<300: return r
        case 401: throw SeafileError.unauthorized
        case 403:
            if case .sync(let repo) = auth { syncTokens[repo] = nil }
            throw SeafileError.forbidden
        case 404: throw SeafileError.notFound
        case 409, 412: throw SeafileError.conflict(serverFileID: nil)
        case 444: throw SeafileError.libraryDeleted // SEAF_HTTP_RES_REPO_DELETED
        default: throw SeafileError.server(status: r.status, body: String(decoding: r.body.prefix(300), as: UTF8.self))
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
        return ServerInfo(version: o["version"] as? String ?? "", features: o["features"] as? [String] ?? [])
    }

    /// Username/password sign-in (scratch tests; accounts without SSO). Returns and keeps the token.
    @discardableResult
    public func signIn(username: String, password: String) async throws -> String {
        var f = URLComponents(); f.queryItems = [.init(name: "username", value: username), .init(name: "password", value: password)]
        let body = Data((f.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let r = try await send("api2/auth-token/", method: "POST", auth: .none,
                               headers: ["Content-Type": "application/x-www-form-urlencoded"], body: body)
        guard let token = (try json(r) as? [String: Any])?["token"] as? String else { throw SeafileError.unauthorized }
        setAccountToken(token)
        return token
    }

    /// Client SSO, step 1: a link to open in the system browser (ASWebAuthenticationSession on the Mac).
    /// VERIFY-ON-SERVER: not yet exercised against a server with SSO configured (the test server has none).
    public func clientSSOLink() async throws -> (url: URL, pollToken: String) {
        let o = try json(try await send("api2/client-sso-link/", method: "POST", auth: .none, idempotent: false)) as? [String: Any]
        guard let s = o?["link"] as? String, let url = URL(string: s) else { throw SeafileError.corrupt("no sso link") }
        return (url, url.lastPathComponent)
    }

    /// Client SSO, step 2: poll until the person finishes signing in; returns the account token when done.
    /// VERIFY-ON-SERVER (see above).
    public func pollClientSSO(_ pollToken: String) async throws -> String? {
        let o = try json(try await send("api2/client-sso-link/\(pollToken)/", auth: .none)) as? [String: Any]
        guard (o?["status"] as? String) == "success", let t = o?["apiToken"] as? String else { return nil }
        setAccountToken(t)
        return t
    }

    public func libraries() async throws -> [Library] {
        let list = try json(try await send("api2/repos/")) as? [[String: Any]] ?? []
        return list.compactMap { o in
            guard let id = (o["id"] as? String).flatMap(RepoID.init) else { return nil }
            let enc: Bool = (o["encrypted"] as? Bool) ?? ((o["encrypted"] as? NSNumber)?.boolValue ?? false)
            return Library(id: id, name: o["name"] as? String ?? "", type: o["type"] as? String ?? "repo",
                           permission: o["permission"] as? String ?? "r", encrypted: enc,
                           headCommitID: (o["head_commit_id"] as? String).flatMap(ObjectID.init),
                           version: (o["version"] as? NSNumber)?.intValue ?? 1)
        }
    }

    /// The per-library sync token (`download-info`). Creates a token on the server the first time: never
    /// call this against a server with real data from tests.
    public func syncToken(_ repo: RepoID) async throws -> String {
        if let t = syncTokens[repo] { return t }
        let o = try json(try await send("api2/repos/\(repo.value)/download-info/")) as? [String: Any]
        guard let t = o?["token"] as? String, !t.isEmpty else { throw SeafileError.forbidden }
        syncTokens[repo] = t
        return t
    }

    // MARK: sync protocol reads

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
        let list = try json(try await send("seafhttp/repo/\(repo.value)/fs-id-list/", query: q, auth: .sync(repo), timeout: 300)) as? [String] ?? []
        return try list.map { guard let id = ObjectID($0) else { throw SeafileError.corrupt("bad fs id") }; return id }
    }

    /// Fetches fs objects in packs; every object is verified against its id before it is returned.
    public func fsObjects(_ repo: RepoID, _ ids: [ObjectID], repoVersion: Int = 1, batch: Int = 2000) async throws -> [ObjectID: FSObject] {
        var out: [ObjectID: FSObject] = [:]
        var todo = ids.filter { !$0.isEmpty }
        while !todo.isEmpty {
            let ask = Array(todo.prefix(batch))
            let body = try JSONSerialization.data(withJSONObject: ask.map(\.hex))
            let r = try await send("seafhttp/repo/\(repo.value)/pack-fs/", method: "POST", auth: .sync(repo), body: body, idempotent: true)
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

/// A DirectorySource over the server with a small cache (fs objects are immutable, so caching is safe).
public actor RemoteDirectorySource: DirectorySource {
    let client: SeafileClient
    let repo: RepoID
    private var cache: [ObjectID: Directory] = [:]

    public init(client: SeafileClient, repo: RepoID) { self.client = client; self.repo = repo }

    /// Warms the cache with every directory object reachable from `head` and new since `known`, in packs.
    public func prefetch(head: ObjectID, known: ObjectID?) async throws {
        let ids = try await client.fsIDList(repo, head: head, known: known, dirOnly: true)
        for (id, o) in try await client.fsObjects(repo, ids.filter { cache[$0] == nil }) {
            if case .directory(let d) = o { cache[id] = d }
        }
    }

    public func directory(_ id: ObjectID) async throws -> Directory {
        if id.isEmpty { return Directory(entries: []) }
        if let d = cache[id] { return d }
        guard case .directory(let d)? = try await client.fsObjects(repo, [id])[id] else { throw SeafileError.corrupt("\(id) is not a directory") }
        if cache.count > 200_000 { cache.removeAll() }
        cache[id] = d
        return d
    }
}
