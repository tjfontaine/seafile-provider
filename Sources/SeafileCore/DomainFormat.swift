import Foundation

/// What a registered File Provider domain was made with (finding 82). A domain keeps the properties it
/// was added with; when this client changes one (finding 75 turned trash syncing off), domains made by an
/// older build go on with the old ones, and items an older build left half-fetched (finding 78) keep
/// failing. The app records the format per account and brings older domains up to date once, at launch.
public enum DomainFormat {
    /// 1: before finding 75 (trash syncing on). 2: no trash syncing; re-imported once (findings 75, 78, 82).
    public static let current = 2

    /// The app's per-account record (its own defaults).
    public static func key(_ accountID: String) -> String { "domainFormat.\(accountID)" }
    public static func escalatedKey(_ accountID: String) -> String { "domainFormat.\(accountID).reset" }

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
    }

    /// What to do for one account at launch. `stored`: the recorded format (nil: none, which for a domain
    /// that exists means one made before this check, format 1). `escalated`: removeAndAdd was already done.
    /// `registeredSyncsTrash`: what the registered domain reports (nil: unknown). After the steps the caller
    /// records `current` (and `escalated` after removeAndAdd); a domain not registered gets the current
    /// properties when it is added, so it only needs the record.
    public static func plan(registered: Bool, stored: Int?, escalated: Bool, registeredSyncsTrash: Bool?) -> [Step] {
        guard registered else { return [] }
        if (stored ?? 1) < current { return [.reAdd, .reimport] }
        if let t = registeredSyncsTrash, t != ProviderContainers.syncsTrash, !escalated { return [.removeAndAdd] }
        return []
    }
}
