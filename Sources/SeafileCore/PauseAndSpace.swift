import Foundation

// Pause and the disk-space guard ("Pause, eviction and disk space", ARCHITECTURE.md). From an incident on a
// trial Mac (macOS 26.6, build 88): one Finder request started a recursive download of a ~300 GB folder at
// up to 111 MB/s; nothing in the app could stop it and it would have filled the disk.

/// The person's Pause in the app's menu, kept as a file in the App Group container so it holds across
/// launches of the app and of the extension, which reads it at every request and every second while it runs.
public struct SyncPause: Sendable {
    public let url: URL
    public init(directory: URL) { url = directory.appendingPathComponent("paused.json") }

    struct Record: Codable { var since: Date }

    /// When the person paused, nil when syncing runs.
    public func since() -> Date? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        // a file that can't be read still means paused: the person asked for it
        return (try? dec.decode(Record.self, from: d))?.since ?? .distantPast
    }

    public var isPaused: Bool { FileManager.default.fileExists(atPath: url.path) }

    public func set(_ on: Bool, now: Date = Date()) throws {
        if on {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
            try e.encode(Record(since: now)).write(to: url, options: .atomic)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// Free and total bytes of the volume a download is written to.
public struct DiskReading: Sendable, Equatable {
    public var available: Int64
    public var total: Int64
    public init(available: Int64, total: Int64) { self.available = available; self.total = total }

    /// The volume holding `url`. On macOS the capacity "for important usage" (it counts what the system
    /// can purge, as Finder does; Apple: volumeAvailableCapacityForImportantUsageKey); elsewhere the free size.
    public static func of(_ url: URL) -> DiskReading? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        #if os(macOS)
        if let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let a = v.volumeAvailableCapacityForImportantUsage, let t = v.volumeTotalCapacity {
            return DiskReading(available: a, total: Int64(t))
        }
        #endif
        guard let fs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
              let free = (fs[.systemFreeSize] as? NSNumber)?.int64Value, let size = (fs[.systemSize] as? NSNumber)?.int64Value else { return nil }
        return DiskReading(available: free, total: size)
    }
}

/// Whether downloads may go on: what is in flight and what is asked for must leave `margin` free.
public enum DiskGuard {
    /// 10% of the volume, at most 20 GB: a small disk keeps a tenth, a large one never less than 20 GB.
    public static func margin(total: Int64) -> Int64 { min(total / 10, 20_000_000_000) }
    /// How often a running download looks at the disk again.
    public static let recheckEvery: Int64 = 64 << 20

    /// nil when there is room; else what was short, for the row and the log.
    public static func check(_ disk: DiskReading, needed: Int64) -> LowDiskSpace? {
        let margin = margin(total: disk.total)
        guard disk.available - needed < margin else { return nil }
        return LowDiskSpace(available: disk.available, needed: needed, margin: margin, date: Date())
    }
}

/// Downloads stopped because the disk would get too full: what the Needs a look row says.
public struct LowDiskSpace: Codable, Sendable, Equatable {
    public var available: Int64
    public var needed: Int64
    public var margin: Int64
    public var date: Date
    public init(available: Int64, needed: Int64, margin: Int64, date: Date) {
        self.available = available; self.needed = needed; self.margin = margin; self.date = date
    }

    static func gb(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: max(n, 0), countStyle: .file) }

    /// Sizes only (no names), so the public log may carry it.
    public var publicLine: String { "\(Self.gb(available)) free, \(Self.gb(needed)) to download, \(Self.gb(margin)) kept free" }

    public var row: NeedsALookItem {
        NeedsALookItem(id: NeedsALookItem.lowDiskID, kind: .lowDiskSpace, library: "", path: "/",
                       detail: "\(available)|\(needed)|\(margin)", date: date)
    }
}

/// The files downloading now, for the menu's progress line.
public struct DownloadProgress: Codable, Sendable, Equatable {
    public var files: Int
    public var bytesLeft: Int64
    public init(files: Int, bytesLeft: Int64) { self.files = files; self.bytesLeft = bytesLeft }

    /// "Downloading 3 files, 2.1 GB left" (nil when nothing downloads).
    public var line: String? {
        guard files > 0 else { return nil }
        return "Downloading \(Wording.count(files, "file")), \(ByteCountFormatter.string(fromByteCount: bytesLeft, countStyle: .file)) left"
    }
}

/// What "Free Up Space" did, library by library (NSFileProviderManager.evictItem on each).
public struct EvictionSummary: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable { case freed, keptPinned, keptChanges, busy, failed(String) }
    public var outcomes: [Outcome] = []
    public init() {}

    /// One sentence for the menu.
    public var sentence: String {
        let freed = outcomes.filter { $0 == .freed }.count
        let kept = outcomes.count - freed
        if outcomes.isEmpty { return "Nothing to free up." }
        var s = freed == outcomes.count ? "Freed up space: downloaded files were removed from this Mac. They stay on the server."
            : "Freed up space in \(Wording.count(freed, "library", "libraries")). They stay on the server."
        if kept > 0 {
            s += " \(Wording.count(kept, "library", "libraries")) kept files: items set to Keep Downloaded, changes not yet uploaded, or files open in an app."
        }
        return s
    }
}
