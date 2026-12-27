import Foundation

// Updates (ARCHITECTURE.md, "Updates"): the app updates itself with Sparkle 2. What decides *when* an
// update may install lives here, as pure functions the app feeds with what it already reads (the
// extension's status files and the system's pending counts), so it is tested on any platform.

/// Which build this is, from the bundle's Info.plist: marketing version, build number (the public repo's
/// commit count on main) and the short commit it was built from (`SeafileGitCommit`).
public struct BuildInfo: Sendable, Equatable {
    public var marketing: String
    public var build: String
    public var commit: String

    public init(marketing: String, build: String, commit: String) {
        self.marketing = marketing; self.build = build; self.commit = commit
    }

    /// Used when a key is missing or was never substituted (`$(…)`): tests, `swift run`, a bare build.
    public static let fallback = BuildInfo(marketing: "0.0.0", build: "0", commit: "unknown")

    /// The values from an Info.plist dictionary; each missing or unsubstituted key takes the fallback's.
    public init(info: [String: Any]?) {
        func value(_ key: String, _ fallback: String) -> String {
            guard let s = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty, !s.contains("$(") else { return fallback }
            return s
        }
        let f = Self.fallback
        self.init(marketing: value("CFBundleShortVersionString", f.marketing), build: value("CFBundleVersion", f.build),
                  commit: value("SeafileGitCommit", f.commit))
    }

    /// The running bundle's (the app's, or the extension's: both carry the same three keys).
    public static let current = BuildInfo(info: Bundle.main.infoDictionary)

    /// `seafile-provider/<marketing> (<build>; <sha>)`: the server log shows which build each Mac runs.
    public var userAgent: String { "seafile-provider/\(marketing) (\(build); \(commit))" }

    /// For About and Diagnostics: `0.1.0 (412, 1a2b3c4)`.
    public var line: String { "\(marketing) (\(build), \(commit))" }
}

/// Whether an update may install now. Sparkle replaces the app bundle and relaunches the app; the
/// extension's journal and staging area live in the App Group and survive that, but the plan
/// (docs: delivery) is to install only when nothing is in the middle of happening.
public enum UpdateGate {
    /// What one account's domain reports.
    public struct Domain: Sendable, Equatable {
        public var accountID: String
        /// Writes in the journal not yet done (pending or sent), or held by the system and not yet handed
        /// to the extension, whichever is more.
        public var pendingWrites: Int
        public var pendingUnknown = false
        /// System requests running in the extension (uploads and fetches).
        public var activeTransfers: Int
        /// Needs a look rows for a held delete (269c): the person still has to decide.
        public var heldDeletes: Int
        /// When the extension wrote this status. An `activeTransfers` older than `UpdateGate.staleAfter`
        /// is not counted: the extension rewrites the file within a second of a request ending, so an
        /// old count is from an extension that stopped. Pending writes and held deletes count at any age
        /// (they are in the journal and the list, not in flight).
        public var updated: Date

        public init(accountID: String, pendingWrites: Int, activeTransfers: Int, heldDeletes: Int, updated: Date) {
            self.accountID = accountID; self.pendingWrites = pendingWrites; self.activeTransfers = activeTransfers
            self.heldDeletes = heldDeletes; self.updated = updated
        }

        /// From the status file the app reads, plus the system's own pending count for the domain.
        public init(_ s: StatusSnapshot, systemPending: Int? = nil) {
            self.init(accountID: s.accountID, pendingWrites: max(s.pendingUploads, systemPending ?? 0),
                      activeTransfers: s.activeTransfers, heldDeletes: s.needsALook.filter { $0.kind == .deleteHeld }.count,
                      updated: s.updated)
            pendingUnknown = systemPending == nil
        }
    }

    public enum Reason: Sendable, Equatable, CustomStringConvertible {
        case pendingUnknown
        case pendingWrites(Int)
        case transferInFlight(Int)
        case heldDelete(Int)

        public var description: String {
            switch self {
            case .pendingUnknown: "pending changes unknown"
            case .pendingWrites(let n): "pending writes \(n)"
            case .transferInFlight(let n): "transfers in flight \(n)"
            case .heldDelete(let n): "held deletes \(n)"
            }
        }
    }

    public enum Decision: Sendable, Equatable {
        case clear
        case wait([Reason])
        public var isClear: Bool { self == .clear }
        /// One public log line (counts only, no names).
        public var line: String {
            switch self {
            case .clear: "update gate: clear"
            case .wait(let r): "update gate: wait (" + r.map(\.description).joined(separator: ", ") + ")"
            }
        }
    }

    public static let staleAfter: TimeInterval = StatusSnapshot.staleAfter

    /// Clear only when no domain has pending writes, a transfer in flight, or a held delete. Counts are
    /// summed over all configured domains, including ones whose status is unknown.
    public static func decide(_ domains: [Domain], now: Date = Date()) -> Decision {
        let pending = domains.reduce(0) { $0 + max(0, $1.pendingWrites) }
        let active = domains.filter { now.timeIntervalSince($0.updated) <= staleAfter }.reduce(0) { $0 + max(0, $1.activeTransfers) }
        let held = domains.reduce(0) { $0 + max(0, $1.heldDeletes) }
        var reasons: [Reason] = []
        if domains.contains(where: \.pendingUnknown) { reasons.append(.pendingUnknown) }
        if pending > 0 { reasons.append(.pendingWrites(pending)) }
        if active > 0 { reasons.append(.transferInFlight(active)) }
        if held > 0 { reasons.append(.heldDelete(held)) }
        return reasons.isEmpty ? .clear : .wait(reasons)
    }
}

