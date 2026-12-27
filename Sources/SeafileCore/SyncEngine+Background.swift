import Foundation

/// When a write is answered before its upload finishes ("Large uploads and cancellation" in
/// ARCHITECTURE.md). While createItem stays open, the system fetches nothing new in the whole domain
/// (seen on a trial Mac, macOS 27.4: a library made on the server during a 1 GB upload never appeared)
/// and holds back a delete of the file until the create ends. So a large file is journalled, answered
/// at once as not yet uploaded, and sent in the background; the working set reports it when it lands.
public enum UploadPolicy {
    /// 64 MiB: eight upload-session chunks. Below it a file is sent within about a minute even on a
    /// slow home uplink (64 MiB at 10 Mbit/s is under a minute), so the call stays open as before and the
    /// answer stays exact (keep-both name, merge into an existing item). Above it an upload can take
    /// minutes to hours, which is what froze the domain.
    public static let backgroundThreshold: Int64 = 64 << 20

    /// Whether a file of `size` is answered early.
    public static func answersEarly(size: Int64, threshold: Int64 = backgroundThreshold) -> Bool { size >= threshold }
}

/// What the item of a write answered early looks like until it lands: what the system was told.
struct EarlyWrite: Sendable, Equatable {
    var opID: String
    var itemID: ItemID
    var kind: JournalEntry.Kind
    var repo: RepoID
    var path: String
    var size: Int64
    /// Whole seconds, as the server keeps them: the landed item then has the same metadata version.
    var mtime: Int64
    var expected: ObjectID?

    init(_ e: JournalEntry, mtime: Date? = nil) {
        opID = e.opID; itemID = e.itemID; kind = e.kind; repo = e.repo; path = e.path; expected = e.expectedFileID
        let attrs = e.stagedFile.flatMap { try? FileManager.default.attributesOfItem(atPath: $0) }
        size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let m = mtime ?? (attrs?[.modificationDate] as? Date) ?? e.created
        self.mtime = Int64(m.timeIntervalSince1970.rounded(.down))
    }

    var name: String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }

    /// An edit answered early: the version, size and date the system was given (so a listing before it
    /// lands never shows the old version, which would make the system fetch it over the person's edit).
    func apply(to item: inout ProviderItem) {
        if let x = expected { item.contentVersion = Data(x.hex.utf8); item.fileID = x }
        item.size = size
        item.mtime = Date(timeIntervalSince1970: TimeInterval(mtime))
        item.hasLocalChanges = true
    }
}

extension SyncEngine {
    static func modificationDate(_ path: String?) -> Date? {
        path.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
    }

    func setBackgroundThreshold(_ n: Int64, retry: Duration = .milliseconds(20)) { backgroundThreshold = n; backgroundRetry = retry } // tests

    /// The item of a create answered early, as the system was told it: not yet uploaded.
    func earlyItem(_ w: EarlyWrite) -> ProviderItem? {
        guard w.kind == .createFile, isVisible(w.repo) else { return nil }
        let (dir, name) = OperationExecutor.split(w.path)
        let parent: ItemID
        if dir == "/" || dir.isEmpty { parent = .library(w.repo) } else {
            guard let p = map.id(repo: w.repo, path: dir) else { return nil }
            parent = p
        }
        let id = w.itemID
        let meta = Data(SHA1.digest(Data("\(name)\u{0}\(parent.raw)\u{0}f\u{0}\(w.mtime)".utf8)))
        let ro = libraries[w.repo].map(isReadOnly) ?? true
        return ProviderItem(id: id, parent: parent, filename: name, kind: .file, size: w.size,
                            mtime: Date(timeIntervalSince1970: TimeInterval(w.mtime)),
                            contentVersion: Data((w.expected?.hex ?? "").utf8), metadataVersion: meta, readOnly: ro, pinned: false,
                            hasLocalChanges: true, repo: w.repo, path: w.path, fileID: w.expected, local: localMetadata(for: id))
    }

