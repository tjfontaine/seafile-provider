import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval
    /// The most bytes of response body accepted; a longer answer fails with `SeafileError.corrupt` and,
    /// with the client's own session, is cut off while it streams in (review finding 21).
    public var maxResponseBytes: Int
    /// The body as a file instead of `body` (a detached upload-session chunk, DetachedUpload.swift).
    public var bodyFile: URL?
    /// Send so the transfer outlives this process (a `DetachableTransport`); the transport owns `bodyFile`.
    public var detached: DetachedTransfer?

    /// Big enough for the largest block (FileLayout.maxBlockSize) plus slack; listings ask for more.
    public static let defaultMaxResponseBytes = 72 << 20

    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 60,
                maxResponseBytes: Int = HTTPRequest.defaultMaxResponseBytes) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
        self.maxResponseBytes = maxResponseBytes
    }

    var isIdempotent: Bool { ["GET", "HEAD", "PUT", "DELETE", "OPTIONS"].contains(method) }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }
}

/// The one seam between SeafileCore and the network: URLSession in the app, fakes in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public struct URLSessionTransport: HTTPTransport {
    let session: URLSession
    let streaming: StreamingDelegate?
    /// The client's own session (no redirects, no cache, no cookies, response size enforced while it
    /// streams in). A caller-supplied `session` gets the size check after the fact only.
    public init() { session = Self.secureSession; streaming = Self.sharedDelegate }
    public init(session: URLSession) { self.session = session; streaming = nil }

    static let sharedDelegate = StreamingDelegate()

    /// Ephemeral, with no URL cache and no cookie store, so authenticated responses are never written to
    /// disk (review finding 26); redirects are refused and the 3xx answer is returned as it is, so the
    /// token or a form password never follows a redirect to another host (review finding 18). Seafile's
    /// API does not redirect.
    public static let secureSession: URLSession =
        URLSession(configuration: secureConfiguration(), delegate: sharedDelegate, delegateQueue: nil)

    public static func secureConfiguration(_ base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration {
        let c = base
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        return c
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = request.body
        // a body file is streamed from disk, not read into memory (a detached chunk is up to 64 MiB); no
        // detached transfers here, so the file, owned by the transport, goes when the request ends
        defer { if request.detached != nil, let f = request.bodyFile { try? FileManager.default.removeItem(at: f) } }
        let data: Data, resp: URLResponse
        if let streaming {
            let task = request.bodyFile.map { session.uploadTask(with: r, fromFile: $0) } ?? session.dataTask(with: r)
            (data, resp) = try await streaming.run(task, limit: request.maxResponseBytes)
        } else if let f = request.bodyFile {
            (data, resp) = try await session.upload(for: r, fromFile: f)
        } else {
            (data, resp) = try await session.data(for: r)
        }
        guard data.count <= request.maxResponseBytes else { throw SeafileError.corrupt("response larger than \(request.maxResponseBytes) bytes") }
        guard let h = resp as? HTTPURLResponse else { throw SeafileError.transport("not an HTTP response") }
        var headers: [String: String] = [:]
        for (k, v) in h.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        return HTTPResponse(status: h.statusCode, headers: headers, body: data)
    }
}

/// Session delegate for the client's own session: collects each task's body up to its limit (cancelling
/// the task past it), refuses every redirect (the 3xx response is handed back instead) and finishes the
/// waiting caller when the task completes.
public final class StreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Pending {
        var data = Data()
        var limit: Int
        var response: URLResponse?
        var continuation: CheckedContinuation<(Data, URLResponse), any Error>
    }
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]

    func run(_ task: URLSessionDataTask, limit: Int) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, URLResponse), any Error>) in
                lock.lock(); pending[task.taskIdentifier] = Pending(limit: limit, continuation: c); lock.unlock()
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private func take(_ id: Int) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        return pending.removeValue(forKey: id)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var p = pending[dataTask.taskIdentifier] else { lock.unlock(); return }
        if p.data.count + data.count > p.limit {
            pending[dataTask.taskIdentifier] = nil
            lock.unlock()
            dataTask.cancel()
            p.continuation.resume(throwing: SeafileError.corrupt("response larger than \(p.limit) bytes"))
            return
        }
        p.data.append(data)
        pending[dataTask.taskIdentifier] = p
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let p = take(task.taskIdentifier) else { return }
        if let error {
            if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled {
                p.continuation.resume(throwing: CancellationError())
            } else {
                p.continuation.resume(throwing: error)
            }
            return
        }
        guard let r = task.response else { p.continuation.resume(throwing: SeafileError.transport("no response")); return }
        p.continuation.resume(returning: (p.data, r))
    }
}

