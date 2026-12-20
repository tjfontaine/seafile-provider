import Foundation

/// How serious a state looks: the panel colours its icon from this, never from the state itself.
public enum StatusTint: String, Sendable { case ok, active, attention, quiet }

extension MenuBarState {
    /// The panel's icon: the menu bar badge, except "up to date" has no badge there and a check here.
    public var panelSymbol: String { badgeSymbol ?? "checkmark.circle.fill" }

    public var tint: StatusTint {
        switch self {
        case .upToDate: .ok
        case .syncing: .active
        case .needsALook, .cantSync, .signedOut: .attention
        case .offline, .notSetUp: .quiet
        }
    }
}

/// The one mapping from state to icon and words, tested, so every window says the same thing.
public enum StatusPresentation {
    public static func accountState(_ s: StatusSnapshot?, signedOut: Bool) -> MenuBarState {
        MenuBarState.derive(accounts: 1, signedOut: signedOut ? 1 : 0, needsALook: 0, states: [s?.state])
    }

    /// An account row's symbol: a check only when synced. Signed out wins; no status yet and paused are quiet.
    public static func rowSymbol(_ s: StatusSnapshot?, signedOut: Bool) -> String {
        if signedOut { return accountState(s, signedOut: true).panelSymbol }
        guard let s else { return "clock" }
        return s.state == .paused ? "pause.circle.fill" : accountState(s, signedOut: false).panelSymbol
    }

    public static func rowTint(_ s: StatusSnapshot?, signedOut: Bool) -> StatusTint {
        if signedOut { return accountState(s, signedOut: true).tint }
        guard let s, s.state != .paused else { return .quiet }
        return accountState(s, signedOut: false).tint
    }

    /// The panel header's override when `MenuBarState` says up to date but an account isn't: one with no
    /// status yet reads "Starting…", all paused read "Paused". nil keeps the state's own symbol and title.
    public static func header(_ state: MenuBarState, statuses: [String: StatusSnapshot],
                              accountIDs: [String]) -> (symbol: String, tint: StatusTint, title: String)? {
        guard state == .upToDate, !accountIDs.isEmpty else { return nil }
        if accountIDs.contains(where: { statuses[$0] == nil }) { return ("clock", .quiet, "Starting…") }
        if accountIDs.allSatisfy({ statuses[$0]?.state == .paused }) { return ("pause.circle.fill", .quiet, "Paused") }
        return nil
    }

    /// One short line for an account. The snapshot's `message` is for the tooltip, not this line.
    public static func shortLine(_ s: StatusSnapshot?, signedOut: Bool) -> String {
        if signedOut { return "Signed out" }
        guard let s else { return "Starting…" }
        return switch s.state {
        case .upToDate:
            s.pendingUploads > 0 ? "\(Wording.count(s.pendingUploads, "item")) waiting to upload" : "Up to date"
        case .syncing:
            syncingLine(max(s.activeTransfers, s.pendingUploads))
        case .offline: "Can't reach the server"
        case .paused: "Paused"
        case .error: "Can't sync right now"
        case .signedOut: "Signed out"
        }
    }

    /// The panel header's second line: what is syncing, else when everything last finished; nil otherwise.
    public static func headerDetail(_ statuses: [StatusSnapshot], now: Date = Date()) -> String? {
        let syncing = statuses.filter { $0.state == .syncing }
        if !syncing.isEmpty {
            // with no count the header's title already says Syncing; don't say it twice
            let n = syncing.reduce(0) { $0 + max($1.activeTransfers, $1.pendingUploads) }
            return n > 0 ? syncingLine(n) : nil
        }
        guard !statuses.isEmpty, statuses.allSatisfy({ $0.state == .upToDate }),
              let latest = statuses.compactMap(\.lastSync).max() else { return nil }
        return "Last synced " + RelativeTime.ago(latest, now: now)
    }

    private static func syncingLine(_ n: Int) -> String { n > 0 ? "Syncing \(Wording.count(n, "item"))" : "Syncing" }

