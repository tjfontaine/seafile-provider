import Foundation
import Synchronization

/// Uploads run by the app ("Uploads run by the app" in ARCHITECTURE.md). The system ends an idle File
/// Provider extension a few seconds after each launch (a trial Mac, macOS 27.4: about 6 s, registered
/// transfers or not), so a large write answered early can't be finished by the extension at a useful rate.
/// The menu-bar app runs for the whole session: it finishes those writes here, from the journal both
/// processes share in the App Group container.
///
/// Division of work:
/// - The extension answers the system, stages the file and journals the write (as before). While the app's
///   heartbeat is fresh it leaves writes answered early to the app.
/// - The agent takes one through a lease (`upload_leases`; one SQLite statement, so the two processes
///   never both win), sends it through the same `OperationExecutor` as the extension (upload sessions from
///   the server's offset, keep-both, the fork's conditional commit), and renews the lease while it runs.
///   It writes only the fields a run changes, and only while the entry is open.
/// - Landed: the lease says `landed`, and the app signals the working set. The extension's next call
///   finishes the entry through its recovery: it asks the server, finds the write done, and reports the
///   item uploaded.
/// - A delete, trash or rename in the extension holds that write back (a `cancel` handoff) and waits for
///   the lease to go; the agent looks every 250 ms while a run is open, stops that transfer only, and lets
///   go, leaving the row held (`yielded`) so no tick starts it again before the extension has settled it.
/// - The app quits: its runs stop, the leases go and the heartbeat is removed at once. It dies: its lease
///   runs out after 15 s and its heartbeat goes stale (10 s). The extension finishes the write itself (the
///   fallback); it also passes over a fresh heartbeat whose app doesn't take a write within 6 s.
public actor UploadAgent {
    public static let leaseFor: TimeInterval = 15
    public static let heartbeatKey = "upload_agent_heartbeat"
    /// A heartbeat older than this means no app is running uploads (written at most every 3 s, from ticks
    /// about every 2 s: one small write per tick at most).
    public static let heartbeatFresh: TimeInterval = 10
    static let heartbeatEvery: TimeInterval = 3
    var heartbeatAt: Date?

    let store: StateStore
    var executor: OperationExecutor
    let client: SeafileClient
    let owner: String
    let diagnostics: Diagnostics
    let limit: Int
    var renewEvery: Duration = .seconds(2)
    /// How often a running upload looks for a take-back or a closed entry.
    var checkEvery: Duration = .milliseconds(250)
    var retryBase: Duration = .seconds(15)
    var featuresAt: ContinuousClock.Instant?
    var onLanded: (@Sendable () async -> Void)?

    struct Run { var task: Task<Void, Never>; var name: String; var total: Int64; var sent: Int64 }
    var runs: [String: Run] = [:]
    var notBefore: [String: (at: ContinuousClock.Instant, wait: Duration)] = [:]
    let sentBytes = SentCounters()
    var stopped = false
    /// The person's Pause (SyncPause): nothing starts, and what ran stopped (left pending, continued later
    /// from the server's offset). The heartbeat goes on, so the extension still leaves these writes to the app.
    public private(set) var paused = false
    var sweptAt: ContinuousClock.Instant?

    public init(client: SeafileClient, store: StateStore, deviceName: String, owner: String = "app:" + UUID().uuidString.lowercased(),
                limit: Int = 2, diagnostics: Diagnostics = Diagnostics()) {
        self.client = client; self.store = store; self.owner = owner; self.limit = limit; self.diagnostics = diagnostics
        executor = OperationExecutor(client: client, namer: ConflictNamer(deviceName: deviceName))
    }

    /// Called after each landing (the app signals the working set, so the extension finishes it).
    public func setOnLanded(_ f: (@Sendable () async -> Void)?) { onLanded = f }
    func setTimings(renew: Duration, retry: Duration) { renewEvery = renew; retryBase = retry; checkEvery = min(checkEvery, renew) }
    func setSweptAt(_ t: ContinuousClock.Instant?) { sweptAt = t }

    /// Whether an app agent is running uploads for this store (the extension leaves writes answered early to it).
    public static func appIsRunning(_ store: StateStore, now: Date = Date()) async -> Bool {
        guard let s = try? await store.meta(heartbeatKey), let t = Double(s) else { return false }
        return now.timeIntervalSinceReferenceDate - t < heartbeatFresh
    }

    /// Writes the heartbeat and starts what can run: writes answered early that are open, not leased by
    /// anyone else, not waiting out a retry, up to `limit` at once. Called by the app every couple of seconds.
    public func tick(now: Date = Date()) async {
        guard !stopped else { return }
        if heartbeatAt.map({ now.timeIntervalSince($0) >= Self.heartbeatEvery }) ?? true {
            try? await store.setMeta(Self.heartbeatKey, String(now.timeIntervalSinceReferenceDate))
            heartbeatAt = now
        }
        // sessions closed writes left on the server, every minute (the extension sweeps at its starts)
        if sweptAt.map({ ContinuousClock.now - $0 >= .seconds(60) }) ?? true {
            sweptAt = .now
            await AbandonedSessions.sweep(client: client, store: store, diagnostics: diagnostics)
        }
        guard !paused, runs.count < limit, let open = try? await store.journal(states: [.pending, .sent]) else { return }
        let leases = (try? await store.uploadLeases()) ?? [:]
        guard let libraries = try? await store.libraries() else { return }
        await client.rememberEncryption(libraries)
        let readOnly = Set(libraries.filter(\.isReadOnly).map(\.id))
        for e in open where runs.count < limit {
            guard e.answeredEarly, [.createFile, .modify].contains(e.kind), runs[e.opID] == nil, !readOnly.contains(e.repo) else { continue }
            // a handoff (landed, or a cancel asked) is for the extension to settle, whoever holds it
            if let l = leases[e.opID], l.handoff != nil || (l.owner != owner && l.live(at: now)) { continue }
            if let n = notBefore[e.opID], ContinuousClock.now < n.at { continue }
            guard (try? await store.claimUpload(e.opID, owner: owner, until: now.addingTimeInterval(Self.leaseFor), now: now)) == true else { continue }
            start(e)
        }
    }

    /// Pause on: the running uploads stop now and nothing starts until Pause is off.
    public func setPaused(_ on: Bool) async {
        guard on != paused else { return }
        paused = on
        guard on else { await diagnostics.log(.info, "upload", "resumed", public: "uploads resumed (app)"); return }
        let n = runs.count
        for r in runs.values { r.task.cancel() }
        for r in runs.values { await r.task.value }
        await diagnostics.log(.info, "upload", "paused", public: "uploads paused (app): \(n) stopped")
    }

    /// The app is quitting: runs stop (their writes stay open, continued later from the server's offset) and
    /// the leases go, so the extension can take them at once.
    public func stop() async {
        stopped = true
        heartbeatAt = nil
        for r in runs.values { r.task.cancel() }
        for r in runs.values { await r.task.value }
        try? await store.setMeta(Self.heartbeatKey, nil)
    }

    /// What the menu shows: files and bytes left, the running ones with their progress.
    public func progress() async -> UploadProgress {
        let open = ((try? await store.journal(states: [.pending, .sent])) ?? []).filter { $0.answeredEarly && [.createFile, .modify].contains($0.kind) }
        var files: [UploadProgress.File] = []
        var left: Int64 = 0
        for e in open {
            let total = runs[e.opID]?.total ?? Self.size(e.stagedFile)
            let sent = min(total, sentBytes.value(e.opID))
            left += max(0, total - sent)
            files.append(.init(opTag: String(e.opID.prefix(12)), name: (e.path as NSString).lastPathComponent, total: total, sent: sent,
                               running: runs[e.opID] != nil))
        }
        return UploadProgress(files: files, bytesLeft: left, paused: paused)
    }

    public var running: Int { runs.count }

    static func size(_ path: String?) -> Int64 {
        path.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value } ?? 0
    }

    func start(_ e: JournalEntry) {
        let id = e.opID
        let t = Task { [weak self] in
            guard let self else { return }
            await self.run(id)
            await self.ended(id)
        }
        runs[id] = Run(task: t, name: (e.path as NSString).lastPathComponent, total: Self.size(e.stagedFile), sent: 0)
    }

    func ended(_ id: String) { runs[id] = nil }

    func backoff(_ id: String) {
        let wait = min((notBefore[id]?.wait ?? retryBase / 2) * 2, .seconds(300))
        notBefore[id] = (ContinuousClock.now + wait, wait)
    }

    /// The server's features (upload sessions, conditional ops), read at most every 10 minutes.
    func refreshFeatures() async {
        if let at = featuresAt, ContinuousClock.now - at < .seconds(600) { return }
        if let info = try? await client.serverInfo() { executor.features.set(info); featuresAt = .now }
    }

    /// One run of one write, under the lease. Mirrors the extension's `run`: state sent, attempts and sends
    /// counted; a cancellation gives its attempt back; an unreachable server doesn't use attempts; after five
    /// other failures, or a final one, the entry fails (a Needs a look row in the extension, Try Again).
    func run(_ id: String) async {
        guard var e = try? await store.journalEntry(id), [.pending, .sent].contains(e.state) else { try? await store.releaseUpload(id, owner: owner); return }
        e.state = .sent; e.attempts += 1; e.sends += 1; e.updated = Date()
        try? await store.journalRunUpdate(e)
        let tag = String(id.prefix(12)), kind = e.kind.rawValue
        await diagnostics.log(.info, "upload", "\(kind) \(e.path) sent by the app",
                              public: "write \(tag) \(kind) sent by the app (attempt \(e.attempts), send \(e.sends))")
        await refreshFeatures()
        var ctx = OperationExecutor.Context(mtime: SyncEngine.modificationDate(e.stagedFile))
        let store = self.store, counters = sentBytes, diagnostics = self.diagnostics
        if executor.features.uploadSessions {
            var resume = SessionResume(entry: e) { sid, digest in try? await store.setUploadSession(id, sid, sha256: digest) }
            resume.largeChunks = true // the app has no extension memory limit: as large as the server takes
            let (dir, _) = OperationExecutor.split(e.path), repo = e.repo, update = e.kind == .modify, client = self.client
            resume.abandon = { sid in
                await AbandonedSessions.abandon(sid, repo: repo, dir: dir, update: update, client: client, store: store, diagnostics: diagnostics)
            }
            resume.resumed = { offset, size in
                await diagnostics.log(.info, "upload", "\(kind) continues at \(offset) of \(size) bytes",
                                      public: "write \(tag) \(kind) continues at \(offset) of \(size) bytes")
            }
            ctx.uploadSession = resume
        }
        counters.set(id, 0)
        ctx.progress = { n in counters.add(id, n) }
        if e.kind == .modify, let mine = try? await store.journal(itemID: e.itemID) {
            ctx.ownVersions = Set(mine.filter { $0.opID != id }.flatMap { [$0.expectedFileID, $0.resultFileID].compactMap { $0 } })
        }
        let executor = self.executor, entry = e, c = ctx
        let upload = Task { try await executor.execute(entry, c) }
        let watch = Task { [owner, renewEvery, checkEvery] in
            // stop this upload (only this one) when the extension asks, or the entry is closed or the lease
            // lost: looked at every `checkEvery` (a take-back took 9-10 s on a trial Mac, 3a1786e); the lease
            // is renewed every `renewEvery`
            var renewed = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: checkEvery)
                if Task.isCancelled { return }
                let l = try? await store.uploadLease(id)
                let open = (try? await store.journalEntry(id))?.map { [.pending, .sent].contains($0.state) } ?? false
                if l?.owner != owner || l?.handoff == "cancel" || !open { upload.cancel(); return }
                if ContinuousClock.now - renewed >= renewEvery {
                    renewed = .now
                    _ = try? await store.claimUpload(id, owner: owner, until: Date().addingTimeInterval(Self.leaseFor))
                }
            }
        }
        defer { watch.cancel() }
        do {
            _ = try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
            try? await store.markUploadLanded(id, owner: owner)
            notBefore[id] = nil
            await diagnostics.log(.info, "upload", "\(kind) \(e.path) landed (app)", public: "write \(tag) \(kind) landed (app); the extension finishes it")
            await onLanded?()
        } catch {
            let cancelled = SyncEngine.isCancellation(error)
            let asked = (try? await store.uploadLease(id))?.handoff == "cancel"
            if !cancelled, let rec = try? await executor.recover(e), case .alreadyDone = rec {
                try? await store.markUploadLanded(id, owner: owner)
                await diagnostics.log(.info, "upload", "\(kind) \(e.path) landed despite \(error)", public: "write \(tag) \(kind) landed (app); the extension finishes it")
                await onLanded?()
                return
            }
            let row = try? await store.journalEntry(id)
            if let row { e.uploadSession = row.uploadSession; e.sessionSHA256 = row.sessionSHA256 }
            // the extension closed the write (a delete or trash) while this run had a session open: dropped
            // on the server from here too, recorded first (AbandonedSessions), whatever the extension did;
            // a second DELETE of a session already gone is answered 404 and settles the record
            if let row, ![.pending, .sent].contains(row.state), let sid = row.uploadSession {
                let (dir, _) = OperationExecutor.split(row.path)
                await AbandonedSessions.abandon(sid, repo: row.repo, dir: dir, update: row.kind == .modify, client: client, store: store,
                                                diagnostics: diagnostics)
            }
            e.lastError = Redact.error(error); e.updated = Date()
            if cancelled {
                e.attempts -= 1; e.state = .pending
            } else {
                e.failReason = WriteFailure.of(error)
                if e.failReason == .unreachable, e.attempts > 0 { e.attempts -= 1 }
                e.state = (e.attempts >= 5 || SyncEngine.isFinal(error)) ? .failed : .pending
                backoff(id)
            }
            try? await store.journalRunUpdate(e)
            try? await store.releaseUpload(id, owner: owner)
            await diagnostics.log(.info, "upload", "\(kind) \(e.path) \(e.state.rawValue)\(asked ? " (stopped for the extension)" : ""): \(error)",
                                  public: "write \(tag) \(kind) \(e.state.rawValue) (app)\(asked ? ", stopped for the extension" : ""): \(Redact.code(error))")
        }
    }
}

/// Bytes sent per write, updated from the transfer's progress callback.
final class SentCounters: Sendable {
    private let storage = Mutex<[String: Int64]>([:])
    func set(_ id: String, _ n: Int64) { storage.withLock { $0[id] = n } }
    func add(_ id: String, _ n: Int64) { storage.withLock { $0[id, default: 0] += n } }
    func value(_ id: String) -> Int64 { storage.withLock { $0[id] ?? 0 } }
}

/// The app's uploads as the menu shows them: honest bytes left, from what the server accepted.
public struct UploadProgress: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public var opTag: String
        public var name: String
        public var total: Int64
        public var sent: Int64
        public var running: Bool
    }
    public var files: [File]
    public var bytesLeft: Int64
    public var paused = false

    /// "Uploading 2 files, 1.4 GB left"; while paused "2 files to upload, 1.4 GB left" (nil when nothing waits).
    public var line: String? {
        guard !files.isEmpty else { return nil }
        let left = ByteCountFormatter.string(fromByteCount: bytesLeft, countStyle: .file)
        if paused { return "\(Wording.count(files.count, "file")) to upload, \(left) left" }
        return "Uploading \(Wording.count(files.count, "file")), \(left) left"
    }
}