/// Which origins a request may go to in the clear. https (and wss) always; plain http (and ws) only to a
/// loopback host or to an origin the person allowed for that exact address. Applied to every request the
/// client makes, including upload links the server hands back, so the token, the password and the
/// token-bearing upload URLs never travel in the clear to a host nobody consented to (review finding 17).
public struct OriginPolicy: Sendable, Equatable {
    public var allowedInsecure: Set<String>
    public init(allowedInsecure: Set<String> = []) { self.allowedInsecure = allowedInsecure }

    /// "scheme://host:port", lowercased, with the scheme's default port filled in (ws counts as http).
    public static func origin(_ url: URL) -> String? {
        guard var scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if scheme == "ws" { scheme = "http" }
        if scheme == "wss" { scheme = "https" }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    public static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return h == "localhost" || h == "::1" || h.hasPrefix("127.")
    }

    public func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        switch scheme {
        case "https", "wss": return true
        case "http", "ws": return Self.isLoopback(host) || Self.origin(url).map(allowedInsecure.contains) == true
        default: return false
        }
    }

    public func check(_ url: URL) throws {
        guard allows(url) else { throw SeafileError.insecureTransport(url.host ?? "") }
    }
}

/// A transport that refuses requests the origin policy does not allow, before anything is sent.
public struct GuardedTransport: DetachableTransport {
    public let inner: any HTTPTransport
    public let policy: OriginPolicy
    public init(_ inner: any HTTPTransport, policy: OriginPolicy) { self.inner = inner; self.policy = policy }
    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do { try policy.check(request.url) } catch {
            // refused before any transport took it: a detached chunk's file goes here (DetachableTransport)
            if request.detached != nil, let f = request.bodyFile { try? FileManager.default.removeItem(at: f) }
            throw error
        }
        return try await inner.send(request)
    }
    public var detaches: Bool { (inner as? any DetachableTransport)?.detaches ?? false }
    public func settleEarlier(key: String) async { await (inner as? any DetachableTransport)?.settleEarlier(key: key) }
    public func cancelDetached(key: String) async { await (inner as? any DetachableTransport)?.cancelDetached(key: key) }
    public func uploadLanded(key: String) { (inner as? any DetachableTransport)?.uploadLanded(key: key) }
}

/// Errors in words the app can show (plain-words mapping lives in the app; these carry the facts).
/// Query strings and form bodies encoded the way the server decodes them (finding 187). Django reads
/// both as `application/x-www-form-urlencoded`, where "+" is a space; Foundation's query items leave
/// "+" (and "&", "=", ";" in some places) as they are, so a path with "+" named another file. Only
/// ASCII letters, digits and "-._~/" go out as they are; everything else is percent-encoded as UTF-8.
public enum FormEncoding {
    static let allowed: CharacterSet = {
        var s = CharacterSet()
        s.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        return s
    }()
    public static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
    /// For `URLComponents.percentEncodedQueryItems`.
    public static func items(_ q: [URLQueryItem]) -> [URLQueryItem] {
        q.map { URLQueryItem(name: encode($0.name), value: $0.value.map(encode)) }
    }
    public static func body(_ fields: [(String, String)]) -> Data {
        Data(fields.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&").utf8)
    }
}

public enum SeafileError: Error, Equatable, Sendable {
    case transport(String)                 // could not talk to the server at all
    case unreachable([String])             // no endpoint answered (hosts tried)
    /// Three failures told apart (P1 2026-12-19: a name that didn't resolve showed the Local Network
    /// hint). Each has its own sentence; only the third is about the Local Network setting.
    case hostNotFound(String)              // the name doesn't resolve (NSURLErrorCannotFindHost, DNSLookupFailed)
    case connectionRefused(String)         // the host refused the connection (ECONNREFUSED)
    case localNetworkDenied(String)        // macOS Local Network privacy refused it (TN3179: localNetworkDenied)
    case unauthorized                      // account token bad or revoked: sign in again
    case twoFactorRequired                 // api2/auth-token/ returned 400 + X-Seafile-OTP: required
    case forbidden                         // sync token bad, or no permission on this library
    case notFound
    case libraryDeleted
    case conflict(serverFileID: ObjectID?) // the server's copy is not the version we edited
    case server(status: Int, body: String)
    case corrupt(String)                   // the server sent something that fails verification
    case libraryEncrypted                  // not supported: the client never syncs encrypted libraries
    case insecureTransport(String)         // refused: plain http to a host the person did not allow (host)
    /// The fork refused a conditional rename, move or delete: the item is not the one expected (its id
    /// now; nil when it is gone). Nothing in the request happened (finding 245).
    case preconditionFailed(currentID: ObjectID?)
    /// A case-insensitive library already holds this name in another case (the existing name).
    case nameCollision(existing: String?)
}

/// Retries for idempotent requests on transport errors and transient statuses, with exponential backoff.
public struct RetryPolicy: Sendable {
    public var maxAttempts: Int
    public var baseDelay: Duration
    public var maxDelay: Duration
    public static let `default` = RetryPolicy(maxAttempts: 4, baseDelay: .milliseconds(250), maxDelay: .seconds(8))
    public static let none = RetryPolicy(maxAttempts: 1, baseDelay: .zero, maxDelay: .zero)

