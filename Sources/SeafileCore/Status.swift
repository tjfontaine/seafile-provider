import Foundation

/// Something the person should look at, shown in the app's "Needs a look" list.
public struct NeedsALookItem: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case keptBoth            // edited here and on the server: both kept, the copy is ours
        case deleteRefused       // we didn't delete because the server copy changed
        case uploadFailed        // a write keeps failing (reason in `detail`)
        case encryptedLibrary    // never synced; open in the browser instead
        case readOnlyEdit        // edited inside a read-only library
        case signInNeeded
        case caseTwin            // two names differ only in case; this Mac shows one under another name
    }
    /// `dismiss` is kept for old status files; the list offers `markResolved` (a notice only) and
    /// `dontUpload` (stops the change, confirmed first) instead (finding 123).
    public enum Action: String, Codable, Sendable { case openInBrowser, revealInFinder, retry, dismiss, signIn, markResolved, dontUpload }

    public var id: String
    public var kind: Kind
    public var library: String
    public var path: String
    public var copyPath: String?
    public var itemID: String?
    public var detail: String?
    public var date: Date

    public init(id: String, kind: Kind, library: String, path: String, copyPath: String? = nil, itemID: String? = nil,
                detail: String? = nil, date: Date) {
        self.id = id; self.kind = kind; self.library = library; self.path = path; self.copyPath = copyPath
        self.itemID = itemID; self.detail = detail; self.date = date
    }

    public var actions: [Action] {
        switch kind {
        case .keptBoth: [.revealInFinder, .openInBrowser, .markResolved]
        case .deleteRefused: [.revealInFinder, .markResolved]
        case .uploadFailed: [.retry, .revealInFinder, .dontUpload]
        case .encryptedLibrary: [.openInBrowser, .markResolved]
        case .readOnlyEdit: [.revealInFinder, .dontUpload]
        case .signInNeeded: [.signIn]
        case .caseTwin: [.openInBrowser, .markResolved]
        }
    }

    /// The "Sign in again" entry (one per account).
    public static func signIn(date: Date = Date()) -> NeedsALookItem {
        NeedsALookItem(id: "signin", kind: .signInNeeded, library: "", path: "/", date: date)
    }

    public var headline: String {
        let name = (path as NSString).lastPathComponent
        switch kind {
        // whole sentences (finding 122)
        case .keptBoth: return "“\(name)” was changed on this Mac and on the server, so both versions were kept."
        case .deleteRefused: return "“\(name)” wasn't deleted because someone changed it on the server."
        case .uploadFailed: return "“\(name)” can't be uploaded yet."
        case .encryptedLibrary: return "“\(library)” is encrypted. Open it on the website to use it."
        case .readOnlyEdit: return "“\(library)” is read-only, so your change to “\(name)” stays on this Mac only."
        case .signInNeeded: return "Sign in again to keep your files up to date."
        case .caseTwin: return "“\(name)” has a neighbour whose name differs only in upper and lower case, so this Mac can’t rename it. Rename one of them in the web interface."
        }
    }
}

