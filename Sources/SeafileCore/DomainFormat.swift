import Foundation

/// What a registered File Provider domain was made with (finding 82). A domain keeps the properties it
/// was added with; when this client changes one (finding 75 turned trash syncing off), domains made by an
/// older build go on with the old ones, and items an older build left half-fetched (finding 78) keep
/// failing. The app records the format per account and brings older domains up to date once, at launch.
public enum DomainFormat {
    /// The stored format from user defaults: a number when the app wrote it, a string when it came from a
    /// launch argument (`-domainFormat.<id> 5`), nil when absent or not a whole number (finding 126 nit).
    public static func storedVersion(_ value: Any?) -> Int? {
        switch value {
        case let n as Int: return n
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// 1: before finding 75 (trash syncing on). 2: no trash syncing; re-imported once (findings 75, 78, 82).
    /// 3: trash syncing on again, backed by the library trash (finding 151); re-added and re-imported once.
    /// 4: every item re-reported once with its current capabilities (finding 161: items the system had
    /// from before format 3 lacked allowsTrashing, so Finder offered "deleted immediately").
    /// 5: the same rescan, plus a signal for the trash container (finding 180: after 176 changed the
    /// container's capabilities, existing domains' `.Trash` stayed read-only and the system never asked
    /// for the container again). Non-destructive: nothing removed or re-added, safe with work pending.
    /// 6: every older domain is registered again once, under its own identifier and name (finding 181:
    /// only a freshly added domain picked up the trash container, with a writable .Trash; existing ones
    /// stayed read-only after format 5's signal). Waits while anything is not on the server yet.
    public static let current = 6

    /// The app's per-account record (its own defaults).
    public static func key(_ accountID: String) -> String { "domainFormat.\(accountID)" }
    /// Per format: a domain reset for format 2 may be reset once more for format 3 (finding 151).
    public static func escalatedKey(_ accountID: String) -> String { "domainFormat.\(accountID).reset.\(current)" }

    public enum Step: String, Sendable, Equatable {
        /// `NSFileProviderManager.add` again with the current properties, in place: the domain stays on,
        /// nothing local is removed.
        case reAdd
        /// `reimportItems(below: .rootContainer)`: the system re-matches every item (createItem with
        /// mayAlreadyExist), which clears what an older build left inconsistent.
        case reimport
        /// Remove (keeping edits not yet uploaded) and add again: only when re-adding did not take, once,
        /// because a re-added domain starts turned off and the person has to turn it back on.
        case removeAndAdd
        /// A new change-log epoch: every anchor expires and the system enumerates the working set again,
        /// so every item's capabilities are read afresh. Nothing local is removed; safe with work pending.
        case rescan
        /// `signalEnumerator(for: .trashContainer)`: tells the system the trash container changed, so it
        /// enumerates it again (finding 180). Nothing local is removed; safe with work pending.
        case signalTrash
    }

    /// What to do for one account at launch, and whether the upgrade is complete once the steps ran.
    public struct Plan: Sendable, Equatable {
        public var steps: [Step]
        /// The re-import is needed but waits: something is not on the server yet (finding 85). The format
        /// is not recorded, so the next launch tries again.
        public var deferred: Bool
        public init(_ steps: [Step], deferred: Bool = false) { self.steps = steps; self.deferred = deferred }
    }

    /// What may not be on the server yet, for the re-registration's deferral (finding 197): open writes,
    /// and failed ones (their content is still only here). Kept-both notes, refused deletes, encrypted
    /// libraries and sign-in rows are not: counting them deferred the upgrade for good.
    public static func unsynced(pendingUploads: Int, needsALook: [NeedsALookItem]) -> Int {
        // refused-here items (252) are only on this Mac too
        pendingUploads + needsALook.filter { $0.kind == .uploadFailed || $0.kind == .readOnlyEdit || $0.kind == .refusedHere || $0.kind == .stuckFolder }.count
    }

    /// `stored`: the recorded format (nil: none, which for a domain that exists means one made before this
    /// check, format 1). `escalated`: removeAndAdd was already done. `registeredSyncsTrash`: what the
    /// registered domain reports (nil: unknown). `pending`: items not on the server yet, the system's
    /// pending set plus our journal's open and failed writes (nil: unknown).
    ///
    /// A whole-domain re-import, or a remove and add, runs only when nothing is pending (finding 85: the
    /// re-import dropped a local item whose create had failed). After the steps the caller records
    /// `current` unless `deferred` (and `escalated` after removeAndAdd); a domain not registered gets the
    /// current properties when it is added, so it only needs the record.
    ///
    /// Format 6 (finding 181): an older domain is removed (edits not yet uploaded kept) and added again,
    /// once, then re-imported and its trash container signalled. Only when nothing is pending; otherwise
    /// nothing runs and the next launch asks again. After the remove and add (`escalated`), a later launch
    /// only finishes the steps after it, never removes again.
    public static func plan(registered: Bool, stored: Int?, escalated: Bool, registeredSyncsTrash: Bool?, pending: Int?) -> Plan {
        guard registered else { return Plan([]) }
        let safe = pending == 0
        let s = stored ?? 1
        let stale = s < current || registeredSyncsTrash.map { $0 != ProviderContainers.syncsTrash } == true
        guard stale else { return Plan([]) }
        if escalated { return safe ? Plan([.reimport, .signalTrash]) : Plan([.signalTrash], deferred: true) }
        return safe ? Plan([.removeAndAdd, .reimport, .signalTrash]) : Plan([], deferred: true)
    }

    /// The identifier and name a domain is registered again under (finding 181): the registered domain's
    /// own, never one derived from today's naming rules, so its folder in ~/Library/CloudStorage keeps its
    /// path. The account's stored name only when the registered one is unknown or empty.
    public static func reRegistration(registeredID: String, registeredName: String?, account: AccountConfig) -> (id: String, name: String) {
        let n = registeredName.flatMap { $0.isEmpty ? nil : $0 } ?? account.displayName
        return (registeredID, n)
    }
}

/// createItem with `mayAlreadyExist` and no contents (Apple: a re-import that "finds a local copy without
/// any content"; nil as the created item makes the system delete its local copy).
public enum ReimportMatch {
    public enum Answer: Sendable, Equatable {
        case existing(ItemID)
        /// The item was ours (our identifier) and the server no longer has it: the system may drop it.
        case drop
        /// Never on the server (the system's own identifier, a create that failed): keep it and let the
        /// system retry, never nil (finding 85).
        case keep
    }

    /// Identifiers we hand out (`i:` items, `lib:` libraries); anything else was made by the system.
    public static func isOurs(_ identifier: String) -> Bool { identifier.hasPrefix("i:") || identifier.hasPrefix("lib:") }

    public static func noContent(match: ProviderItem?, template: String) -> Answer {
        if let match { return .existing(match.id) }
        return isOurs(template) ? .drop : .keep
    }
}

/// What a domain removal kept, during the format 6 re-registration (finding 184: every remove returned a
/// folder although nothing was pending; Apple's documentation of `remove(_:mode:)` doesn't describe the
/// returned URL). A folder holding no files (only folders, or `.DS_Store`) is removed; anything holding
/// a file, or that can't be read, is left where it is and shown. User data is never deleted.
public enum PreservedOnUpgrade: Equatable, Sendable {
    case none                   // no URL returned
    case missing(URL)           // a URL, but nothing there
    case emptyRemoved(URL)      // held no files: removed
    case kept(URL, files: Int)  // holds files: left alone, shown to the person
    case unreadable(URL)        // couldn't be looked through (e.g. privacy settings): left alone

    /// `afterScan`: test seam, runs between the look through and the removal (finding 237).
    public static func handle(_ url: URL?, fileManager: FileManager = .default, afterScan: (() -> Void)? = nil) -> PreservedOnUpgrade {
        guard let url else { return .none }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return .missing(url) }
        guard isDir.boolValue else { return .kept(url, files: 1) }
        var failed = false
        guard let e = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [],
                                             errorHandler: { _, _ in failed = true; return false }) else { return .unreadable(url) }
        var files = 0
        var dirs: [URL] = [], junk: [URL] = []
        for case let u as URL in e {
            if u.lastPathComponent == ".DS_Store" { junk.append(u); continue }
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { dirs.append(u) } else { files += 1 }
        }
        if failed { return .unreadable(url) }
        if files > 0 { return .kept(url, files: files) }
        afterScan?()
        // Never a recursive remove (finding 237): something saved into it after the look through would go
        // with it. Only the .DS_Store files seen, then each folder, deepest first, and only while empty
        // (rmdir refuses one that is not).
        for j in junk { _ = unlink(j.path) }
        for d in (dirs + [url]).sorted(by: { $0.path.count > $1.path.count }) where rmdir(d.path) != 0 {
            return errno == ENOTEMPTY || errno == EEXIST ? .kept(url, files: 1) : .unreadable(url)
        }
        return .emptyRemoved(url)
    }

    /// The public part of the log line: what happened, the folder's name and its parent's (domain folder
    /// names on the person's own Mac); the full path is logged privately by the caller.
    public var logLine: String {
        func names(_ u: URL) -> String { "name=\(u.lastPathComponent) in=\(u.deletingLastPathComponent().lastPathComponent)" }
        switch self {
        case .none: return "preserved=none"
        case .missing(let u): return "preserved=missing \(names(u))"
        case .emptyRemoved(let u): return "preserved=empty-removed \(names(u))"
        case .kept(let u, let n): return "preserved=kept files=\(n) \(names(u))"
        case .unreadable(let u): return "preserved=unreadable \(names(u))"
        }
    }

    /// What the menu shows for a folder left alone.
    public func problem(account: String) -> AppProblem? {
        switch self {
        case .kept(let u, _), .unreadable(let u):
            return AppProblem("While Seafile updated \(account), macOS kept some files from it in \(u.lastPathComponent). They weren't uploaded. Look through them and move back any you need.",
                              action: .reveal(u), button: "Show in Finder")
        default: return nil
        }
    }
}
