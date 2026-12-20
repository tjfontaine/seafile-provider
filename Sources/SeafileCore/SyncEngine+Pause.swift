import Foundation

// Pause and the disk-space guard in the engine ("Pause, eviction and disk space", ARCHITECTURE.md).
// While paused, no upload starts and the running ones stop at once (left pending; the upload session
// keeps what the server has, and the next run continues from its offset). Writes the system hands over
// are journalled and answered early, and sent after Resume. Downloads running at Pause stop at their next
// block. A file a person or an app opens still downloads (PausedFetches); bulk and system downloads are
// refused at once with `pausedFetch`. Nothing is refused with an error the system takes as an outage:
// serverUnreachable, or disconnect(), holds every read of the domain until Resume, and a read then hung
// until it timed out (Mac results for 081c225).

extension SyncEngine {
    static let lowDiskKey = "disk.low"

    public var isPaused: Bool { paused }

    /// Tests: a fake volume.
    func setDiskReading(_ f: @escaping @Sendable (URL) -> DiskReading?, recheckEvery: Int64 = DiskGuard.recheckEvery) {
        diskReading = f; diskRecheckEvery = recheckEvery
    }

    /// The person's Pause (the extension follows the flag file). Turning it on stops what runs; off starts
    /// recovery again, which continues every open write.
    public func setPaused(_ on: Bool) async {
        guard on != paused else { return }
        paused = on
        pausedRefusals = 0
        if on {
            recovery?.cancel()
            recovery = nil
            let uploads = backgroundRuns.count, downs = downloads.count
            for r in backgroundRuns.values { r.task.cancel() }
            await diagnostics.log(.info, "pause", "paused", public: "paused: \(uploads) upload(s) and \(downs) download(s) stopped")
        } else {
            await diagnostics.log(.info, "pause", "resumed", public: "resumed: open writes continue")
            recovery = Task { await self.recoverJournal() }
        }
        onJournalChange?()
    }

    /// Before a move goes ahead of an edit held by Pause: the edit is ours (the app lets go of it), and an
    /// upload session it started for the old path is dropped, so it starts afresh at the new one.
    func prepareToFollow(_ opID: String) async throws {
        await takeBackFromApp(opID)
        guard var e = try await store.journalEntry(opID), Self.openStates.contains(e.state) else { return }
        if let sid = e.uploadSession { await abandonSession(sid, e); e.uploadSession = nil; try await store.journalUpdate(e) }
    }

    /// After that move: the held edit is aimed at the item's new path, and still waits for Resume.
    func followMove(_ opID: String, _ id: ItemID) async throws {
        defer { Task { try? await self.store.dropUploadLease(opID) } } // the hold ends: the app may take it after Resume
        guard var e = try await store.journalEntry(opID), Self.openStates.contains(e.state), let r = map.record(id) else { return }
        e.repo = r.repo; e.path = r.path; e.updated = Date()
        try await store.journalUpdate(e)
        if early[id]?.opID == opID { early[id]?.path = r.path; early[id]?.repo = r.repo }
        map.markDirty(id) // the move's close derived the mark before; the edit is still open
        onJournalChange?()
        await diagnostics.log(.info, "pause", "moved while paused; the edit follows", public: "paused: write \(Self.opTag(opID)) follows \(id.raw) to its new path, sent after Resume")
    }

    /// Whether a fetch may run while paused (true: let through; false: not paused). Throws `pausedFetch`
    /// for one that may not: what the system asks for itself (Keep Downloaded, indexing), and whole files
    /// past a small burst (a folder's Download Now, the 300 GB runaway). A partial read is always an app
    /// reading a file it opened. Logged publicly when refused.
    func admitFetch(whole: Bool, asker: FetchAsker, now: Date = Date()) async throws -> Bool {
        guard paused else { return false }
        if !whole { return true }
        pausedFetchStarts = pausedFetchStarts.filter { now.timeIntervalSince($0) < PausedFetches.window }
        let inFlight = admittedWhilePaused.count
        let ok = PausedFetches.admits(asker: asker, startedInWindow: pausedFetchStarts.count, inFlight: inFlight)
        guard ok else {
            await diagnostics.log(.info, "pause", "fetch refused while paused (\(asker.rawValue))",
                                  public: "paused: download refused (\(asker.rawValue), \(pausedFetchStarts.count) in the last \(Int(PausedFetches.window)) s, \(inFlight) running)")
            pausedRefusals += 1
            onJournalChange?() // the status file says so; the app notifies once per pause
            throw EngineError.pausedFetch
        }
        pausedFetchStarts.append(now)
        return true
    }

    /// Throws `paused` while the person has paused syncing.
    func checkRunning() throws { if paused { throw EngineError.paused } }

    /// The bytes still to come for every download in flight.
    var downloadBytesLeft: Int64 { downloads.values.reduce(0) { $0 + max(0, $1.total - $1.done) } }