/// What the extension tells the app (via a file in the shared container) and the menu bar shows.
public struct StatusSnapshot: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case upToDate, syncing, offline, signedOut, paused, error }
    public var accountID: String
    public var state: State
    public var pendingUploads: Int
    public var activeTransfers: Int
    public var lastSync: Date?
    public var endpoint: String?
    public var path: PathReport?
    public var pushConnected: Bool
    public var needsALook: [NeedsALookItem]
    public var message: String?
    public var updated: Date

    public init(accountID: String, state: State, pendingUploads: Int = 0, activeTransfers: Int = 0, lastSync: Date? = nil,
                endpoint: String? = nil, path: PathReport? = nil, pushConnected: Bool = false, needsALook: [NeedsALookItem] = [],
                message: String? = nil, updated: Date = Date()) {
        self.accountID = accountID; self.state = state; self.pendingUploads = pendingUploads; self.activeTransfers = activeTransfers
        self.lastSync = lastSync; self.endpoint = endpoint; self.path = path; self.pushConnected = pushConnected
        self.needsALook = needsALook; self.message = message; self.updated = updated
    }

    /// One line for the menu bar, in plain words (finding 106): no route jargon ("direct", "connected");
    /// only the alternate address is mentioned, and the route stays in Diagnostics and the tooltip.
    public func line(now: Date = Date()) -> String {
        var s: String
        switch state {
        case .upToDate: s = "Up to date"
        case .syncing: s = activeTransfers > 0 ? "Syncing \(Wording.count(activeTransfers, "item"))" : "Syncing"
        case .offline: s = "Can't reach the server" // the Mac may be online while the server is down (finding 137)
        case .signedOut: return "Signed out"
        case .paused: s = "Paused"
        case .error: s = message ?? "Can't sync right now"
        }
        if pendingUploads > 0 && state != .syncing { s += ", \(Wording.count(pendingUploads, "item")) waiting to upload" }
        if state == .offline, let l = lastSync { s += ". Last synced " + RelativeTime.ago(l, now: now) + "." }
        else if let p = path, state != .offline, p.route == .alternate { s += " · Using your other address" }
        return s
    }

    static func ago(_ d: Date, now: Date) -> String { RelativeTime.ago(d, now: now) }
}

/// The status file in the shared container: written atomically by the extension, read by the app.
public struct StatusFile: Sendable {
    public let url: URL
    public init(directory: URL, accountID: String) { url = directory.appendingPathComponent("status-\(AccountID.pathComponent(accountID)).json") }

    public func write(_ s: StatusSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(s).write(to: url, options: .atomic)
    }

    public func read() -> StatusSnapshot? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(StatusSnapshot.self, from: d)
    }
}

extension SyncEngine {
    /// Builds the Needs-a-look list from open conflicts, failed writes and libraries we can't sync.
    public func needsALook() async throws -> [NeedsALookItem] {
        var out: [NeedsALookItem] = []
        let libs = libraries
        for c in try await store.openConflicts() {
            let kind: NeedsALookItem.Kind
            switch c.reason {
            case .editedOnBoth, .nameTaken, .savedElsewhere: kind = .keptBoth
            case .deletedOnServerWhileEdited: kind = .keptBoth
            case .uploadRejected: kind = .uploadFailed
            case .caseTwin: kind = .caseTwin
            }
            out.append(NeedsALookItem(id: "c\(c.rowID ?? 0)", kind: kind, library: libs[c.repo]?.name ?? c.repo.value, path: c.path,
                                      copyPath: c.copyPath, itemID: c.itemID.raw,
                                      detail: c.reason == .savedElsewhere ? NeedsALookItem.theirsTag : nil, date: c.created))
        }
        for e in try await store.journal(states: [.failed]) {
            out.append(NeedsALookItem(id: "j\(e.opID)", kind: libs[e.repo]?.isReadOnly == true ? .readOnlyEdit : .uploadFailed,
                                      library: libs[e.repo]?.name ?? e.repo.value, path: e.path, copyPath: nil, itemID: e.itemID.raw,
                                      detail: e.lastError, date: e.updated))
        }
        for l in libs.values where l.encrypted {
            out.append(NeedsALookItem(id: "enc\(l.id.value)", kind: .encryptedLibrary, library: l.name, path: "/", copyPath: nil,
                                      itemID: ItemID.library(l.id).raw, detail: nil, date: Date(timeIntervalSince1970: 0)))
        }
        return out.sorted { $0.date > $1.date }
    }

