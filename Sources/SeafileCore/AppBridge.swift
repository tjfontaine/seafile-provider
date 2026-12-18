import Foundation

/// Requests from the app to the extension, through a file in the shared container: the app appends a
/// command and signals the working set; the extension drains the inbox at the start of each change
/// enumeration (and on its own timer). No XPC needed, and nothing is lost if the extension isn't running.
public enum AppCommand: Codable, Sendable, Equatable {
    case syncNow
    case setPinned(itemID: String, pinned: Bool)
    case dismiss(needsALookID: String)
    case retry(needsALookID: String)
    case setHiddenLibraries([String])
    case resetChangeLog     // after a restore: makes the system re-enumerate everything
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

    /// Appends one command (one JSON object per line). Safe to call from several app threads at once:
    /// each line is written with a single append of less than PIPE_BUF.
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
        if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: line)
    }

    /// Takes every pending command: renames the inbox away first so posts during the drain land in a new file.
    /// Lines that are not sealed with the shared key (once there is one), or are too old, are dropped.
    public func drain(now: Date = Date()) -> [AppCommand] {
        let taken = url.appendingPathExtension("draining-\(UUID().uuidString)")
        guard (try? FileManager.default.moveItem(at: url, to: taken)) != nil else { return [] }
        defer { try? FileManager.default.removeItem(at: taken) }
        guard let data = try? Data(contentsOf: taken) else { return [] }
        return data.split(separator: 0x0A).compactMap { decode(Data($0), now: now) }
    }

    func decode(_ line: Data, now: Date) -> AppCommand? {
        if let env = try? JSONDecoder().decode(SealedEnvelope.self, from: line) {
            let payload = Data(env.payload.utf8)
            guard let seal, seal.verify(payload, mac: env.mac), let s = try? JSONDecoder().decode(Signed.self, from: payload),
                  abs(now.timeIntervalSince1970 - s.t) <= Self.replayWindow else { return nil }
            return s.c
        }
        guard acceptUnsealed else { return nil }
        return try? JSONDecoder().decode(AppCommand.self, from: line)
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
                    if let item = try await needsALook().first(where: { $0.id == nid }) { try await dismiss(item) }
                case .retry(let nid):
                    if let item = try await needsALook().first(where: { $0.id == nid }) { try await retry(item); signal = true }
                case .setHiddenLibraries(let ids):
                    setHiddenLibraries(Set(ids.compactMap(RepoID.init))); signal = true
                case .resetChangeLog:
                    try await store.pruneChangeLog(keep: 0); signal = true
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
public struct RoutingTransport: HTTPTransport {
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
    public func send(_ r: HTTPRequest) async throws -> HTTPResponse {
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

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Bool
    init(_ v: Bool) { self.v = v }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

/// Where the extension keeps its own copy of content the system hands it (the system's URL is only
/// valid during the call). Files stay until the journal entry is done; orphans are removed at start.
public struct StagingArea: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func stage(_ source: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dest = directory.appendingPathComponent(UUID().uuidString.lowercased())
        // A copy, not a hard link: the system may reuse its file. On APFS copyItem clones, so it costs nothing.
        try FileManager.default.copyItem(at: source, to: dest)
        return dest.path
    }

    /// Removes staged files no open journal entry refers to.
    public func removeOrphans(keeping inUse: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for n in names {
            let p = directory.appendingPathComponent(n).path
            if !inUse.contains(p) { try? FileManager.default.removeItem(atPath: p) }
        }
    }
}