    /// Creates answered early that are not on the server yet: all of them, or those in one folder.
    func earlyItems(in parent: ItemID? = nil) -> [ProviderItem] {
        early.filter { map.record($0.key) == nil && $0.value.kind == .createFile }
            .sorted { $0.key.raw < $1.key.raw }
            .compactMap { earlyItem($0.value) }
            .filter { parent == nil || $0.parent == parent }
    }

    /// Whether the item has a write that was answered early and has not ended.
    public func isUploadingInBackground(_ id: ItemID) -> Bool { early[id] != nil }

    /// Journals nothing: `e` is already begun. Records it as answered early and starts its upload in the
    /// background (at most `backgroundLimiter` at once). The run is the engine's, not the system call's:
    /// only a delete of the item (`stop`) or shutdown cancels it; shutdown leaves it for recovery.
    func startEarly(_ e: JournalEntry, mtime: Date?, progress: (@Sendable (Int64) -> Void)?) async {
        early[e.itemID] = EarlyWrite(e, mtime: mtime)
        await diagnostics.log(.info, "write", "\(e.path): answered before its upload finished; sending in the background",
                              public: "write \(Self.opTag(e.opID)) \(e.kind.rawValue) answered early (\(early[e.itemID]?.size ?? 0) bytes); upload continues in the background")
        launchEarly(e.opID, mtime: mtime, progress: progress)
    }

    func launchEarly(_ opID: String, mtime: Date?, progress: (@Sendable (Int64) -> Void)?) {
        let token = UUID()
        let t = Task { [weak self] in
            guard let self else { return }
            _ = try? await self.backgroundLimiter.run { try await self.runEarly(opID, mtime: mtime, progress: progress) }
            await self.backgroundEnded(opID, token)
        }
        backgroundRuns[opID] = (token, t)
    }

    /// A run ended; a newer run of the same entry (restarted under a new name) keeps its handle.
    func backgroundEnded(_ opID: String, _ token: UUID) {
        if backgroundRuns[opID]?.token == token { backgroundRuns[opID] = nil }
        onJournalChange?()
    }

    /// Whether this process should upload a write answered early now: not while the app holds it or runs
    /// uploads (its heartbeat is fresh); yes for one the app landed (recovery finishes it) or left.
    func uploadsHere(_ opID: String) async -> Bool { await appDeferral(opID) == .none }

    enum AppDeferral: Equatable {
        case holds   // the app holds a live lease of it (or a handoff is pending)
        case alive   // the app's heartbeat is fresh, and it hasn't taken this one yet
        case none    // no app: this process uploads it
    }

    func appDeferral(_ opID: String) async -> AppDeferral {
        if let l = try? await store.uploadLease(opID), l.owner != leaseOwner {
            if l.handoff == "landed" { return .none }
            if l.handoff == "cancel" { return .holds } // being taken back: the delete or rename settles it
            if l.live(at: Date()) { return .holds }
        }
        return await UploadAgent.appIsRunning(store) ? .alive : .none
    }

    static let appRecheck: Duration = .milliseconds(500)
    func setAppTakeWait(_ d: Duration) { appTakeWait = d } // tests

