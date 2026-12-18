import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A websocket, abstracted so tests can script it.
public protocol WebSocketConnection: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

public protocol WebSocketFactory: Sendable {
    func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection
}

public struct URLSessionWebSocketFactory: WebSocketFactory {
    public init() {}
    public func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let task = URLSession.shared.webSocketTask(with: r)
        task.resume()
        return URLSessionWS(task: task)
    }
}

struct URLSessionWS: WebSocketConnection, @unchecked Sendable { // URLSessionWebSocketTask is thread-safe
    let task: URLSessionWebSocketTask
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        @unknown default: return ""
        }
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
}

/// Seafile notification-server messages (seafile-server `notification-server/`, protocol as used by
/// SeaDrive >= 3.0.1). VERIFY-ON-SERVER: the test server runs without the notification
/// server today; the message shapes below follow the upstream source and are covered only by unit tests.
public enum NotificationMessage: Equatable, Sendable {
    case repoUpdate(RepoID, ObjectID?)
    case jwtExpired(RepoID)
    case fileLockChanged(RepoID)
    case folderPermChanged(RepoID)
    case other(String)

    public static func parse(_ text: String) -> NotificationMessage? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let type = o["type"] as? String else { return nil }
        let c = o["content"] as? [String: Any] ?? [:]
        let repo = (c["repo_id"] as? String).flatMap(RepoID.init)
        switch type {
        case "repo-update": return repo.map { .repoUpdate($0, (c["commit_id"] as? String).flatMap(ObjectID.init)) }
        case "jwt-expired": return repo.map { .jwtExpired($0) }
        case "file-lock-changed": return repo.map { .fileLockChanged($0) }
        case "folder-perm-changed": return repo.map { .folderPermChanged($0) }
        default: return .other(type)
        }
    }

    public static func subscribe(_ repos: [(RepoID, String)]) -> String {
        let content: [String: Any] = ["repos": repos.map { ["id": $0.0.value, "jwt_token": $0.1] }]
        let d = try! JSONSerialization.data(withJSONObject: ["type": "subscribe", "content": content], options: [.sortedKeys])
        return String(decoding: d, as: UTF8.self)
    }
}

extension SeafileClient {
    /// A JWT for the notification server (`/seafhttp/repo/<id>/jwt-token`, needs the notification server on).
    public func notificationJWT(_ repo: RepoID) async throws -> String {
        let o = try json(try await send("seafhttp/repo/\(repo.value)/jwt-token", auth: .sync(repo))) as? [String: Any]
        guard let t = o?["jwt_token"] as? String else { throw SeafileError.corrupt("no jwt") }
        return t
    }
}

/// Tells the engine which libraries changed: pushed by the notification server when it runs (changes in
/// seconds), otherwise by polling all heads in one request (`head-commits-multi`) every `pollInterval`.
/// Push is retried every `pushRetry`; polling keeps going meanwhile, so nothing depends on push working.
public actor ChangeWatcher {
    public enum Mode: String, Sendable { case push, polling }
    public enum Event: Sendable, Equatable { case changed(RepoID), modeChanged(Mode) }

    let client: SeafileClient
    let websockets: (any WebSocketFactory)?
    public var pollInterval: Duration
    public var pushRetry: Duration
    private var repos: [RepoID] = []
    private var heads: [RepoID: ObjectID] = [:]
    public private(set) var mode: Mode = .polling
    private var continuation: AsyncStream<Event>.Continuation?
    private var tasks: [Task<Void, Never>] = []

    public init(client: SeafileClient, websockets: (any WebSocketFactory)? = URLSessionWebSocketFactory(),
                pollInterval: Duration = .seconds(30), pushRetry: Duration = .seconds(300)) {
        self.client = client; self.websockets = websockets; self.pollInterval = pollInterval; self.pushRetry = pushRetry
    }

    public func setRepos(_ r: [RepoID]) { repos = r }

    /// Starts watching; the stream ends when `stop()` is called.
    public func start() -> AsyncStream<Event> {
        let (stream, cont) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(256))
        continuation = cont
        tasks.append(Task { await self.pollLoop() })
        if websockets != nil { tasks.append(Task { await self.pushLoop() }) }
        return stream
    }

    public func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        continuation?.finish()
        continuation = nil
    }

    /// One poll now (also used after wake from sleep and network changes).
    public func pollOnce() async {
        guard !repos.isEmpty, let now = try? await client.headCommits(repos) else { return }
        for (r, c) in now where heads[r] != c {
            let first = heads[r] == nil
            heads[r] = c
            if !first { continuation?.yield(.changed(r)) }
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            await pollOnce()
            // while push works, poll rarely as a safety net
            try? await Task.sleep(for: mode == .push ? pollInterval * 10 : pollInterval)
        }
    }

    private func setMode(_ m: Mode) {
        guard m != mode else { return }
        mode = m
        continuation?.yield(.modeChanged(m))
    }

    private func pushLoop() async {
        while !Task.isCancelled {
            do {
                try await runPush()
            } catch {
                setMode(.polling)
            }
            try? await Task.sleep(for: pushRetry)
        }
    }

    func runPush() async throws {
        guard let websockets, !repos.isEmpty else { throw CancellationError() }
        var subs: [(RepoID, String)] = []
        for r in repos { subs.append((r, try await client.notificationJWT(r))) }
        let base = try await client.endpoints.select()
        var c = URLComponents(url: base.appending(path: "notification"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "https" ? "wss" : "ws"
        let ws = try await websockets.connect(c.url!, headers: ["User-Agent": client.userAgent])
        defer { ws.close() }
        try await ws.send(NotificationMessage.subscribe(subs))
        setMode(.push)
        while !Task.isCancelled {
            let text = try await ws.receive()
            switch NotificationMessage.parse(text) {
            case .repoUpdate(let r, let commit)?:
                if let commit { heads[r] = commit }
                continuation?.yield(.changed(r))
            case .jwtExpired(let r)?:
                try await ws.send(NotificationMessage.subscribe([(r, try await client.notificationJWT(r))]))
            case .folderPermChanged(let r)?, .fileLockChanged(let r)?:
                continuation?.yield(.changed(r))
            default:
                break
            }
        }
    }
}
