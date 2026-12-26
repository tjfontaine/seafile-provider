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
        #if os(macOS) || os(iOS)
        if let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let a = v.volumeAvailableCapacityForImportantUsage, let t = v.volumeTotalCapacity {
            return DiskReading(available: a, total: Int64(t))
        }
        #endif
        guard let fs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
              let free = (fs[.systemFreeSize] as? NSNumber)?.int64Value, let size = (fs[.systemSize] as? NSNumber)?.int64Value else { return nil }
        return DiskReading(available: free, total: size)
    }

    /// Human-readable file-style byte count (clamped to >= 0).
    public static func formattedByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }

    /// Sums the size of regular files under `url` (0 if missing or unreadable).
    public static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            if let alloc = vals.fileAllocatedSize {
                total += Int64(alloc)
            } else if let size = vals.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Status line after Free Up Space completes, reassuring the user that server files are untouched.
    public static func spaceFreedFeedback(bytesFreed: Int64?) -> String {
        if let bytes = bytesFreed, bytes > 0 {
            return "Freed \(formattedByteCount(bytes)) — files remain safely on Seafile."
        }
        return "Local cache cleared — files remain safely on Seafile."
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
/// Mac results for 081c225: 23 of 24 libraries were freed and the 24th said only
/// "NSCocoaErrorDomain 256" (NSFileReadUnknownError, no underlying error). The library held a pinned
/// file, a folder the server had replaced minutes before and files the system was still reconciling.
/// A pinned item is never an error here: it is counted as kept. A library the system refuses whole is
/// tried again once after a short wait, then item by item (EvictionPlan), so one busy or pinned item no
/// longer keeps the rest of the library on the Mac. What is left is said per library, in plain words.
public struct EvictionSummary: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case freed
        /// Freed, except these many items set to Keep Downloaded (not a failure).
        case freedKeepingPinned(Int)
        case keptChanges
        case busy
        /// The error's codes ("NSCocoaErrorDomain 256"): the system gave no reason we can name.
        case failed(String)

        public var freedSomething: Bool {
            switch self { case .freed, .freedKeepingPinned: true; default: false }
        }

        /// Why a library kept files, in plain words; nil when it was freed whole.
        public var reason: String? {
            switch self {
            case .freed: nil
            case .freedKeepingPinned(let n): n == 0 ? "kept items set to Keep Downloaded" : "kept \(Wording.count(n, "item")) set to Keep Downloaded"
            case .keptChanges: "has changes not yet uploaded"
            case .busy: "busy syncing, try again in a minute"
            case .failed(let code): "\(HostPlatform.current.osName) didn't say why (\(code))"
            }
        }

    }

    /// An evictItem error as what it means for the person. `provider` maps an NSFileProviderErrorDomain
    /// code (the Apple side knows the enum); Cocoa's NSFileWriteNoPermissionError is local changes
    /// (Apple: "If the item has local changes, it fails with an NSFileWriteNoPermissionError error"),
    /// EBUSY is busy, and anything else, a bare NSCocoaErrorDomain 256 included, is a refusal with its codes.
    public static func outcome(of error: any Error, provider: (Int) -> Outcome?) -> Outcome {
        let ns = error as NSError
        if ns.domain == "NSFileProviderErrorDomain", let o = provider(ns.code) { return o }
        if ns.domain == NSCocoaErrorDomain, ns.code == 513 /* NSFileWriteNoPermissionError */ { return .keptChanges }
        if ns.domain == NSPOSIXErrorDomain, ns.code == 16 /* EBUSY */ { return .busy }
        return .failed(Redact.code(error))
    }

    /// What a refused folder adds to the pass: its own refusal when pinned; its items one by one; and,
    /// when none of its items stayed (so nothing explains the refusal), its own outcome once more after
    /// them (`again`: evicted again, now that its items went). Mac results for f3a5357: a folder refused
    /// with a bare 256 whose items all went was counted as freed, 50 + 5 of 55.
    public static func folderItems(own: Outcome, inner: [Outcome], again: Outcome?) -> [Outcome] {
        var out: [Outcome] = []
        if case .freedKeepingPinned = own { out.append(own) }
        out += inner
        if folderNeedsAgain(own: own, inner: inner) { out.append(again ?? own) }
        return out
    }

    /// Whether a refused folder's own outcome must be tried again after its items (see folderItems).
    public static func folderNeedsAgain(own: Outcome, inner: [Outcome]) -> Bool {
        Tally.of(inner).kept == 0 && !own.freedSomething
    }

    /// What an item-by-item pass came to, counted by kind (Mac results for 41b9352: five items refused
    /// with -2008 showed as "4 pinned", and one bare NSCocoaErrorDomain 256 wasn't mentioned at all).
    /// Every item evicted on its own counts once: a pinned folder is one item, and so is each pinned
    /// item inside it.
    public struct Tally: Sendable, Equatable {
        public var freed = 0, pinned = 0, changes = 0, busy = 0, refused = 0
        public init(freed: Int = 0, pinned: Int = 0, changes: Int = 0, busy: Int = 0, refused: Int = 0) {
            self.freed = freed; self.pinned = pinned; self.changes = changes; self.busy = busy; self.refused = refused
        }
        public static func of(_ items: [Outcome]) -> Tally {
            var t = Tally()
            for o in items {
                switch o {
                case .freed: t.freed += 1
                case .freedKeepingPinned(let n): t.pinned += max(n, 1)
                case .keptChanges: t.changes += 1
                case .busy: t.busy += 1
                case .failed: t.refused += 1
                }
            }
            return t
        }
        public var kept: Int { pinned + changes + busy + refused }

        /// "kept 4 items set to Keep Downloaded, 1 item macOS wouldn't free"; nil when nothing stayed.
        public var reason: String? {
            var parts: [String] = []
            if pinned > 0 { parts.append("kept \(Wording.count(pinned, "item")) set to Keep Downloaded") }
            if changes > 0 { parts.append("\(Wording.count(changes, "item")) with changes not yet uploaded") }
            if busy > 0 { parts.append("\(Wording.count(busy, "item")) busy syncing, try again in a minute") }
            if refused > 0 { parts.append("\(Wording.count(refused, "item")) macOS wouldn't free") }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    public struct Library: Sendable, Equatable {
        public var name: String
        /// The library-level outcome (what evictItem on the library came to, after its retry).
        public var outcome: Outcome
        /// The item-by-item pass, when there was one: it replaces the library-level outcome.
        public var items: Tally?
        public init(_ name: String, _ outcome: Outcome, items: Tally? = nil) { self.name = name; self.outcome = outcome; self.items = items }

        public var reason: String? { items.map { $0.reason } ?? outcome.reason }
        /// Freed whole: nothing stayed.
        public var fullyFreed: Bool { reason == nil }
        /// Some of it was freed: all but its pinned items, or an item-by-item pass freed something.
        public var freedSomething: Bool {
            if let t = items { return t.freed > 0 || t.kept == t.pinned }
            return outcome.freedSomething
        }
    }

    /// How the result is shown: success and info go in a result row and a notification; only a run
    /// that freed nothing is a problem.
    public enum Level: String, Sendable { case success, info, problem }

    public var libraries: [Library] = []
    /// Stopped: the account's Finder extension isn't there (ExtensionHealth); said once, not per library.
    public var extensionOff = false
    /// Free space gained on the volume (nil when not measured or not grown: eviction can finish later).
    public var bytesFreed: Int64?
    public init(_ libraries: [Library] = [], bytesFreed: Int64? = nil) { self.libraries = libraries; self.bytesFreed = bytesFreed }

    /// Libraries freed whole, and those of which only part was freed (Mac results for 41b9352: "in 24
    /// libraries" counted the one that kept items).
    public var fullyFreed: Int { libraries.filter(\.fullyFreed).count }
    public var freedCount: Int { libraries.filter(\.freedSomething).count }
    public var kept: [Library] { libraries.filter { $0.reason != nil } }

    public var level: Level {
        if extensionOff { return .problem }
        if libraries.isEmpty { return .info }
        if freedCount == 0 { return .problem }
        return kept.isEmpty ? .success : .info
    }

    /// "Freed 3.2 GB in 23 libraries; L144: kept 4 items set to Keep Downloaded, 1 item macOS wouldn't
    /// free. Freed files stay on the server."
    public var sentence: String {
        if extensionOff { return ExtensionHealth.message }
        if libraries.isEmpty { return "Nothing to free up." }
        let keptText = kept.map { "\($0.name): \($0.reason!)" }.joined(separator: "; ")
        if freedCount == 0 { return "Seafile couldn't free up space. \(keptText)." }
        let amount = bytesFreed.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
        let what = amount ?? "up space"
        var s = fullyFreed > 0 ? "Freed \(what) in \(Wording.count(fullyFreed, "library", "libraries"))" : "Freed \(amount ?? "some space")"
        if !kept.isEmpty { s += "; \(keptText)" }
        return s + ". Freed files stay on the server."
    }

    /// The panel's line while it runs: "Freeing up space… 3 of 24 libraries".
    public static func progressLine(done: Int, total: Int) -> String {
        "Freeing up space… \(min(done, total)) of \(Wording.count(total, "library", "libraries"))"
    }

    /// The notification: shown at once, also when the panel has closed (Mac results for 081c225).
    public func notice(accountID: String) -> UserNotice {
        UserNotice(kind: level == .problem ? .spaceNotFreed : .spaceFreed, accountID: accountID, id: "free-up-space-\(accountID)",
                   title: level == .problem ? "Couldn't free up space" : "Freed up space", body: sentence, action: .openApp, button: nil)
    }
}

/// What to do after a library-level evict: once more after a short wait for a busy or unknown refusal
/// (the system may still be reconciling a change), then item by item; pinned children (the system's
/// nonEvictableChildren) go item by item at once, so the rest is freed.
public enum EvictionPlan {
    public enum Step: Equatable, Sendable { case done, retry(afterSeconds: Double), itemByItem }
    public static let retryWait = 2.0
    /// How deep and how many items the item-by-item pass goes before it stops and reports what it has.
    public static let maxDepth = 3, maxItems = 2000

    public static func next(after outcome: Outcome, attempt: Int) -> Step {
        switch outcome {
        case .freed, .keptChanges: return .done
        case .freedKeepingPinned: return .itemByItem
        case .busy, .failed: return attempt == 0 ? .retry(afterSeconds: retryWait) : .itemByItem
        }
    }
    public typealias Outcome = EvictionSummary.Outcome
}
