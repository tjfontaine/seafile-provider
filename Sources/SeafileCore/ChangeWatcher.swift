import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A websocket, abstracted so tests can script it.
public protocol WebSocketConnection: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    /// A websocket ping; returns when the pong arrives (review finding 34).
    func ping() async throws
    func close()
}

extension WebSocketConnection {
    public func ping() async throws {}
}

public protocol WebSocketFactory: Sendable {
    func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection
}

public struct URLSessionWebSocketFactory: WebSocketFactory {
    public init() {}
    /// The session websockets are opened on.
    public static var session: URLSession { URLSessionTransport.secureSession }
    public func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        // the client's session: no cookie store or cache, same TLS policy (review finding 66)
        let task = Self.session.webSocketTask(with: r)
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
    // VERIFY-ON-MAC (handoff VERIFY 18): sendPing's handler runs once per ping, also when the socket is closed.
    func ping() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }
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
        struct Entry: Encodable {
            let id: String
            let jwt_token: String
        }
        struct Content: Encodable {
            let repos: [Entry]
        }
        struct Payload: Encodable {
            let type: String
            let content: Content
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = Payload(
            type: "subscribe",
            content: Content(repos: repos.map { Entry(id: $0.0.value, jwt_token: $0.1) })
        )
        guard let d = try? encoder.encode(payload) else { return "{}" }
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
    /// The push socket is pinged this often; no pong within `pingTimeout` closes it, so a dead connection
    /// is noticed and polling takes over (review finding 34).
    public var pingInterval: Duration
    public var pingTimeout: Duration
    private var repos: [RepoID] = []
    /// The socket in use, and whether it was closed to subscribe again (library list changed).
    private var socket: (any WebSocketConnection)?
    private var resubscribe = false
    private var socketGen = 0
    private var heads: [RepoID: ObjectID] = [:]
    public private(set) var mode: Mode = .polling
    private var continuation: AsyncStream<Event>.Continuation?
    private var tasks: [Task<Void, Never>] = []
    /// The wait before the next push attempt: ended early when the library list changes (finding 72b).
    private var retryNap: Task<Void, Never>?
    /// False: push only. The app's ServerWatch polls the library list itself (review finding 72).
    let polls: Bool
    /// Told the poll wait each time it changes (finding 254, Mac VERIFY 141: the 30 s / 1 / 2 min backoff
    /// could not be seen while the server was down). Lines carry no names: the unified log shows them.
    private var pollLog: (@Sendable (String) -> Void)?
    public func setPollLog(_ f: (@Sendable (String) -> Void)?) { pollLog = f }

    /// The line for a poll wait: the wait, why, and when the next poll is.
    static func pollLine(_ delay: Duration, push: Bool, failures: Int, now: Date = Date()) -> String {
        let secs = Int(delay.components.seconds)
        let next = ISO8601DateFormatter.seafileFormat(now.addingTimeInterval(TimeInterval(secs)))
        let why = push ? "push connected" : failures == 0 ? "polling" : "\(failures) failed poll(s) in a row"
        return "poll interval \(secs)s (\(why)); next poll \(next)"
    }

    public init(client: SeafileClient, websockets: (any WebSocketFactory)? = URLSessionWebSocketFactory(),
                pollInterval: Duration = .seconds(30), pushRetry: Duration = .seconds(300),
                pingInterval: Duration = .seconds(30), pingTimeout: Duration = .seconds(10), polls: Bool = true) {
        self.client = client; self.websockets = websockets; self.pollInterval = pollInterval; self.pushRetry = pushRetry
        self.pingInterval = pingInterval; self.pingTimeout = pingTimeout; self.polls = polls
    }

    /// The libraries to watch. A change while push is connected reconnects at once with the new list, so
    /// a library added later is pushed too (review finding 34).
    public func setRepos(_ r: [RepoID]) {
        let changed = Set(r) != Set(repos)
        repos = r
        if changed, let socket { resubscribe = true; socket.close() }
        // not connected (no libraries yet, or a failed attempt): try now with the new list rather than
        // after `pushRetry` (finding 72b: the app started with none and waited five minutes)
        else if changed, socket == nil, !r.isEmpty { retryNap?.cancel() }
    }

    /// Starts watching; the stream ends when `stop()` is called.
    public func start() -> AsyncStream<Event> {
        let (stream, cont) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(256))
        continuation = cont
        if polls { tasks.append(Task { await self.pollLoop() }) }
        if websockets != nil { tasks.append(Task { await self.pushLoop() }) }
        return stream
    }

    public func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        retryNap?.cancel(); retryNap = nil
        socket?.close()
        socket = nil
        continuation?.finish()
        continuation = nil
    }

    /// One poll now (also used after wake from sleep and network changes). False: the server didn't answer.
    @discardableResult
    public func pollOnce() async -> Bool {
        guard !repos.isEmpty else { return true }
        guard let now = try? await client.headCommits(repos) else { return false }
        for (r, c) in now where heads[r] != c {
            let first = heads[r] == nil
            heads[r] = c
            if !first { continuation?.yield(.changed(r)) }
        }
        return true
    }

    /// Polls that fail back off, doubling up to this many intervals (finding 207: every 30 s regardless).
    static let maxPollBackoff = 16

    /// The wait after a poll: `failures` in a row double it, up to `maxPollBackoff` intervals.
    static func pollDelay(_ interval: Duration, push: Bool, failures: Int) -> Duration {
        if push { return interval * 10 } // while push works, poll rarely as a safety net
        return interval * min(1 << min(failures, 4), maxPollBackoff)
    }

    /// Polls failed in a row, and the wait before the next one. The wait ends early, and the count starts
    /// over, as soon as the server is known to answer again (finding 266, Mac VERIFY 166: recovery sat out
    /// the whole 480 s backoff after the server came back): push connected, or another request answered.
    private var pollFailures = 0
    private var pollNap: Task<Void, Never>?

    private func pollLoop() async {
        var last: Duration?
        while !Task.isCancelled {
            pollFailures = await pollOnce() ? 0 : pollFailures + 1
            let d = Self.pollDelay(pollInterval, push: mode == .push, failures: pollFailures)
            if d != last { pollLog?(Self.pollLine(d, push: mode == .push, failures: pollFailures)); last = d }
            let nap = Task { _ = try? await Task.sleep(for: d) }
            pollNap = nap
            await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
            pollNap = nil
        }
    }

    /// The server answered another request: a backed-off poll runs now (266). Nothing changes while
    /// polls succeed.
    public func serverAnswered() {
        guard pollFailures > 0 else { return }
        pollFailures = 0
        pollNap?.cancel()
    }

    private func setMode(_ m: Mode) {
        guard m != mode else { return }
        mode = m
        if m == .push { serverAnswered() } // push connected: the server is back (266)
        continuation?.yield(.modeChanged(m))
    }

    private func pushLoop() async {
        while !Task.isCancelled {
            do {
                try await runPush()
            } catch {
                if resubscribe && !Task.isCancelled { resubscribe = false; continue } // reconnect now with the new list
                setMode(.polling)
            }
            let d = pushRetry
            let nap = Task { _ = try? await Task.sleep(for: d) }
            retryNap = nap
            await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
            retryNap = nil
        }
    }

    /// Pings `ws` every `pingInterval`; closes it when a pong does not come back in `pingTimeout`.
    nonisolated func keepAlive(_ ws: any WebSocketConnection, interval: Duration, timeout: Duration) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            if Task.isCancelled { return }
            let answered = Mutex(false)
            let ping = Task { do { try await ws.ping(); answered.withLock { $0 = true } } catch {} }
            let deadline = ContinuousClock.now + timeout
            while !answered.withLock({ $0 }), ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if !answered.withLock({ $0 }) { ping.cancel(); ws.close(); return }
        }
    }

    /// JWTs fetched at once per push connect: one request each, so many libraries took a round trip
    /// apiece before push started (review finding 45).
    static let jwtInFlight = 8

    /// `fetch` for every repo, at most `maxInFlight` at once, results in the input order.
    static func fetchAll(_ repos: [RepoID], maxInFlight: Int,
                         _ fetch: @escaping @Sendable (RepoID) async throws -> String) async throws -> [(RepoID, String)] {
        var out = [String?](repeating: nil, count: repos.count)
        try await withThrowingTaskGroup(of: (Int, String).self) { g in
            var next = 0
            func add() { let i = next, r = repos[i]; next += 1; g.addTask { (i, try await fetch(r)) } }
            while next < min(maxInFlight, repos.count) { add() }
            while let (i, t) = try await g.next() {
                out[i] = t
                if next < repos.count { add() }
            }
        }
        return zip(repos, out).map { ($0, $1!) }
    }

    func runPush() async throws {
        guard let websockets, !repos.isEmpty else { throw CancellationError() }
        let client = self.client
        let subs = try await Self.fetchAll(repos, maxInFlight: Self.jwtInFlight) { try await client.notificationJWT($0) }
        let base = try await client.endpoints.select()
        var c = URLComponents(url: base.appending(path: "notification"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "https" ? "wss" : "ws"
        let ws = try await websockets.connect(c.url!, headers: ["User-Agent": client.userAgent])
        socket = ws
        socketGen += 1
        let gen = socketGen
        let pinger = Task { [pingInterval, pingTimeout] in await self.keepAlive(ws, interval: pingInterval, timeout: pingTimeout) }
        defer { pinger.cancel(); ws.close(); if socketGen == gen { socket = nil } }
        try await ws.send(NotificationMessage.subscribe(subs))
        setMode(.push)
        while !Task.isCancelled {
            // a receive that ignores cancellation is ended by closing the socket (review finding 34)
            let text = try await withTaskCancellationHandler { try await ws.receive() } onCancel: { ws.close() }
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