    /// `signedOut`: the extension's AuthGate is closed; the state is then always signedOut, never "Up to
    /// date" (finding 91), and "Sign in again" leads the Needs-a-look list.
    public func statusSnapshot(accountID: String, online: Bool, pushConnected: Bool, path: PathReport?, lastSync: Date?, active: Int,
                               signedOut: Bool = false) async -> StatusSnapshot {
        let pending = (try? await store.journal(states: [.pending, .sent]).count) ?? 0
        var look = (try? await needsALook()) ?? []
        if signedOut { look.insert(NeedsALookItem.signIn(), at: 0) }
        let state = StatusSnapshot.State.derive(signedOut: signedOut, online: online, pending: pending, active: active)
        return StatusSnapshot(accountID: accountID, state: state, pendingUploads: pending, activeTransfers: active, lastSync: lastSync,
                              endpoint: await client.endpoints.current?.host, path: path, pushConnected: pushConnected, needsALook: look)
    }

    /// Dismisses a Needs-a-look entry (conflict rows are resolved; failed writes are cancelled).
    public func dismiss(_ item: NeedsALookItem) async throws {
        if item.id.hasPrefix("c"), let row = Int64(item.id.dropFirst()) { try await store.resolveConflict(rowID: row); await conflictsChanged() }
        if item.id.hasPrefix("j"), var e = try await store.journalEntry(String(item.id.dropFirst())) {
            e.state = .cancelled; e.updated = Date()
            // through closed(): the item's dirty mark is derived from what is still open, in the same
            // transaction as the journal row (review finding 32)
            try await closed(e, removeStaged: false)
        }
    }

    /// Retries a failed write.
    public func retry(_ item: NeedsALookItem) async throws {
        guard item.id.hasPrefix("j") else { return }
        try await retryEntry(String(item.id.dropFirst()))
    }
}


/// Coalesces bursts of "something changed" into one call: the first signal starts a `delay` timer,
/// signals during it ride along, and `fire` runs once when it ends. Every write and every synced
/// library signalled the working set on its own before (review finding 45).
public actor SignalDebouncer {
    let delay: Duration
    let fire: @Sendable () async -> Void
    private var pending = false
    /// While the system re-imports the domain (createItem with mayAlreadyExist, until importDidFinish),
    /// signals are held and fire once at the end (finding 96). A hold ends by itself after `maxHold`.
    private var heldUntil: ContinuousClock.Instant?
    private var missed = false
    public static let maxHold: Duration = .seconds(300)

    public init(delay: Duration = .milliseconds(500), fire: @escaping @Sendable () async -> Void) {
        self.delay = delay; self.fire = fire
    }

    public func signal() {
        if let until = heldUntil {
            if ContinuousClock.now < until { missed = true; return }
            heldUntil = nil
        }
        guard !pending else { return }
        pending = true
        Task {
            try? await Task.sleep(for: delay)
            await self.flush()
        }
    }

    private func flush() async {
        pending = false
        await fire()
    }

    public var isHeld: Bool { heldUntil.map { ContinuousClock.now < $0 } ?? false }

    /// Holds signals (each call extends the hold to `for` from now).
    public func hold(for d: Duration = SignalDebouncer.maxHold) { heldUntil = .now + d }

    /// Ends the hold; one signal fires if any came in during it.
    public func release() {
        heldUntil = nil
        if missed { missed = false; signal() }
    }

    /// Signals from synchronous code.
    public nonisolated func poke() { Task { await self.signal() } }
}

/// The last sync shown before this run of the extension has synced (finding 169b: accounts that hadn't
/// synced since the status file gained the field never showed "Last synced"). The status file's time
/// wins; else the newest write to the account's state database (every sync ends in one), never a time
/// in the future.
public enum LastSyncSeed {
    public static func seed(status: Date?, stateFiles: [URL], now: Date = Date()) -> Date? {
        if let status { return status }
        let dates = stateFiles.compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
        return dates.filter { $0 <= now }.max()
    }

    public static func stateFiles(in directory: URL) -> [URL] {
        ["state.db", "state.db-wal"].map { directory.appendingPathComponent($0) }
    }
}
