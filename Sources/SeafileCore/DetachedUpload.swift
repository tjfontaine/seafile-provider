import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Upload-session chunks that outlive the extension ("Uploads that outlive the extension" in
/// ARCHITECTURE.md). A large write answered early is finished by the extension in the background, but the
/// system ends an idle extension a few seconds after each launch (a trial Mac: about 6 s), so a chunk sent
/// in-process was cancelled with it every time and an upload moved 6 s in every 2 minutes. A detached chunk
/// is a file in the App Group container sent by a background URLSession task: the system's transfer daemon
/// carries it on when the extension goes, and the next launch finds the task (same session identifier),
/// waits for it, and continues from the server's offset.

/// What makes a request a detached chunk: which upload session it belongs to (a digest of the session id,
/// never the id, which stays out of URLs, logs and task descriptions) and the item whose upload it is, so
/// the system can be told the transfer is that item's (NSFileProviderManager.register).
public struct DetachedTransfer: Sendable, Equatable {
    public static let descriptionPrefix = "sfp-chunk:"
    public var key: String
    public var itemID: ItemID?
    public init(key: String, itemID: ItemID?) { self.key = key; self.itemID = itemID }

    public static func key(sessionID: String) -> String { String(SHA1.hexDigest(Data(sessionID.utf8)).prefix(20)) }

    /// The task's description: how a later process recognises the task and finds its chunk file.
    public func taskDescription(file: URL) -> String { Self.descriptionPrefix + key + ":" + file.lastPathComponent }

    /// (key, chunk file name) from a task description; nil for any other task.
    public static func parse(_ description: String?) -> (key: String, file: String)? {
        guard let d = description, d.hasPrefix(descriptionPrefix) else { return nil }
        let rest = d.dropFirst(descriptionPrefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let key = String(rest[..<colon]), file = String(rest[rest.index(after: colon)...])
        guard !key.isEmpty, ChunkFiles.isChunkName(file) else { return nil }
        return (key, file)
    }
}

/// Where and for which item an upload session's chunks are sent detached (SessionResume.detach).
public struct DetachHint: Sendable, Equatable {
    public var directory: URL
    public var itemID: ItemID?
    /// The staged file the upload reads: kept in the session's ChunkChain record, so the process holding
    /// the background session can send the next chunk with no upload run (nil: not chained).
    public var source: String?
    public init(directory: URL, itemID: ItemID?, source: String? = nil) { self.directory = directory; self.itemID = itemID; self.source = source }
}

/// A transport that can send a chunk from a file so that it continues after this process ends.
/// Contract for a request with `detached` and `bodyFile` set: the transport owns the file from the call on
/// and removes it when the transfer ends (or at once if none could be started); the caller never does,
/// since after a reaped call the transfer is still reading it.
public protocol DetachableTransport: HTTPTransport {
    /// Whether detached requests are supported here (a routing transport whose bulk side can't: false).
    var detaches: Bool { get }
    /// Returns once no transfer of this session is in flight (one an earlier process left, found at
    /// start), or after a bound: the next chunk is sent from the server's offset after it, never beside it.
    func settleEarlier(key: String) async
    /// Cancels this session's transfers in flight (its item was deleted; the session is being cancelled).
    func cancelDetached(key: String) async
    /// The session's upload was committed (the transport may log what is left in its chunk directory).
    func uploadLanded(key: String)
}

public extension DetachableTransport {
    func uploadLanded(key: String) {}
}

/// The chunk files: `root`/chunks/<account>/<key>-<offset>-<uuid>.chunk.
public enum ChunkFiles {
    /// The largest chunk a detached PUT carries: the fork's default `upload_session_max_chunk`. A server
    /// configured lower answers 413 and the chunk is halved, down to `minimum`.
    public static let maximum: Int64 = 64 << 20
    public static let minimum: Int64 = 8 << 20
    static let piece = 1 << 20

    public static func directory(root: URL, accountID: String) -> URL {
        root.appendingPathComponent("chunks", isDirectory: true).appendingPathComponent(AccountID.pathComponent(accountID), isDirectory: true)
    }

    static func isChunkName(_ n: String) -> Bool { n.hasSuffix(".chunk") && !n.contains("/") && !n.hasPrefix(".") }

    /// Copies `count` bytes at `offset` of `source` into a new chunk file, a piece at a time (the
    /// extension's memory limit, finding 54). A failed copy leaves no file.
    public static func write(_ source: any UploadSource, offset: Int64, count: Int, key: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = directory.appendingPathComponent("\(key)-\(offset)-\(UUID().uuidString.lowercased()).chunk")
        guard FileManager.default.createFile(atPath: f.path, contents: nil) else { throw SeafileError.transport("could not stage a chunk") }
        do {
            let h = try FileHandle(forWritingTo: f)
            defer { try? h.close() }
            var done = 0
            // Reuse one piece across the whole staged file range instead of allocating
            // and zeroing another MiB for each read. Never write beyond the bytes read.
            if let file = source as? FileSource, count > 0 {
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: min(piece, count), alignment: 16)
                defer { buffer.deallocate() }
                while done < count {
                    let start = offset + Int64(done)
                    let target = UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(count - done))
                    let n = try file.read(offset: start, into: target)
                    guard n > 0 else { throw SeafileError.corrupt("short read at \(start)") }
                    try h.write(contentsOf: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(target).prefix(n)))
                    done += n
                }
            } else {
                while done < count {
                    let d = try source.read(offset: offset + Int64(done), count: min(piece, count - done))
                    guard !d.isEmpty else { throw SeafileError.corrupt("short read at \(offset + Int64(done))") }
                    try h.write(contentsOf: d)
                    done += d.count
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: f)
            throw error
        }
        return f
    }

    /// Removes chunk files that no transfer reads (`keeping`) and that are older than `before` (files this
    /// process is writing are newer). Returns how many went.
    @discardableResult
    public static func sweep(_ directory: URL, keeping: Set<String>, before: Date) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var n = 0
        for f in files where !keeping.contains(f.lastPathComponent) {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard m < before else { continue }
            // a chain record outlives launches (ChunkChain); only a left-over one goes
            if ChunkChain.isChainName(f.lastPathComponent), m > Date().addingTimeInterval(-ChunkChain.staleAfter) { continue }
            if (try? FileManager.default.removeItem(at: f)) != nil { n += 1 }
        }
        return n
    }

    /// How many chunk files the directory holds and their total size: for the log, counts only (the
    /// container itself isn't read on the Mac during checks).
    public static func usage(_ directory: URL) -> (files: Int, bytes: Int64) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var n = 0, b: Int64 = 0
        for f in files where isChunkName(f.lastPathComponent) {
            n += 1
            b += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return (n, b)
    }

    /// Whether any chunk is waiting or in flight for this account (the app wakes the extension sooner).
    public static func inFlight(root: URL, accountID: String) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory(root: root, accountID: accountID).path)) ?? []
        return files.contains(where: isChunkName)
    }
}

