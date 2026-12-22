import Foundation

/// Reads file contents over the sync protocol: whole 8 MiB blocks, several in flight, each verified.
/// Partial reads (video scrubbing, Quick Look, EXIF) fetch only the blocks covering the range.
public struct BlockReader: Sendable {
    public let client: SeafileClient
    public let repo: RepoID
    /// Default concurrent block fetches: lower on iOS to stay well inside the extension Jetsam memory limit.
    public static let defaultMaxInFlight: Int = {
        #if os(iOS)
        return 2
        #else
        return 6
        #endif
    }()
    /// Blocks in flight per file. SeaDrive uses 1; 4-8 hides per-block latency on the LAN and RTT away.
    public var maxInFlight: Int

    public init(client: SeafileClient, repo: RepoID, maxInFlight: Int = BlockReader.defaultMaxInFlight) {
        self.client = client; self.repo = repo; self.maxInFlight = max(1, maxInFlight)
    }

    public func layout(file: ObjectID) async throws -> FileLayout {
        if file.isEmpty { return try FileLayout(file: FileObject(size: 0, blockIDs: []), blockSizes: []) }
        guard case .file(let f)? = try await client.fsObjects(repo, [file])[file] else { throw SeafileError.corrupt("\(file) is not a file") }
        let isEncrypted = await client.repoCrypt(repo) != nil
        return try FileLayout(file: f, blockSizes: try await client.blockMap(repo, file: file), encrypted: isEncrypted)
    }

    /// Fetches the given blocks with at most `maxInFlight` requests at a time. `onBlock` gets each
    /// block (index, bytes) as it arrives, in completion order; write it at `layout.start(ofBlock:)`.
    public func fetch(_ layout: FileLayout, blocks: Range<Int>,
                      onBlock: @Sendable (Int, Data) async throws -> Void) async throws {
        let c = client, r = repo
        let crypt = await c.repoCrypt(r)
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var next = blocks.lowerBound
            func launch() {
                let i = next, id = layout.blockIDs[i]
                next += 1
                group.addTask {
                    let raw = try await c.block(r, id)
                    let want = layout.ends[i] - layout.start(ofBlock: i)
                    guard raw.count == want else { throw SeafileError.corrupt("block \(i) is \(raw.count) bytes, expected \(want)") }
                    let d = if let crypt { try crypt.decrypt(raw) } else { raw }
                    return (i, d)
                }
            }
            while next < blocks.upperBound && next - blocks.lowerBound < maxInFlight { launch() }
            while let (i, d) = try await group.next() {
                try await onBlock(i, d)
                if next < blocks.upperBound { launch() }
            }
        }
    }

    /// The bytes of `range` (clamped to the file).
    public func read(_ layout: FileLayout, range: Range<Int64>) async throws -> Data {
        let idx = layout.blocks(covering: range)
        if idx.isEmpty { return Data() }
        let lo = max(range.lowerBound, 0), hi = min(range.upperBound, layout.size)
        let parts = BlockParts()
        try await fetch(layout, blocks: idx) { i, d in await parts.put(i, d) }
        var out = Data(capacity: Int(hi - lo))
        for i in idx {
            let start = layout.start(ofBlock: i)
            let d = await parts.get(i)
            let a = Int(max(lo, start) - start), b = Int(min(hi, layout.ends[i]) - start)
            out.append(d[d.startIndex + a ..< d.startIndex + b])
        }
        return out
    }
}

actor BlockParts {
    var parts: [Int: Data] = [:]
    func put(_ i: Int, _ d: Data) { parts[i] = d }
    func get(_ i: Int) -> Data { parts[i] ?? Data() }
}
