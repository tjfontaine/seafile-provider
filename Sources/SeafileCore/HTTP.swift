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

    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 60) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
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
    public init(session: URLSession = .shared) { self.session = session }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = request.body
        let (data, resp) = try await session.data(for: r)
        guard let h = resp as? HTTPURLResponse else { throw SeafileError.transport("not an HTTP response") }
        var headers: [String: String] = [:]
        for (k, v) in h.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        return HTTPResponse(status: h.statusCode, headers: headers, body: data)
    }
}

/// Errors in words the app can show (plain-words mapping lives in the app; these carry the facts).
public enum SeafileError: Error, Equatable, Sendable {
    case transport(String)                 // could not talk to the server at all
    case unreachable([String])             // no endpoint answered (hosts tried)
    case unauthorized                      // account token bad or revoked: sign in again
    case forbidden                         // sync token bad, or no permission on this library
    case notFound
    case libraryDeleted
    case conflict(serverFileID: ObjectID?) // the server's copy is not the version we edited
    case server(status: Int, body: String)
    case corrupt(String)                   // the server sent something that fails verification
    case libraryEncrypted                  // not supported: the client never syncs encrypted libraries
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
                    try await Task.sleep(for: delay(afterAttempt: attempt)); continue
                }
                return r
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard idempotent, attempt < maxAttempts else { throw error }
                try await Task.sleep(for: delay(afterAttempt: attempt))
            }
        }
    }
}