    /// Runs `body` under this process's lease of the write, renewed every 10 s and released after; nil
    /// when someone else holds it (the app took it meanwhile).
    func leased<T: Sendable>(_ opID: String, _ body: () async throws -> T) async -> Result<T, any Error>? {
        guard (try? await store.claimUpload(opID, owner: leaseOwner, until: Date().addingTimeInterval(UploadAgent.leaseFor))) == true else { return nil }
        let renew = Task { [store, leaseOwner] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5)) // the lease is 15 s
                if Task.isCancelled { return }
                _ = try? await store.claimUpload(opID, owner: leaseOwner, until: Date().addingTimeInterval(UploadAgent.leaseFor))
            }
        }
        let r: Result<T, any Error>
        do { r = .success(try await body()) } catch { r = .failure(error) }
        renew.cancel()
        try? await store.releaseUpload(opID, owner: leaseOwner)
        return r
    }

    /// Finishes the writes the app landed: recovery asks the server, finds each done, and reports the item
    /// uploaded (and its lease row goes with the entry).
    func adoptLanded() async {
        guard let leases = try? await store.uploadLeases() else { return }
        // one being finished already (the background run saw the landing first): waited for, so this
        // answer reports it (a loaded test run answered without it)
        let start = ContinuousClock.now
        while leases.contains(where: { $0.value.handoff == "landed" && executing.contains($0.key) }), ContinuousClock.now - start < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        for (opID, l) in leases where l.handoff == "landed" && !executing.contains(opID) {
            guard let e = try? await store.journalEntry(opID) else { try? await store.dropUploadLease(opID); continue }
            guard [.pending, .sent].contains(e.state) else { try? await store.dropUploadLease(opID); continue }
            do {
                try await resume(e)
                await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path): the app's upload finished here",
                                      public: "write \(Self.opTag(opID)) \(e.kind.rawValue) uploaded by the app; finished here")
            } catch { await diagnostics.log(.warning, "recover", "\(e.path): finishing the app's upload: \(error)") }
        }
    }

    /// A delete, trash or rename of a write answered early: the write is held back from every uploader (a
    /// `cancel` handoff, `holdUpload`), so the app neither keeps sending it nor starts it again; if the app
    /// is sending it, this waits for it to let go (it checks every 250 ms; at most `within`, after which
    /// the session's DELETE fails its next PUT anyway). Only this write: the app's other uploads go on.
    /// The hold ends with the entry (`closed`), or when a rename hands the write back (`retargetEarly`).
    func takeBackFromApp(_ opID: String, within: Duration = .seconds(10)) async {
        let before = try? await store.uploadLease(opID)
        if before?.handoff == "landed" { return }
        try? await store.holdUpload(opID)
        guard let l = before, l.owner != leaseOwner, l.live(at: Date()) else { return }
        let start = ContinuousClock.now, end = start + within
        while ContinuousClock.now < end {
            guard let now = try? await store.uploadLease(opID), now.owner != leaseOwner, now.live(at: Date()), now.handoff != "landed" else { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let ms = (ContinuousClock.now - start).components.seconds * 1000 + (ContinuousClock.now - start).components.attoseconds / 1_000_000_000_000_000
        await diagnostics.log(.info, "write", "the app let go of an upload", public: "write \(Self.opTag(opID)) taken back from the app in \(ms) ms")
    }

    /// Drops an upload session this write leaves on the server, durably (AbandonedSessions).
    func abandonSession(_ sid: String, _ e: JournalEntry) async {
        await AbandonedSessions.abandon(sid, repo: e.repo, dir: OperationExecutor.split(e.path).dir, update: e.kind == .modify,
                                        client: client, store: store, diagnostics: diagnostics)
    }

    /// Where early answers stage detached chunks (the runtime: the App Group container).
    public func setChunkDirectory(_ url: URL?) { chunkDirectory = url }

    /// One background run: the entry as the store has it now (a delete may have closed it while it
    /// waited its turn), run to its end. The system retried a failed call itself; it will not retry a
    /// write it was told is done, so this does: after a failure that leaves the entry pending, again
    /// after `backgroundRetry`, doubling to 5 minutes. An unreachable server does not use up the entry's
    /// attempts (a Mac away from its network keeps its uploads); other failures do, and after the fifth
    /// the entry fails (a Needs a look row, Try Again). A cancellation leaves it pending, for recovery.
    func runEarly(_ opID: String, mtime: Date?, progress: (@Sendable (Int64) -> Void)?) async throws {
        var wait = backgroundRetry
        var leftAt: ContinuousClock.Instant?, leftLogged = false
        while true {
            try Task.checkCancellation()
            // paused: left pending; Resume's recovery continues it from the server's offset
            guard !shutDown, !paused, let e = try await store.journalEntry(opID), [.pending, .sent].contains(e.state), !executing.contains(opID) else { return }
            // the app runs it while it is running (UploadAgent); else this process, under its own lease.
            // Left to the app only while it is seen to take it: an app that doesn't within appTakeWait
            // (quit, killed, hung) is passed over, and this run keeps watching while the app uploads, so a
            // lease the app lets lapse is taken over here.
            // the app landed it: finished here, never sent again
            if (try? await store.uploadLease(opID))?.handoff == "landed" { await adoptLanded(); return }
            let deferral = await appDeferral(opID)
            // logged at the first deferral, before the app's "sent by the app" (fc99e08: it came after)
            if deferral != .none, !leftLogged {
                leftLogged = true
                await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path) left to the app",
                                      public: "write \(Self.opTag(opID)) \(e.kind.rawValue) left to the app")
            }
            switch deferral {
            case .holds:
                leftAt = .now
                try await Task.sleep(for: Self.appRecheck)
                continue
            case .alive where ContinuousClock.now - (leftAt ?? .now) < appTakeWait:
                if leftAt == nil { leftAt = .now }
                try await Task.sleep(for: Self.appRecheck)
                continue
            case .alive:
                await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path): the app didn't take it; uploading here",
                                      public: "write \(Self.opTag(opID)) \(e.kind.rawValue): the app didn't take it within \(appTakeWait); uploading here")
            case .none: break
            }
            guard let result = await leased(opID, { try await self.run(e, mtime: mtime, progress: progress) }) else { return }
            do {
                _ = try result.get()
                onChange?()
                return
            } catch {
                if Self.isCancellation(error) { throw error }
                // the item stays as the system was told, not yet uploaded, until it lands or is deleted
                onChange?()
                guard var now = try await store.journalEntry(opID), now.state == .pending else { throw error }
                if now.failReason == .unreachable, now.attempts > 0 {
                    now.attempts -= 1
                    try await store.journalUpdate(now)
                }
                try await Task.sleep(for: wait)
                wait = min(wait * 2, .seconds(300))
            }
        }
    }

    /// Stops one open create or edit wherever it runs (a background run, recovery, or a system call) and
    /// settles it: `.landed` when the server had it already (finished as done), `.notSent` when it was
    /// closed as cancelled with its upload session dropped and its staged copy removed (finding 246).
    func stop(_ opID: String) async -> DroppedCreate {
        await takeBackFromApp(opID)
        backgroundRuns[opID]?.task.cancel()
        running[opID]?.cancel()
        while executing.contains(opID) { try? await Task.sleep(nanoseconds: 50_000_000) }
        // settled here, or by a cancelled create's own caller at the same moment (finding 210's path)
        await settleCancelledCreate(opID, why: "dropped: deleted before it finished", failedToo: true)
        while settling.contains(opID) { try? await Task.sleep(nanoseconds: 50_000_000) }
        switch try? await store.journalEntry(opID) {
        case let e? where e.state == .cancelled: return .notSent
        case let e? where e.state == .done || e.state == .conflict: return .landed(e.itemID)
        default: return .none
        }
    }

    /// A delete or Move to Trash of an item whose write was answered early: that write stops first,
    /// rather than the delete waiting hours for it (one write per item, finding 191). `.notSent` for a
    /// create means nothing of it is on the server: the delete is done. For an edit the item is still
    /// there, at the server's earlier version, and the delete goes on against that.
    func stopEarly(_ id: ItemID) async -> DroppedCreate {
        guard let w = early[id] else { return .none }
        let r = await stop(w.opID)
        await diagnostics.log(.info, "write", "\(w.path): deleted while uploading; the \(w.kind.rawValue) was stopped (\(r))",
                              public: "write \(Self.opTag(w.opID)) \(w.kind.rawValue) stopped: its item was deleted (\(r == .notSent ? "not sent" : "landed"))")
        return r
    }

    /// Only use already learned features: an offline Finder create must not wait for a probe.
    func stagedIdentity(_ path: String, repo: RepoID) async throws -> (ObjectID, String?) {
        let source = try FileSource(url: URL(fileURLWithPath: path))
        guard source.size > Int64(UploadOptions.maxChunkSize), executor.features.uploadSessions,
              await client.checksumsEnabled(repo) else {
            return (try await ContentHasher().hashInBackground(source).fileID, nil)
        }
        let stamp = try source.stamp()
        let (id, digest) = try await FileChecksum.staged(source)
        guard try source.stamp() == stamp else { throw ExecutorError.resultMismatch("stage changed while hashing") }
        return (id, digest + ":" + stamp)
    }

    /// A rename, move or new content for a create answered early that has not landed: the system has the
    /// item under its new name or content now, so the create is aimed there and started again (its upload
    /// session dropped, since a session's name is fixed), never held until the old upload ends. nil: it
    /// had landed meanwhile (finished as done), and the caller goes on as for any item.
    func retargetEarly(_ id: ItemID, toParent: ItemID? = nil, newName: String? = nil, stagedFile: String? = nil) async throws -> ProviderItem? {
        guard let w = early[id], w.kind == .createFile, map.record(id) == nil else { return nil }
        let (dir, oldName) = OperationExecutor.split(w.path)
        let parent = toParent ?? (dir == "/" || dir.isEmpty ? .library(w.repo) : (map.id(repo: w.repo, path: dir) ?? .library(w.repo)))
        let name = newName ?? oldName
        if NameRules.isJunk(name) { throw EngineError.notAllowed(NameRules.junkRenameRefusal) }
        let (repo, path) = try self.path(in: parent, name: name)
        try await checkWritable(repo)
        var expected: ObjectID?, binding: String?
        if let f = stagedFile { (expected, binding) = try await stagedIdentity(f, repo: repo) }
        await takeBackFromApp(w.opID)
        backgroundRuns[w.opID]?.task.cancel()
        running[w.opID]?.cancel()
        while executing.contains(w.opID) { try? await Task.sleep(nanoseconds: 50_000_000) }
        guard var e = try await store.journalEntry(w.opID), [.pending, .sent, .failed].contains(e.state) else { return nil }
        if let rec = try? await recoverOwn(e), case .alreadyDone(let out) = rec { try await finish(&e, out); return nil }
        if let sid = e.uploadSession { await abandonSession(sid, e) }
        map.release(repo: e.repo, path: e.path)
        let from = e.path
        e.repo = repo; e.path = path; e.uploadSession = nil
        if let stagedFile, let expected {
            if let old = e.stagedFile, old != stagedFile { try? FileManager.default.removeItem(atPath: old) }
            e.stagedFile = stagedFile; e.expectedFileID = expected; e.stagedBinding = binding
        }
        e.state = .pending; e.attempts = 0; e.lastError = nil; e.failReason = nil; e.updated = Date()
        map.reserve(id, repo: repo, path: path)
        try await store.journalUpdate(e)
        onJournalChange?()
        let mtime = Date(timeIntervalSince1970: TimeInterval(w.mtime))
        early[id] = EarlyWrite(e, mtime: stagedFile == nil ? mtime : nil)
        try? await store.dropUploadLease(e.opID) // the hold ends: the app takes it at its next tick
        await diagnostics.log(.info, "write", "\(from): changed while uploading; sent again as \(path)",
                              public: "write \(Self.opTag(e.opID)) createFile restarted: renamed, moved or changed while uploading")
        launchEarly(e.opID, mtime: stagedFile == nil ? mtime : nil, progress: nil)
        return item(id)
    }

    /// A rename, move or edit of an item whose write was answered early waits for that write to end (one
    /// write per item, finding 191): a create gets its record only when it lands. VERIFY-ON-MAC whether
    /// such a held modifyItem blocks fetches as a held createItem does.
    func waitForEarly(_ id: ItemID) async throws {
        while let w = early[id] {
            await adoptLanded() // the app's upload of it may have landed
            if try await store.journalEntry(w.opID)?.state == .failed { return } // gave up: the write goes on without it
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