    public init(maxAttempts: Int, baseDelay: Duration, maxDelay: Duration) {
        self.maxAttempts = maxAttempts; self.baseDelay = baseDelay; self.maxDelay = maxDelay
    }

    static let transientStatuses: Set<Int> = [408, 429, 500, 502, 503, 504]

    func delay(afterAttempt n: Int) -> Duration {
        min(maxDelay, baseDelay * (1 << min(n - 1, 16)))
    }

    /// Runs `op`, retrying while the result is transient. Non-idempotent requests are tried once
    /// (a POST that timed out may have happened; the caller must check, not blindly repeat).
    public func run(idempotent: Bool, _ op: @Sendable () async throws -> HTTPResponse) async throws -> HTTPResponse {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let r = try await op()
                if idempotent, Self.transientStatuses.contains(r.status), attempt < maxAttempts {
                    var wait = delay(afterAttempt: attempt)
                    // Seahub's per-user limiter returns whole seconds. Exponential
                    // backoff alone can exhaust every attempt in the same window.
                    if r.status == 429, let raw = r.headers.first(where: { $0.key.lowercased() == "retry-after" })?.value {
                        let value = raw.trimmingCharacters(in: .whitespaces)
                        guard let seconds = Int(value), (0...60).contains(seconds) else { return r }
                        wait = max(wait, .seconds(seconds))
                    }
                    try await Task.sleep(for: wait); continue
                }
                return r
            } catch let e where SeafileClient.isCancellation(e) {
                throw CancellationError() // never retried: someone asked for it to stop (review finding 30)
            } catch SeafileError.insecureTransport(let host) {
                throw SeafileError.insecureTransport(host)
            } catch {
                guard idempotent, attempt < maxAttempts else { throw error }
                try await Task.sleep(for: delay(afterAttempt: attempt))
            }
        }
    }
}

extension SeafileError {
    /// The URL loading error as one of the network failures told apart, nil for any other. Read from the
    /// error and its underlying errors: NSURLErrorCannotFindHost (-1003) or NSURLErrorDNSLookupFailed
    /// (-1006) is a name that doesn't resolve; ECONNREFUSED, as an underlying POSIX error or CFNetwork's
    /// stream error keys (domain 1, POSIX), is a refusal. Local Network denial has no error of its own
    /// (TN3179: "There's no general API that returns whether the current process has local network
    /// access"); the app finds it with an NWConnection (LocalNetworkCheck) and makes it this error.
    public static func network(_ error: any Error, host: String) -> SeafileError? {
        if let s = error as? SeafileError {
            switch s { case .hostNotFound, .connectionRefused, .localNetworkDenied: return s; default: return nil }
        }
        var e: NSError? = error as NSError
        var depth = 0
        while let ns = e, depth < 6 {
            if ns.domain == NSURLErrorDomain, ns.code == -1003 || ns.code == -1006 { return .hostNotFound(host) }
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ECONNREFUSED) { return .connectionRefused(host) }
            if (ns.userInfo["_kCFStreamErrorDomainKey"] as? NSNumber)?.intValue == 1,
               (ns.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.intValue == Int(ECONNREFUSED) { return .connectionRefused(host) }
            e = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return nil
    }

    /// Any of the ways the server couldn't be reached.
    public var isNetwork: Bool {
        switch self { case .transport, .unreachable, .hostNotFound, .connectionRefused, .localNetworkDenied: true; default: false }
    }
}
