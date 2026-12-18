/// Large uploads through a background URLSession, so they continue while the extension is suspended.
/// Bodies are spooled to a file first (background sessions upload from files). A cancelled request
/// cancels its task (review finding 9); tasks left by an earlier process are cancelled at start and the
/// spool swept, so an old upload can never land after a newer one (the journal re-runs what is needed).
/// VERIFY-ON-MAC: background sessions in a File Provider extension need `sharedContainerIdentifier` set
/// to the App Group; confirm the system relaunches the extension for `handleEventsForBackgroundURLSession`
/// equivalents (File Provider extensions have no app delegate; completion events arrive on the next launch).
final class BackgroundTransport: NSObject, HTTPTransport, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let registry = Mutexed<[String: BackgroundTransport]>([:])

    static func shared(accountID: String) -> BackgroundTransport {
        registry.with { r in
            if let t = r[accountID] { return t }
            let t = BackgroundTransport(identifier: "\(AppGroup.bundlePrefix).bg.\(AccountID.pathComponent(accountID))")
            r[accountID] = t
            return t
        }
    }

    private struct Pending {
        var continuation: CheckedContinuation<HTTPResponse, any Error>
        var body = Data()
        var spooled: URL?
    }

    private var session: URLSession!
    private let pending = Mutexed<[Int: Pending]>([:])
    private let spool: URL

    init(identifier: String) {
        spool = AppGroup.container.appendingPathComponent("spool", isDirectory: true)
        super.init()
        try? FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        session = URLSession(configuration: Self.configuration(identifier), delegate: self, delegateQueue: nil)
        let spoolDir = spool
        session.getAllTasks { stale in
            // Nothing of this process has started yet: every task here belongs to an earlier one.
            for t in stale { t.cancel() }
            for f in (try? FileManager.default.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    static func configuration(_ identifier: String) -> URLSessionConfiguration {
        #if os(Linux)
        // Linux type-check only: swift-corelibs-foundation has no background sessions.
        return .default
        #else
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sharedContainerIdentifier = AppGroup.identifier
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForResource = 6 * 3600
        // nothing authenticated kept on disk (review finding 26)
        return URLSessionTransport.secureConfiguration(config)
        #endif
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        var file: URL?
        if let body = request.body {
            let f = spool.appendingPathComponent(UUID().uuidString)
            try body.write(to: f)
            file = f
        }
        try Task.checkCancellation()
        let task: URLSessionTask = file.map { session.uploadTask(with: r, fromFile: $0) } ?? session.downloadTask(with: r)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<HTTPResponse, any Error>) in
                pending.with { $0[task.taskIdentifier] = Pending(continuation: c, spooled: file) }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        pending.with { $0[dataTask.taskIdentifier]?.body.append(data) }
    }

    /// Never follow a redirect with the request's credentials (review finding 18).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let data = (try? Data(contentsOf: location)) ?? Data() // must be read before returning
        pending.with { $0[downloadTask.taskIdentifier]?.body = data }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let p = pending.with({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let f = p.spooled { try? FileManager.default.removeItem(at: f) }
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { p.continuation.resume(throwing: CancellationError()); return }
            p.continuation.resume(throwing: SeafileError.transport(Redact.text(error.localizedDescription))); return
        }
        guard let h = task.response as? HTTPURLResponse else {
            p.continuation.resume(throwing: SeafileError.transport("not an HTTP response")); return
        }
        var headers: [String: String] = [:]
        for (k, v) in h.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        p.continuation.resume(returning: HTTPResponse(status: h.statusCode, headers: headers, body: p.body))
    }
}

/// A tiny lock-protected box usable from synchronous delegate callbacks.
final class Mutexed<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}
