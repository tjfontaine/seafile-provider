import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Requests from the app to the extension, through a file in the shared container: the app appends a
/// command and signals the working set; the extension drains the inbox at the start of each change
/// enumeration (and on its own timer). No XPC needed, and nothing is lost if the extension isn't running.
public enum AppCommand: Codable, Sendable, Equatable {
    case syncNow
    case setPinned(itemID: String, pinned: Bool)
    case dismiss(needsALookID: String)
    case retry(needsALookID: String)
    case setHiddenLibraries([String])
    /// Shared libraries the person allowed changes to from this Mac (P0); the rest they don't own are read-only.
    case setWritableShared([String])
    case resetChangeLog     // after a restore: makes the system re-enumerate everything
    /// The notification server pushed a change for this library to the app: sync it now, ahead of the
    /// catch-up's rate limit (finding 72b).
    case syncLibrary(String)
    /// The app saw the library list change: refresh it now. The extension's own inbox loop runs this too,
    /// and signals through its own manager, so a new library shows even when the app's signal is lost
    /// (finding 84).
    case refreshLibraries
    /// The person signed in again (finding 91): the extension opens its AuthGate even if the server
    /// handed back the same token, and signals.
    case signedIn
    /// The person signed out in the app (finding 231): the extension stops using the token it holds in
    /// memory (its engine and watcher end) instead of working on until a 401.
    case signedOut

    /// Done on this Mac alone, without the server (finding 162a: Mark as Resolved waited behind a Sync
    /// Now while the server didn't answer).
    public var isLocal: Bool {
        switch self {
        case .dismiss, .setHiddenLibraries, .setWritableShared, .resetChangeLog, .signedIn, .signedOut: true
        case .syncNow, .setPinned, .retry, .syncLibrary, .refreshLibraries: false
        }
    }

    /// Local commands first, each group in the order it came.
    public static func ordered(_ c: [AppCommand]) -> (local: [AppCommand], network: [AppCommand]) {
        (c.filter(\.isLocal), c.filter { !$0.isLocal })
    }
}

/// What the app posts to the extension's inbox for what its watcher saw (findings 72b, 84).
public enum WatchCommands {
    public static func commands(for reason: ServerWatch.Reason) -> [AppCommand] {
        switch reason {
        case .pushed(let repo): return [.syncLibrary(repo.value)]
        case .libraries, .firstLook: return [.refreshLibraries]
        // the extension finds the 401 itself when the system starts it; the signal is enough (finding 154)
        case .signedOut: return []
        }
    }
}

public struct CommandInbox: Sendable {
    public let url: URL
    public let seal: ConfigSeal?
    public let acceptUnsealed: Bool
    /// A sealed command older than this is refused (a copied line cannot be replayed later).
    public static let replayWindow: TimeInterval = 24 * 3600

    public init(directory: URL, accountID: String, seal: ConfigSeal? = nil, acceptUnsealed: Bool? = nil) {
        url = directory.appendingPathComponent("commands-\(AccountID.pathComponent(accountID)).jsonl")
        self.seal = seal
        self.acceptUnsealed = acceptUnsealed ?? (seal == nil)
    }

    struct Signed: Codable { var t: Double; var c: AppCommand }

