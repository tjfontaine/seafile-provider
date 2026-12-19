import Foundation

/// What a registered File Provider domain was made with (finding 82). A domain keeps the properties it
/// was added with; when this client changes one (finding 75 turned trash syncing off), domains made by an
/// older build go on with the old ones, and items an older build left half-fetched (finding 78) keep
/// failing. The app records the format per account and brings older domains up to date once, at launch.
public enum DomainFormat {
    /// 1: before finding 75 (trash syncing on). 2: no trash syncing; re-imported once (findings 75, 78, 82).
    /// 3: trash syncing on again, backed by the library trash (finding 151); re-added and re-imported once.
    /// 4: every item re-reported once with its current capabilities (finding 161: items the system had
    /// from before format 3 lacked allowsTrashing, so Finder offered "deleted immediately").
    /// 5: the same rescan, plus a signal for the trash container (finding 180: after 176 changed the
    /// container's capabilities, existing domains' `.Trash` stayed read-only and the system never asked
    /// for the container again). Non-destructive: nothing removed or re-added, safe with work pending.
    public static let current = 5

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

    /// `stored`: the recorded format (nil: none, which for a domain that exists means one made before this
    /// check, format 1). `escalated`: removeAndAdd was already done. `registeredSyncsTrash`: what the
    /// registered domain reports (nil: unknown). `pending`: items not on the server yet, the system's
    /// pending set plus our journal's open and failed writes (nil: unknown).
    ///
    /// A whole-domain re-import, or a remove and add, runs only when nothing is pending (finding 85: the
    /// re-import dropped a local item whose create had failed). After the steps the caller records
    /// `current` unless `deferred` (and `escalated` after removeAndAdd); a domain not registered gets the
    /// current properties when it is added, so it only needs the record.
    public static func plan(registered: Bool, stored: Int?, escalated: Bool, registeredSyncsTrash: Bool?, pending: Int?) -> Plan {
        guard registered else { return Plan([]) }
        let safe = pending == 0
        let s = stored ?? 1
        if s < 3 { return safe ? Plan([.reAdd, .reimport, .rescan, .signalTrash]) : Plan([.reAdd], deferred: true) }
        let rescan: [Step] = s < current ? [.rescan, .signalTrash] : []
        if let t = registeredSyncsTrash, t != ProviderContainers.syncsTrash, !escalated {
            // a removed and added domain enumerates everything afresh anyway; a deferred plan never
            // rescans, so waiting launches don't repeat it
            return safe ? Plan([.removeAndAdd]) : Plan([], deferred: true)
        }
        return Plan(rescan)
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