/// A failed enumeration invalidates the display, not the last known safety count.
public struct PendingObservation: Sendable {
    public private(set) var current: PendingSummary?
    public private(set) var safetyCount: Int?
    public init() {}

    public mutating func record(_ summary: PendingSummary?) {
        current = summary
        if let summary { safetyCount = summary.total }
        else if safetyCount == 0 { safetyCount = nil }
    }

    public func domain(_ id: String, status: StatusSnapshot?) -> UpdateGate.Domain {
        var domain = UpdateGate.Domain(status ?? StatusSnapshot(accountID: id, state: .error), systemPending: safetyCount)
        domain.pendingUnknown = current == nil || status == nil
        return domain
    }
}

/// Which feed a Mac follows. The build's Info value (`SeafileUpdateChannel`, from the xcconfig) is the
/// default; a per-Mac user default of the same name overrides it, so the one signed build promoted from
/// beta to stable stays on whatever channel each Mac was put on.
public enum UpdateChannel: String, Sendable, Equatable, CaseIterable {
    case beta, stable

    public static let key = "SeafileUpdateChannel"

    /// The override if it names a channel, else the build's value, else stable.
    public static func resolve(info: Any?, override: Any?) -> UpdateChannel {
        func parse(_ v: Any?) -> UpdateChannel? {
            (v as? String).flatMap { UpdateChannel(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }
        }
        return parse(override) ?? parse(info) ?? .stable
    }

    /// The channel to save in the app's own defaults, or nil to leave them alone. `defaults write` from
    /// Terminal can't reach the sandboxed app's container, and a launch argument
    /// (`-SeafileUpdateChannel beta`) lasts only that launch: after Sparkle's relaunch the Mac was back on
    /// stable. So a launch argument naming a channel is saved, and a later update keeps it.
    public static func toPersist(argument: Any?, stored: Any?) -> UpdateChannel? {
        guard let a = (argument as? String).flatMap({ UpdateChannel(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }) else { return nil }
        return (stored as? String) == a.rawValue ? nil : a
    }
}

/// When a downloaded update installs.
public enum UpdatePolicy {
    /// 02:00 up to (not including) 06:00, local time.
    public static let quietStartHour = 2
    public static let quietEndHour = 6

    /// Whether `date` falls in the quiet window in `calendar`'s time zone (the Mac's local time).
    public static func inQuietWindow(_ date: Date, calendar: Calendar = .current) -> Bool {
        let h = calendar.component(.hour, from: date)
        return h >= quietStartHour && h < quietEndHour
    }

    /// Beta installs as soon as the gate is clear; stable only in the quiet window with the gate clear.
    /// (Sparkle also installs a downloaded update when the app quits; that path is Sparkle's, not ours.)
    public static func installNow(channel: UpdateChannel, gate: UpdateGate.Decision, now: Date = Date(),
                                  calendar: Calendar = .current) -> Bool {
        guard gate.isClear else { return false }
        switch channel {
        case .beta: return true
        case .stable: return inQuietWindow(now, calendar: calendar)
        }
    }

    /// The next start of the quiet window strictly after `date` (for the log line "installs at …").
    public static func nextQuietStart(after date: Date, calendar: Calendar = .current) -> Date {
        let start = DateComponents(hour: quietStartHour, minute: 0, second: 0)
        return calendar.nextDate(after: date, matching: start, matchingPolicy: .nextTime) ?? date.addingTimeInterval(86_400)
    }
}

/// "updated from <old build> to <new build>", once, at the first launch of a new build.
public enum UpdateRecord {
    public static let key = "lastLaunchedBuild"

    /// The line to log, or nil when the build is the same as last time or there was no last time.
    public static func launched(previous: String?, current: BuildInfo) -> String? {
        guard let previous, !previous.isEmpty, previous != current.build else { return nil }
        return "updated from \(previous) to \(current.build) (\(current.commit))"
    }
}

/// Whether a build was given a real feed and key. The public repo's xcconfig has placeholders (a
/// `.invalid` host, an empty key); the real values go in the gitignored local xcconfig. A build without
/// them never starts the updater: Sparkle would otherwise fail to start, or check a feed that can't exist.
public enum UpdateFeed {
    /// The URL when it is https, has a host, was substituted, and the host is not a placeholder.
    public static func url(_ value: Any?) -> URL? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty, !s.contains("$("),
              let u = URL(string: s), u.scheme?.lowercased() == "https", let host = u.host?.lowercased(), !host.isEmpty,
              !host.hasSuffix(".invalid"), !host.hasSuffix(".example"), host != "example.com" else { return nil }
        return u
    }

    /// An EdDSA public key as `generate_keys` prints it: base64 of 32 bytes.
    public static func publicKeyConfigured(_ value: Any?) -> Bool {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespaces), let d = Data(base64Encoded: s) else { return false }
        return d.count == 32
    }

    /// The feed this Mac checks: the build's stable feed (`SUFeedURL`), or its beta feed on beta. nil:
    /// updates are off for this build.
    public static func feed(channel: UpdateChannel, stable: Any?, beta: Any?, publicKey: Any?) -> URL? {
        guard publicKeyConfigured(publicKey), let s = url(stable) else { return nil }
        switch channel {
        case .stable: return s
        case .beta: return url(beta) ?? s
        }
    }
}