    /// Appends one command (one JSON object per line), under an exclusive lock on the inbox file and with
    /// O_APPEND, so posts from several threads or processes and a drain in the extension never lose or
    /// interleave a line (review finding 33).
    /// VERIFY-ON-MAC (handoff VERIFY 19): flock between the sandboxed app and extension on the App Group file.
    public func post(_ c: AppCommand, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line: Data
        if let seal {
            let payload = try JSONEncoder().encode(Signed(t: now.timeIntervalSince1970, c: c))
            line = try JSONEncoder().encode(SealedEnvelope(payload: String(decoding: payload, as: UTF8.self), mac: seal.mac(payload)))
        } else {
            line = try JSONEncoder().encode(c)
        }
        line.append(0x0A)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN) }
        try line.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = write(fd, b.baseAddress! + off, b.count - off)
                if n < 0 { if errno == EINTR { continue }; throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                off += n
            }
        }
    }

    /// Takes every pending command: reads and empties the inbox under the same lock posts take, so a post
    /// lands either in this drain or in the next one, never in between (review finding 33). Lines that
    /// are not sealed with the shared key (once there is one), or are too old, are dropped.
    public func drain(now: Date = Date()) -> [AppCommand] {
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return [] }
        defer { flock(fd, LOCK_UN) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return [] }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        guard ftruncate(fd, 0) == 0 else { return [] } // not emptied: leave it for the next drain rather than run twice
        // a sealed line is taken once (finding 235: a copied line could be appended again within the
        // window): the seals taken in the window are kept beside the inbox, under the same lock
        var seen = loadSeen(now: now)
        let out: [AppCommand] = data.split(separator: 0x0A).compactMap { raw in
            guard let (c, mac) = decode(Data(raw), now: now) else { return nil }
            if let mac {
                guard seen[mac] == nil else { return nil }
                seen[mac] = now.timeIntervalSince1970
            }
            return c
        }
        if seal != nil { saveSeen(seen) }
        return out
    }

    var seenURL: URL { url.appendingPathExtension("seen") }

    func loadSeen(now: Date) -> [String: Double] {
        guard seal != nil, let d = try? Data(contentsOf: seenURL),
              let m = try? JSONDecoder().decode([String: Double].self, from: d) else { return [:] }
        return m.filter { now.timeIntervalSince1970 - $0.value <= Self.replayWindow * 2 }
    }

    func saveSeen(_ m: [String: Double]) {
        guard let d = try? JSONEncoder().encode(m) else { return }
        try? d.write(to: seenURL, options: .atomic)
    }

    /// The command, and the seal that vouched for it (nil for an unsealed line).
    func decode(_ line: Data, now: Date) -> (AppCommand, String?)? {
        if let env = try? JSONDecoder().decode(SealedEnvelope.self, from: line) {
            let payload = Data(env.payload.utf8)
            guard let seal, seal.verify(payload, mac: env.mac), let s = try? JSONDecoder().decode(Signed.self, from: payload),
                  abs(now.timeIntervalSince1970 - s.t) <= Self.replayWindow else { return nil }
            return (s.c, env.mac)
        }
        guard acceptUnsealed else { return nil }
        return (try? JSONDecoder().decode(AppCommand.self, from: line)).map { ($0, nil) }
    }
}

extension SyncEngine {
    /// Applies app commands. Returns true when the system should be told to re-enumerate.
    public func apply(_ commands: [AppCommand]) async -> Bool {
        var signal = false
        for c in commands {
            do {
                switch c {
                case .syncNow:
                    await syncAll(); signal = true
                case .setPinned(let id, let on):
                    try await setPinned(ItemID(raw: id), on); signal = true
                case .dismiss(let nid):
                    // an encrypted library's row is remembered by its library id alone, whether or not the
                    // row is listed right now (finding 264: a mark must not depend on the list at that moment)
                    if nid.hasPrefix("enc"), let repo = RepoID(String(nid.dropFirst(3))) {
                        try await store.setMeta(Self.encryptedNotedKey(repo), "1")
                        await diagnostics.log(.info, "look", "encrypted library \(repo.value) marked resolved",
                                              public: "needs a look: \(nid) marked resolved")
                    } else if let item = try await needsALook().first(where: { $0.id == nid }) {
                        try await dismiss(item)
                    } else {
                        await diagnostics.log(.info, "look", "dismiss of \(nid): no such row", public: "needs a look: dismiss of \(nid): no such row")
                    }
                case .retry(let nid):
                    if let item = try await needsALook().first(where: { $0.id == nid }) { try await retry(item); signal = true }
                case .setHiddenLibraries(let ids):
                    await setHiddenLibraries(Set(ids.compactMap(RepoID.init))); signal = true
                case .setWritableShared(let ids):
                    await setWritableShared(Set(ids.compactMap(RepoID.init))); signal = true
                case .resetChangeLog:
                    try await store.resetChangeLog(); signal = true // a new epoch: every anchor expires (31)
                case .refreshLibraries:
                    if try await refreshLibraries() { signal = true }
                case .syncLibrary(let id):
                    if let repo = RepoID(id), try await syncIfOpened(repo) > 0 { signal = true }
                case .signedIn:
                    signal = true // the runtime opened its gate before applying (finding 91)
                case .signedOut:
                    break // the runtime acts on it before applying (finding 231)
                }
            } catch {
                await diagnostics.log(.error, "command", "\(c): \(error)")
            }
        }
        return signal
    }
}