    /// The menu's download line: files in flight and bytes left (nil when none).
    /// A file read in parts counts once, with what is left of it to its end, while it is being read in
    /// order (ReadAhead) or a part of it is in flight (Mac results for fc99e08: 128 partial fetches of a
    /// 1 GiB file never showed in the menu).
    func downloadProgress(now: Date = Date()) -> DownloadProgress? {
        let streams = readAhead.active(now: now)
        var files = 0, left: Int64 = 0
        var partial: [ItemID: Int64] = [:]
        for (token, d) in downloads {
            if let item = partialDownloads[token] { partial[item, default: 0] += max(0, d.total - d.done) }
            else { files += 1; left += max(0, d.total - d.done) }
        }
        for item in Set(partial.keys).union(streams.keys) {
            files += 1
            left += streams[item] ?? partial[item] ?? 0
        }
        return files == 0 ? nil : DownloadProgress(files: files, bytesLeft: left)
    }

    /// Registers a download of `size` bytes into `url`'s volume. Refused while paused, and when it and the
    /// downloads in flight would leave less than the margin free (`lowDiskSpace`, with a Needs a look row).
    func beginDownload(size: Int64, to url: URL, admitted: Bool = false) async throws -> UUID {
        if paused && !admitted { throw EngineError.pausedFetch }
        if let disk = diskReading(url.deletingLastPathComponent()) {
            let needed = size + downloadBytesLeft
            if let low = DiskGuard.check(disk, needed: needed) {
                await noteLowDisk(low, during: false)
                throw EngineError.lowDiskSpace
            }
            // room again for at least what was refused: the row goes by itself
            if let low = await lowDiskSpace(), needed >= low.needed { await clearLowDiskSpace() }
        }
        let token = UUID()
        downloads[token] = (size, 0)
        if admitted { admittedWhilePaused.insert(token) }
        onJournalChange?() // the status file shows it within half a second
        return token
    }

    /// `n` more bytes of a download are written. Throws `paused` once the person paused, and
    /// `lowDiskSpace` when, looked at again every `diskRecheckEvery` bytes, the disk is too full
    /// for what is still to come (other programs fill it too).
    func downloaded(_ token: UUID, _ n: Int64, to url: URL) async throws {
        guard var d = downloads[token] else { return }
        let before = d.done
        d.done += n
        downloads[token] = d
        // stopped by Pause, unless it was let through while paused (a file someone opened)
        if paused && !admittedWhilePaused.contains(token) { throw EngineError.pausedFetch }
        guard before / diskRecheckEvery != d.done / diskRecheckEvery, let disk = diskReading(url.deletingLastPathComponent()) else { return }
        // what is written already takes space; what is left must still fit above the margin
        if let low = DiskGuard.check(disk, needed: downloadBytesLeft) {
            await noteLowDisk(low, during: true)
            throw EngineError.lowDiskSpace
        }
        onJournalChange?()
    }

    func endDownload(_ token: UUID) {
        downloads[token] = nil
        admittedWhilePaused.remove(token)
        partialDownloads[token] = nil
        onJournalChange?()
    }

    /// Runs one download under the guard: registered for progress, stopped by Pause or a full disk.
    /// `item`: a partial fetch of this item (counted with its stream, downloadProgress).
    func guardedDownload<T: Sendable>(size: Int64, to url: URL, item: ItemID? = nil, admitted: Bool = false,
                                      _ body: (@escaping @Sendable (Int64) async throws -> Void) async throws -> T) async throws -> T {
        let token = try await beginDownload(size: size, to: url, admitted: admitted)
        if let item { partialDownloads[token] = item }
        defer { endDownload(token) }
        return try await body { [weak self] n in try await self?.downloaded(token, n, to: url) }
    }

    func noteLowDisk(_ low: LowDiskSpace, during: Bool) async {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        if let d = try? e.encode(low) { try? await store.setMeta(Self.lowDiskKey, String(decoding: d, as: UTF8.self)) }
        await diagnostics.log(.warning, "fetch", "download \(during ? "stopped" : "refused"): low on space",
                              public: "download \(during ? "stopped" : "refused"): low on space (\(low.publicLine))")
        onJournalChange?()
    }

    /// The last refusal for disk space, until room came back or the person marked it resolved.
    public func lowDiskSpace() async -> LowDiskSpace? {
        guard let s = try? await store.meta(Self.lowDiskKey) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(LowDiskSpace.self, from: Data(s.utf8))
    }

    func clearLowDiskSpace() async {
        try? await store.setMeta(Self.lowDiskKey, nil)
        onJournalChange?()
    }
}

/// Who asked for a download (NSFileProviderRequest.isSystemRequest on the Mac).
public enum FetchAsker: String, Sendable { case person, system }

/// What Pause lets through (Mac results for 081c225: with the domain disconnected, opening a file that
/// wasn't downloaded hung for 9 s and failed). As in iCloud Drive: a file someone opens still comes down;
/// what the system fetches by itself, and a run of whole files (a folder downloaded, the 11:11 runaway),
/// waits for Resume.
public enum PausedFetches {
    /// Whole files let through in `window`, and at once.
    public static let burst = 3
    public static let window: TimeInterval = 30
    public static let inFlight = 2

    public static func admits(asker: FetchAsker, startedInWindow: Int, inFlight running: Int) -> Bool {
        asker == .person && startedInWindow < burst && running < inFlight
    }
}