    public static func notice(_ step: OnboardingStep) -> (symbol: String, label: String) {
        switch step {
        case .enableInSettings: ("switch.2", "Turn on in System Settings")
        case .loginItem: ("person.badge.clock", "Allow in Login Items")
        case .addDomain: ("folder.badge.questionmark", "Not in Finder")
        case .firstListing: ("hourglass", "Waiting for the first sync")
        case .signIn: ("person.crop.circle.badge.exclamationmark", "Signed out")
        case .keychain: ("key", "Keychain problem")
        case .saveAccount: ("exclamationmark.triangle", "Couldn't save the account")
        }
    }

    public static func kindSymbol(_ k: NeedsALookItem.Kind) -> String {
        switch k {
        case .keptBoth: "doc.on.doc"
        case .deleteRefused: "trash.slash"
        case .uploadFailed: "exclamationmark.arrow.triangle.2.circlepath"
        case .encryptedLibrary: "lock.shield"
        case .readOnlyEdit: "pencil.slash"
        case .signInNeeded: "person.crop.circle.badge.exclamationmark"
        case .caseTwin: "textformat"
        case .refusedHere: "nosign"
        case .stuckFolder: "folder.badge.questionmark"
        case .leftover: "folder.badge.plus"
        case .deleteHeld: "hand.raised"
        }
    }

    /// Encrypted first, then read-only, then the type.
    public static func librarySymbol(_ l: Library) -> String {
        if l.encrypted { return "lock.shield" }
        if l.isReadOnly { return "lock" }
        switch l.type {
        case "srepo": return "person.2"
        case "grepo": return "person.3"
        default: return "folder"
        }
    }

    /// The library's kind in words. Encrypted comes first and keeps what else is true: "Encrypted,
    /// read-only", "Encrypted, shared with you".
    public static func libraryKind(_ l: Library) -> String {
        let kind: String? = if l.isReadOnly { "read-only" } else {
            switch l.type {
            case "srepo": "shared with you"
            case "grepo": "group library"
            default: nil // your own library: "Encrypted" alone, "Your library" otherwise
            }
        }
        if l.encrypted { return kind.map { "Encrypted, \($0)" } ?? "Encrypted" }
        guard let kind else { return "Your library" }
        return kind.prefix(1).uppercased() + kind.dropFirst()
    }

    /// A Needs a Look row's bold title: the file's name, or for an account- or library-level item (path "/")
    /// the account or library.
    public static func lookTitle(_ item: NeedsALookItem, accountName: String) -> String {
        item.path != "/" ? item.fileName : (item.kind == .signInNeeded ? accountName : item.library)
    }

    /// The line under the title: the library and the parent folder ("My Library · /Drafts"), just the
    /// library for a file at its root. nil when it would only repeat the title (path "/" items).
    public static func lookLocation(_ item: NeedsALookItem, accountName: String) -> String? {
        let parent = item.path == "/" ? "/" : (item.path as NSString).deletingLastPathComponent
        let folder = parent.isEmpty || parent == "/" ? nil : parent
        let line = switch (item.library.isEmpty, folder) {
        case (false, let f?): "\(item.library) · \(f)"
        case (false, nil): item.library
        case (true, let f?): f
        case (true, nil): item.kind == .signInNeeded ? accountName : ""
        }
        return line.isEmpty || line == lookTitle(item, accountName: accountName) ? nil : line
    }

    /// The Needs a Look row's "⋯" menu, named with the row's title.
    public static func moreActions(_ title: String) -> String { "More Actions: \(title)" }
    /// The panel footer's "⋯" menu.
    public static let more = "More"

    /// Every symbol above, for the test that each exists on this macOS.
    public static var allSymbols: [String] {
        let kinds: [NeedsALookItem.Kind] = [.keptBoth, .deleteRefused, .uploadFailed, .encryptedLibrary, .readOnlyEdit, .signInNeeded,
                                            .caseTwin, .refusedHere, .stuckFolder, .leftover, .deleteHeld]
        let libs = ["folder", "person.2", "person.3", "lock", "lock.shield"]
        return MenuBarState.allCases.map(\.panelSymbol) + ["clock", "pause.circle.fill"] + OnboardingStep.allCases.map { notice($0).symbol } + kinds.map(kindSymbol) + libs
    }
}
