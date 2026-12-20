import Foundation

/// Read-ahead for files read in order (Mac results for fc99e08: a sequential read of a 1 GiB file came as
/// 128 partial fetches of 8 MiB, one after the other, each with its own round trips). A partial fetch may
/// answer more than it was asked (fetchPartialContents: the range returned must contain the one requested,
/// aligned), so a read that starts where this item's last one ended gets a larger range: twice the last
/// one's, from 16 MiB up to 128 MiB. 1 GiB is then about a dozen fetches, each with six blocks in flight.
/// A read anywhere else (scrubbing a video, reading a header) gets what it asked, and starts again small.
/// The streams are also what the menu counts as one download each ("Downloading 1 file, 900 MB left").
public struct ReadAhead: Sendable {
    public static let start: Int64 = 16 << 20
    public static let maximum: Int64 = 128 << 20
    /// A read that follows this soon after the last one, within one block of where it ended, is in order.
    public static let linger: TimeInterval = 15
    static let slack: Int64 = 8 << 20

    public struct Stream: Sendable, Equatable {
        public var version: String
        public var size: Int64
        public var servedEnd: Int64
        public var window: Int64
        public var at: Date
        /// The last fetch followed the one before it: a read in order (only these count in the menu).
        public var inOrder: Bool
    }
    public private(set) var streams: [ItemID: Stream] = [:]

    public init() {}

    /// The range to fetch for `asked` (the system's minimal range) of this version of the item.
    public func plan(_ id: ItemID, version: String, asked: Range<Int64>, size: Int64, now: Date = Date()) -> Range<Int64> {
        guard follows(id, version: version, at: asked.lowerBound, size: size, now: now), let s = streams[id] else { return asked }
        let window = Self.window(after: s.window)
        return asked.lowerBound..<min(size, max(asked.upperBound, asked.lowerBound + window))
    }

    /// Whether a read at `offset` continues this item's last one.
    public func follows(_ id: ItemID, version: String, at offset: Int64, size: Int64, now: Date = Date()) -> Bool {
        guard let s = streams[id], s.version == version, s.size == size, now.timeIntervalSince(s.at) < Self.linger else { return false }
        return offset >= s.servedEnd - Self.slack && offset <= s.servedEnd + Self.slack
    }

    static func window(after w: Int64) -> Int64 { min(max(w * 2, start), maximum) }

    /// Records what was served (the range planned, then aligned to blocks).
    public mutating func served(_ id: ItemID, version: String, range: Range<Int64>, size: Int64, now: Date = Date()) {
        let inOrder = follows(id, version: version, at: range.lowerBound, size: size, now: now)
        streams[id] = Stream(version: version, size: size, servedEnd: range.upperBound, window: range.upperBound - range.lowerBound,
                             at: now, inOrder: inOrder)
        streams = streams.filter { now.timeIntervalSince($0.value.at) < Self.linger } // old ones go
    }

    /// Items being read in order and not to their end: (item, bytes left after what was served). A read
    /// that jumps (scrubbing a video) is not a download in progress: it counts only while its fetch is in
    /// flight, with that fetch's size (Mac results for cd8f1ea: "left" jumped with the offset, and a
    /// scrubbed file stayed counted for 15 s).
    public func active(now: Date = Date()) -> [ItemID: Int64] {
        var out: [ItemID: Int64] = [:]
        for (id, s) in streams where s.inOrder && now.timeIntervalSince(s.at) < Self.linger && s.servedEnd < s.size { out[id] = s.size - s.servedEnd }
        return out
    }
}