/// Sends large request bodies through `bulk` (a background URLSession on the Mac, which keeps going
/// when the extension is suspended) and everything else through `primary` (review finding 9):
/// block reads stay in the foreground (a reader is waiting, and cancelling must stop them at once),
/// and while the last foreground request failed to reach the server, nothing goes to the background
/// session (it would wait for the network for hours instead of failing).
/// A detached upload-session chunk goes to `bulk` when it can take one, while the server is reachable;
/// otherwise the foreground reads it from its file like any body.
public struct RoutingTransport: DetachableTransport {
    public let primary: any HTTPTransport
    public let bulk: any HTTPTransport
    public let bulkBodyBytes: Int
    private let reachable = LockedFlag(true)
    public init(primary: any HTTPTransport, bulk: any HTTPTransport, bulkBodyBytes: Int = 4 << 20) {
        self.primary = primary; self.bulk = bulk; self.bulkBodyBytes = bulkBodyBytes
    }
    public static func isBulk(_ r: HTTPRequest, bulkBodyBytes: Int) -> Bool {
        if let b = r.body, b.count >= bulkBodyBytes { return true }
        return false
    }
    public var detaches: Bool { (bulk as? any DetachableTransport)?.detaches ?? false }
    public func settleEarlier(key: String) async { await (bulk as? any DetachableTransport)?.settleEarlier(key: key) }
    public func cancelDetached(key: String) async { await (bulk as? any DetachableTransport)?.cancelDetached(key: key) }
    public func uploadLanded(key: String) { (bulk as? any DetachableTransport)?.uploadLanded(key: key) }

    public func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        if r.detached != nil && detaches && reachable.value { return try await bulk.send(r) }
        if Self.isBulk(r, bulkBodyBytes: bulkBodyBytes) && reachable.value { return try await bulk.send(r) }
        do {
            let resp = try await primary.send(r)
            reachable.value = true
            return resp
        } catch {
            if ProviderErrors.classify(error) == .serverUnreachable { reachable.value = false }
            throw error
        }
    }
}

final class LockedFlag: Sendable {
    private let storage: Mutex<Bool>
    init(_ v: Bool) { storage = Mutex(v) }
    var value: Bool {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// Where the extension keeps its own copy of content the system hands it (the system's URL is only
/// valid during the call). Files stay until the journal entry is done; orphans are removed at start.
public struct StagingArea: Sendable {
    public let directory: URL
    /// Files this process staged and has not yet let go of: never orphans, whatever the journal says yet
    /// (finding 81: a createItem replayed at launch staged its copy before the start-up sweep ran).
    let live: Live
    final class Live: Sendable {
        let paths = Mutex<Set<String>>([])
    }
    private let budget: StagingBudget
    private let clone: @Sendable (URL, URL) -> Bool
    public init(directory: URL) {
        self.init(directory: directory, budget: .shared, clone: StagingBudget.cloneOnly)
    }
    init(directory: URL, budget: StagingBudget, clone: @escaping @Sendable (URL, URL) -> Bool) {
        self.directory = directory; live = Live()
        self.budget = budget; self.clone = clone
    }

    public func stage(_ source: URL) throws -> String {
        let dest = directory.appendingPathComponent(UUID().uuidString.lowercased())
        live.paths.withLock { _ = $0.insert(dest.path) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let item = try StagingBudget.measure(source)
            // A clone must never silently fall back to a full copy under the metadata allowance.
            let metadata: Int64 = 1 << 20
            if item.regular, item.bytes > metadata,
               try budget.withReservation(at: directory, bytes: metadata, { clone(source, dest) }) {
                return dest.path
            }
            try budget.withReservation(at: directory, bytes: item.bytes) {
                try FileManager.default.copyItem(at: source, to: dest)
            }
        } catch {
            release(dest.path)
            let ns = error as NSError
            if (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError) ||
                (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) { throw EngineError.lowDiskSpace }
            throw error
        }
        return dest.path
    }

    /// The staged copy, staged again from `source` if it has gone (finding 81): a create is never failed
    /// for a missing staged body while the system's URL is still there to read.
    public func ensure(_ staged: String, from source: URL) throws -> String {
        if FileManager.default.fileExists(atPath: staged) { return staged }
        release(staged)
        return try stage(source)
    }

    /// The process is done with a staged file (the journal holds it, or it was removed).
    public func release(_ path: String) { live.paths.withLock { _ = $0.remove(path) } }
    public func isLive(_ path: String) -> Bool { live.paths.withLock { $0.contains(path) } }

    /// Freeze candidates before reading the journal. A later release cannot add a candidate,
    /// and new stages get fresh UUIDs outside the listing.
    public func removeOrphans(journal: @Sendable () async throws -> Set<String>) async throws {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        // stage registers before copying, so take the live snapshot after listing.
        let held = live.paths.withLock { $0 }
        let inUse = try await journal()
        for n in names {
            let p = directory.appendingPathComponent(n).path
            if !held.contains(p), !inUse.contains(p), !isLive(p) { try? FileManager.default.removeItem(atPath: p) }
        }
    }
}
