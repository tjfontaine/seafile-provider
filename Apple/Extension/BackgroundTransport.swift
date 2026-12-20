/// Large uploads through a background URLSession, so they continue while the extension is suspended.
/// Bodies are spooled to a file first (background sessions upload from files). A cancelled request
/// cancels its task (review finding 9); tasks left by an earlier process are cancelled at start and the
/// spool swept, so an old upload can never land after a newer one (the journal re-runs what is needed).
///
/// Detached chunks (DetachedUpload.swift, "Uploads that outlive the extension" in ARCHITECTURE.md) are the
/// exception: an upload-session PUT of a write answered early, from a chunk file in the App Group
/// container. Its task is registered with the system for the item (NSFileProviderManager.register, while
/// still suspended, as the header requires), and when the extension goes away (`detach`, then the engine's
/// shutdown cancels the call) the task is left running: the call ends, the transfer doesn't. A later
/// process finds such tasks by their description, keeps them, and the upload waits for them
/// (`settleEarlier`) before it asks the server's offset; an offset PUT is only ever accepted once, so a
/// chunk can never land twice or out of order. A delete still cancels them (`cancelDetached`).
/// VERIFY-ON-MAC: whether a registered task keeps the extension alive, and whether its completion
/// relaunches it (sessionSendsLaunchEvents; File Provider extensions have no app delegate).
final class BackgroundTransport: NSObject, DetachableTransport, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let registry = Mutexed<[String: BackgroundTransport]>([:])

    static func shared(accountID: String) -> BackgroundTransport {
        registry.with { r in
            if let t = r[accountID] { return t }
            let t = BackgroundTransport(identifier: "\(AppGroup.bundlePrefix).bg.\(AccountID.pathComponent(accountID))", accountID: accountID)
            r[accountID] = t
            return t
        }
    }

    typealias Register = @Sendable (URLSessionTask, ItemID) async -> Void

    private struct Pending {
        var continuation: CheckedContinuation<HTTPResponse, any Error>
        var body = Data()
        var spooled: URL?
    }

    private var session: URLSession!
    private let pending = Mutexed<[Int: Pending]>([:])
    /// This account's spool only; the sweep spares bodies of requests this process started (finding 61).
    private let spool: UploadSpool
    /// This account's chunk files (detached PUTs) and the detached transfers known here.
    private let chunks: URL
    private let detachedTasks = DetachedTasks()
    /// Set while the extension goes away: a cancelled detached call leaves its transfer running.
    private let detaching = Mutexed(false)
    /// Tells the system a detached task is an item's transfer; set by the runtime.
    private let register = Mutexed<Register?>(nil)
    /// Wakes the extension (a working-set signal): set by the runtime and kept after `detach`, since a
    /// chain's last chunk usually ends after the extension went (ChunkChain).
    private let wake = Mutexed<(@Sendable () async -> Void)?>(nil)
    /// Sessions an upload run of this process is sending (it continues itself): never chained here.
    private let claimed = Mutexed<Set<String>>([])
    /// Answers of detached chunks that no call waits for (their offset, for the chain).
    private let orphanBodies = Mutexed<[Int: Data]>([:])
    /// The startup scan (earlier tasks cancelled or kept, chunk files swept): waited for by settleEarlier.
    private var ready: Task<Void, Never>!
    private let log = Logger(subsystem: AppGroup.bundlePrefix, category: "transfer")

    init(identifier: String, accountID: String) {
        spool = UploadSpool(root: AppGroup.container, accountID: accountID)
        chunks = ChunkFiles.directory(root: AppGroup.container, accountID: accountID)
        super.init()
        session = URLSession(configuration: Self.configuration(identifier), delegate: self, delegateQueue: nil)
        let session = self.session!, spool = self.spool, chunks = self.chunks, detachedTasks = self.detachedTasks, log = self.log
        let started = startedHere, launched = Date()
        ready = Task {
            await spool.sweep {
                let tasks = await withCheckedContinuation { (c: CheckedContinuation<Unchecked<[URLSessionTask]>, Never>) in
                    session.getAllTasks { c.resume(returning: Unchecked($0)) }
                }
                // filtered here, not on the delegate queue: the filter takes the lock a send holds while
                // creating and recording its task (finding 71)
                started.cancelStale(tasks.value, id: { $0.taskIdentifier }, adopt: { t in
                    // an earlier launch's detached chunk: kept, and waited for by the next chunk of its session
                    guard let d = DetachedTransfer.parse(t.taskDescription), t.state == .running || t.state == .suspended else { return false }
                    detachedTasks.track(t.taskIdentifier, key: d.key, file: d.file, cancel: { t.cancel() })
                    if t.state == .suspended { t.resume() } // its process ended between registering and resuming it
                    return true
                }, cancel: { $0.cancel() })
            }
            let swept = ChunkFiles.sweep(chunks, keeping: detachedTasks.files, before: launched), kept = detachedTasks.count
            let u = ChunkFiles.usage(chunks)
            log.notice("start: \(kept, privacy: .public) detached chunk(s) still in flight, \(swept, privacy: .public) old chunk file(s) removed; chunk dir \(u.files, privacy: .public) file(s), \(u.bytes, privacy: .public) bytes")
        }
    }

    /// Task ids this process started on this session (the sweep cancels only the others).
    private let startedHere = StartedTasks()

    static func configuration(_ identifier: String) -> URLSessionConfiguration {
        #if os(Linux)
        // Linux type-check only: swift-corelibs-foundation has no background sessions.
        return .default
        #else
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        // required for a background session made by an app extension (Apple: sharedContainerIdentifier)
        config.sharedContainerIdentifier = AppGroup.identifier
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForResource = 6 * 3600
        // nothing authenticated kept on disk (review finding 26)
        return URLSessionTransport.secureConfiguration(config)
        #endif
    }

    // MARK: detached chunks

    var detaches: Bool { true }

    /// A runtime starts using this transport: calls are cancelled with their transfers again, and detached
    /// tasks are registered for their items through `register`.
    func attach(register r: Register?, wake w: (@Sendable () async -> Void)? = nil) {
        detaching.with { $0 = false }
        register.with { $0 = r }
        if let w { wake.with { $0 = w } }
    }

    /// The extension is going away: detached calls cancelled from here on leave their transfers running.
    func detach() {
        detaching.with { $0 = true }
        register.with { $0 = nil }
        claimed.with { $0.removeAll() } // the runs end with the extension: their chunks are chained from here
        let n = detachedTasks.count, u = ChunkFiles.usage(chunks)
        log.notice("detach: \(n, privacy: .public) chunk(s) left in flight for the next launch; chunk dir \(u.files, privacy: .public) file(s), \(u.bytes, privacy: .public) bytes")
    }

    func settleEarlier(key: String) async {
        claimed.with { _ = $0.insert(key) } // this run continues the session: no chained chunk after the one in flight
        await ready.value
        guard detachedTasks.isActive(key: key) else { return }
        log.notice("upload continues after a chunk still in flight from an earlier launch")
        // bounded: a stalled transfer doesn't hold the upload; a PUT beside it waits on the server's
        // session lock and is refused as offset_mismatch, which the upload already handles
        await detachedTasks.waitUntilIdle(key: key, timeout: .seconds(600))
    }

    func cancelDetached(key: String) async {
        // after the startup scan: a chunk an earlier launch left is known only then (an rm that starts the
        // extension came before it, and its chunk went on holding the session's lock on the server)
        await ready.value
        ChunkChain.remove(key: key, in: chunks) // nothing chained after a cancelled one
        let n = detachedTasks.cancel(key: key), u = ChunkFiles.usage(chunks)
        // a cancelled chunk's file goes when its task reports the end, just after this line
        log.notice("upload cancelled: \(n, privacy: .public) detached chunk(s) cancelled; chunk dir \(u.files, privacy: .public) file(s), \(u.bytes, privacy: .public) bytes")
    }

    func uploadLanded(key: String) {
        let u = ChunkFiles.usage(chunks)
        log.notice("upload landed: chunk dir \(u.files, privacy: .public) file(s), \(u.bytes, privacy: .public) bytes")
    }

    private func removeChunk(_ name: String) {
        try? FileManager.default.removeItem(at: chunks.appendingPathComponent(name))
    }

    /// A detached call was cancelled: while detaching, the call ends and the transfer goes on (its file
    /// stays until it completes); otherwise the transfer is cancelled with the call.
    private func cancelled(_ task: URLSessionTask) {
        if detaching.with({ $0 }) {
            task.resume() // never left suspended (cancelled while it was being registered)
            pending.with { $0.removeValue(forKey: task.taskIdentifier) }?.continuation.resume(throwing: CancellationError())
        } else {
            task.cancel()
        }
    }

    private func sendDetached(_ r: URLRequest, file: URL, _ d: DetachedTransfer) async throws -> HTTPResponse {
        claimed.with { _ = $0.insert(d.key) }
        let session = self.session!
        let task: URLSessionTask = startedHere.start({
            let t = session.uploadTask(with: r, fromFile: file)
            t.taskDescription = d.taskDescription(file: file)
            return t
        }, id: { $0.taskIdentifier })
        detachedTasks.track(task.taskIdentifier, key: d.key, file: file.lastPathComponent, cancel: { task.cancel() })
        // the system shows the transfer on the item and knows it is under way (NSFileProviderManager.h:
        // "The task must be suspended at the time of calling"); VERIFY-ON-MAC whether it resumes it itself
        if let item = d.itemID, let reg = register.with({ $0 }) { await reg(task, item) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<HTTPResponse, any Error>) in
                pending.with { $0[task.taskIdentifier] = Pending(continuation: c) }
                task.resume()
                if Task.isCancelled { cancelled(task) }
            }
        } onCancel: {
            // before the continuation is recorded there is nothing to end: the check above does it
            if pending.with({ $0[task.taskIdentifier] != nil }) { cancelled(task) }
        }
    }

    /// The next chunk of a session whose upload run is gone (ChunkChain): from the ended task's own request
    /// with the new offset, so each chunk's end moves the upload on; the extension is woken after the last.
    private func chain(after task: URLSessionTask, key: String, chunkFile: String, bytes: Int64, status: Int, failed: Bool, body: Data) {
        let size = ChunkChain.load(key: key, in: chunks)?.size
        let next = ChunkChain.afterChunk(key: key, chunkFile: chunkFile, chunkBytes: bytes, status: status, failed: failed,
                                         body: body, in: chunks, claimed: claimed.with { $0.contains(key) })
        log.notice("\(ChunkChain.logLine(next, size: size), privacy: .public)")
        switch next {
        case .send(let offset, let file, let item):
            guard var r = task.originalRequest else {
                try? FileManager.default.removeItem(at: file)
                log.notice("chunks not chained: the ended task has no request")
                wakeExtension()
                return
            }
            r.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
            let d = DetachedTransfer(key: key, itemID: item), session = self.session!
            let t: URLSessionTask = startedHere.start({
                let t = session.uploadTask(with: r, fromFile: file)
                t.taskDescription = d.taskDescription(file: file)
                return t
            }, id: { $0.taskIdentifier })
            detachedTasks.track(t.taskIdentifier, key: key, file: file.lastPathComponent, cancel: { t.cancel() })
            if let item, let reg = register.with({ $0 }) {
                // registered while suspended (NSFileProviderManager.h), then resumed
                let task = Unchecked(t)
                Task { await reg(task.value, item); task.value.resume() }
            } else {
                t.resume()
            }
        case .finished: wakeExtension()
        case .stopped(_, let w): if w { wakeExtension() }
        }
    }

    private func wakeExtension() {
        guard let w = wake.with({ $0 }) else { log.notice("chain: nothing to wake the extension with in this process"); return }
        Task { await w() }
    }

    // MARK: sending

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        if let d = request.detached, let f = request.bodyFile {
            do { try Task.checkCancellation() } catch { try? FileManager.default.removeItem(at: f); throw error }
            return try await sendDetached(r, file: f, d)
        }
        var file: URL?
        if let body = request.body { file = try spool.write(body) }
        else if let f = request.bodyFile { file = try spool.write(try Data(contentsOf: f)) }
        do { try Task.checkCancellation() } catch { if let file { spool.release(file) }; throw error }
        // created and recorded in one step with respect to the startup sweep (review finding 71)
        let session = self.session!
        let task: URLSessionTask = startedHere.start({ file.map { session.uploadTask(with: r, fromFile: $0) } ?? session.downloadTask(with: r) },
                                                     id: { $0.taskIdentifier })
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
        let waiting = pending.with { p -> Bool in
            guard p[dataTask.taskIdentifier] != nil else { return false }
            p[dataTask.taskIdentifier]?.body.append(data)
            return true
        }
        if !waiting, DetachedTransfer.parse(dataTask.taskDescription) != nil {
            orphanBodies.with { $0[dataTask.taskIdentifier, default: Data()].append(data.prefix(4096)) }
        }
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
        let p = pending.with({ $0.removeValue(forKey: task.taskIdentifier) })
        startedHere.finished(task.taskIdentifier)
        // a detached chunk's file goes when its transfer ends, whoever started it (also one that ended
        // while no extension ran, reported when the session is made again)
        let orphan = orphanBodies.with { $0.removeValue(forKey: task.taskIdentifier) } ?? Data()
        if let name = detachedTasks.finished(task.taskIdentifier) ?? DetachedTransfer.parse(task.taskDescription)?.file {
            let bytes = Int64((try? FileManager.default.attributesOfItem(atPath: chunks.appendingPathComponent(name).path)[.size] as? NSNumber)?.int64Value ?? task.countOfBytesSent)
            removeChunk(name)
            if p == nil {
                let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                log.notice("detached chunk ended with no call waiting: status \(status, privacy: .public)\(error == nil ? "" : ", failed", privacy: .public)")
                if let key = DetachedTransfer.parse(task.taskDescription)?.key {
                    chain(after: task, key: key, chunkFile: name, bytes: bytes, status: status, failed: error != nil, body: orphan)
                }
            }
        }
        guard let p else { return }
        if let f = p.spooled { spool.release(f) }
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
