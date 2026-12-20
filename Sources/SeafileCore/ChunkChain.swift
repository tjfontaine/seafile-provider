import Foundation

/// The next detached chunk, sent with no upload run waiting (Mac results for fc99e08, item 2: with the app
/// quit, the extension's own upload detached after one chunk, the chunk landed with status 200, and nothing
/// moved for minutes, since nothing woke the extension). The transfer that ends is reported to the process
/// that holds the background session: the extension still running after its call was reaped, or launched
/// again by the system for the session's events. That process sends the next chunk itself, from what this
/// record keeps, so every chunk's end moves the upload on; after the last one (or when it can't go on) it
/// wakes the extension (a working-set signal), whose recovery continues from the server's offset and
/// commits. "Uploads that outlive the extension" in ARCHITECTURE.md.
///
/// Kept in the account's chunk directory as `<key>.chain` (the key is a digest of the session id, never
/// the id). It holds the staged file's path, its size, the chunk size and the item: no session id, link or
/// token. The request itself (URL and headers) is the ended task's own, kept by the system.
public struct ChunkChain: Codable, Sendable, Equatable {
    public var source: String
    public var size: Int64
    public var chunk: Int64
    public var itemID: ItemID?

    public init(source: String, size: Int64, chunk: Int64, itemID: ItemID?) {
        self.source = source; self.size = size; self.chunk = chunk; self.itemID = itemID
    }

    static let suffix = ".chain"
    /// Records older than this are left over (a server keeps an upload session 24 h).
    public static let staleAfter: TimeInterval = 26 * 3600

    public static func file(key: String, in directory: URL) -> URL { directory.appendingPathComponent(key + suffix) }
    static func isChainName(_ n: String) -> Bool { n.hasSuffix(suffix) && !n.contains("/") && !n.hasPrefix(".") }

    public func save(key: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(key: key, in: directory), options: .atomic)
    }
    public static func load(key: String, in directory: URL) -> ChunkChain? {
        (try? Data(contentsOf: file(key: key, in: directory))).flatMap { try? JSONDecoder().decode(ChunkChain.self, from: $0) }
    }
    public static func remove(key: String, in directory: URL) {
        try? FileManager.default.removeItem(at: file(key: key, in: directory))
    }

    /// The offset a chunk file was cut at (`<key>-<offset>-<uuid>.chunk`).
    public static func offset(ofChunk name: String) -> Int64? {
        let parts = name.split(separator: "-", maxSplits: 2)
        return parts.count == 3 ? Int64(parts[1]) : nil
    }

    /// The server's offset in a PUT's answer (the session's view), if it gave one.
    public static func landedOffset(_ body: Data) -> Int64? {
        guard let o = (try? JSONSerialization.jsonObject(with: body.prefix(4096))) as? [String: Any] else { return nil }
        return (o["offset"] as? NSNumber)?.int64Value
    }

    public enum Next: Sendable, Equatable {
        /// Send this chunk file (the caller owns it now) at this offset, for this item.
        case send(offset: Int64, file: URL, itemID: ItemID?)
        /// The last chunk landed: wake the extension to commit.
        case finished
        /// Nothing more from here (the reason, for the log); `wake`: the extension should look.
        case stopped(String, wake: Bool)
    }

    /// What follows a detached chunk that ended with no call waiting. `claimed`: an upload run in this
    /// process has the session (it continues itself, after the chunk; never two senders).
    public static func afterChunk(key: String, chunkFile: String, chunkBytes: Int64, status: Int, failed: Bool,
                                  body: Data, in directory: URL, claimed: Bool) -> Next {
        guard !claimed else { return .stopped("an upload runs here", wake: false) }
        guard let chain = load(key: key, in: directory) else { return .stopped("no chain record", wake: false) }
        guard !failed, (200..<300).contains(status) else {
            remove(key: key, in: directory)
            return .stopped(failed ? "the chunk failed" : "status \(status)", wake: true)
        }
        guard let landed = landedOffset(body) ?? offset(ofChunk: chunkFile).map({ $0 + chunkBytes }) else {
            remove(key: key, in: directory)
            return .stopped("no offset", wake: true)
        }
        if landed >= chain.size {
            remove(key: key, in: directory)
            return .finished
        }
        do {
            let src = try FileSource(url: URL(fileURLWithPath: chain.source))
            guard src.size == chain.size else {
                remove(key: key, in: directory)
                return .stopped("the staged file changed", wake: true)
            }
            let count = Int(min(chain.chunk, chain.size - landed))
            let f = try ChunkFiles.write(src, offset: landed, count: count, key: key, in: directory)
            return .send(offset: landed, file: f, itemID: chain.itemID)
        } catch {
            remove(key: key, in: directory)
            return .stopped("the next chunk could not be staged", wake: true)
        }
    }

    /// The log line for a step (counts only).
    public static func logLine(_ n: Next, size: Int64?) -> String {
        switch n {
        case .send(let o, _, _): return "next chunk sent here at \(o) of \(size.map(String.init) ?? "?") bytes"
        case .finished: return "last chunk landed; the extension is woken to commit"
        case .stopped(let why, let wake): return "chunks not chained: \(why)\(wake ? "; the extension is woken" : "")"
        }
    }
}