/// The detached transfers a transport knows of, by task id: its own and those an earlier process left.
public final class DetachedTasks: Sendable {
    private struct Entry: Sendable { var key: String; var file: String; var cancel: @Sendable () -> Void }
    private let entries = Mutex<[Int: Entry]>([:])

    public init() {}

    public func track(_ id: Int, key: String, file: String, cancel: @escaping @Sendable () -> Void) {
        entries.withLock { $0[id] = Entry(key: key, file: file, cancel: cancel) }
    }

    /// The transfer ended: its chunk file's name, to remove.
    public func finished(_ id: Int) -> String? { entries.withLock { $0.removeValue(forKey: id)?.file } }

    public func isActive(key: String) -> Bool { entries.withLock { $0.values.contains { $0.key == key } } }
    public var files: Set<String> { entries.withLock { Set($0.values.map(\.file)) } }
    public var count: Int { entries.withLock { $0.count } }

    /// Cancels this session's transfers; returns how many.
    @discardableResult
    public func cancel(key: String) -> Int {
        let c = entries.withLock { $0.values.filter { $0.key == key }.map(\.cancel) }
        for f in c { f() }
        return c.count
    }

    /// Waits while a transfer of `key` is in flight, at most `timeout`; returns early on cancellation.
    public func waitUntilIdle(key: String, timeout: Duration, poll: Duration = .milliseconds(250)) async {
        let end = ContinuousClock.now + timeout
        while isActive(key: key), ContinuousClock.now < end {
            do { try await Task.sleep(for: poll) } catch { return }
        }
    }
}
