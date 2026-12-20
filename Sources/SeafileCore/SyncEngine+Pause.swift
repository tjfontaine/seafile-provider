import Foundation

// Pause and the disk-space guard in the engine ("Pause, eviction and disk space", ARCHITECTURE.md).
// While paused, no download or upload starts and the running ones stop: downloads at their next block,
// background uploads at once (left pending; the upload session keeps what the server has, and the next
// run continues from its offset). Writes the system hands over are refused with `paused`, which the
// extension reports as serverUnreachable: the system keeps them and asks again once told the error is
// resolved (on Resume).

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

    /// Throws `paused` while the person has paused syncing.
    func checkRunning() throws { if paused { throw EngineError.paused } }

    /// The bytes still to come for every download in flight.
    var downloadBytesLeft: Int64 { downloads.values.reduce(0) { $0 + max(0, $1.total - $1.done) } }

    /// The menu's download line: files in flight and bytes left (nil when none).
    func downloadProgress() -> DownloadProgress? {
        downloads.isEmpty ? nil : DownloadProgress(files: downloads.count, bytesLeft: downloadBytesLeft)
    }

    /// Registers a download of `size` bytes into `url`'s volume. Refused while paused, and when it and the
    /// downloads in flight would leave less than the margin free (`lowDiskSpace`, with a Needs a look row).
    func beginDownload(size: Int64, to url: URL) async throws -> UUID {
        try checkRunning()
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
        try checkRunning()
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
        onJournalChange?()
    }

    /// Runs one download under the guard: registered for progress, stopped by Pause or a full disk.
    func guardedDownload<T: Sendable>(size: Int64, to url: URL, _ body: (@escaping @Sendable (Int64) async throws -> Void) async throws -> T) async throws -> T {
        let token = try await beginDownload(size: size, to: url)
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
