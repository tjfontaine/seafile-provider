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
        case refusedHere         // never sent: not allowed where it is, or a name this server can't store (252)
        case stuckFolder         // a folder an earlier build answered as a package; the system holds it (268)
        case leftover            // a second local item for a folder another item holds; kept on this Mac (269)
        case deleteHeld          // a delete of a filled folder through an id an empty create was given; held (269c)
        case lowDiskSpace        // downloads stopped: they would leave this Mac too little free space (DiskGuard)
    }
    /// `dismiss` is kept for old status files; the list offers `markResolved` (a notice only) and
    /// `dontUpload` (stops the change, confirmed first) instead (finding 123).
    public enum Action: String, Codable, Sendable { case openInBrowser, revealInFinder, retry, dismiss, signIn, markResolved, dontUpload, freeUpSpace }
    /// The one low-disk-space row per account.
    public static let lowDiskID = "disk"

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
        case .refusedHere: [.revealInFinder, .markResolved]
        case .stuckFolder: [.retry, .revealInFinder, .markResolved]
        case .leftover: [.revealInFinder, .markResolved]
        case .deleteHeld: [.openInBrowser, .markResolved]
        case .lowDiskSpace: [.freeUpSpace, .markResolved]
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
        case .lowDiskSpace:
            let n = (detail ?? "").split(separator: "|").compactMap { Int64($0) }
            let sizes = n.count == 3 ? " \(LowDiskSpace.gb(n[0])) is free and \(LowDiskSpace.gb(n[1])) more was asked for; Seafile keeps \(LowDiskSpace.gb(n[2])) free." : ""
            return "Downloads stopped: this Mac is low on space.\(sizes) Remove downloaded files you don't need (Free Up Space, or Remove Download in Finder), then open the files again."
        case .deleteHeld:
            return "“\(name)” wasn't deleted: the folder on the server has files, and the item deleted on this Mac may be an empty copy from an earlier version of this app. Check it on the website. Mark as Resolved if you do mean to delete it, then delete it again."
        case .leftover:
            return "A second “\(name)” on this Mac (named with a number, from an earlier version of this app) stays on this Mac only. The one on the server is the other. Check this copy is empty, then delete it in Finder: that doesn't touch the server."
        case .stuckFolder:
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            let copy = ext.isEmpty ? "\(stem) 2" : "\(stem) 2.\(ext)"
            return "“\(name)” didn't finish syncing: an earlier version of this app took it for a package. Its files may be in “\(copy)” beside it, on this Mac only. Choose Try Again to upload that copy, then move its files into “\(name)”."
        case .refusedHere:
            switch detail {
            case Refusal.Why.topLevel.rawValue:
                return "“\(name)” stays on this Mac: only libraries can be at the top level. Move it into a library."
            case Refusal.Why.fileNameRefused.rawValue: // the noun by kind (finding 265)
                return "“\(name)” keeps its old name on the server: this server doesn't accept emoji in file names yet. Rename it without them."
            default:
                return "“\(name)” stays on this Mac: this server doesn't accept emoji in folder names yet. Rename it without them."
            }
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
    /// For Diagnostics (finding 204): the write journal by state, the open and failed entries, and the
    /// engine's recent warnings. nil in files from older versions.
    public var journal: JournalSummary?
    /// Files downloading now (nil in older files, and when none).
    public var downloads: DownloadProgress?
    /// Downloads were stopped for disk space (DiskGuard); nil in older files.
    public var lowDiskSpace: Bool?
    /// Downloads refused since Pause began (PausedFetches); nil when none, and in older files.
    public var pausedRefusals: Int?
    /// Process ID of the extension that wrote this snapshot; nil in older files.
    public var pid: Int32?

    public init(accountID: String, state: State, pendingUploads: Int = 0, activeTransfers: Int = 0, lastSync: Date? = nil,
                endpoint: String? = nil, path: PathReport? = nil, pushConnected: Bool = false, needsALook: [NeedsALookItem] = [],
                message: String? = nil, updated: Date = Date(), journal: JournalSummary? = nil, downloads: DownloadProgress? = nil,
                lowDiskSpace: Bool? = nil, pausedRefusals: Int? = nil, pid: Int32? = nil) {
        self.accountID = accountID; self.state = state; self.pendingUploads = pendingUploads; self.activeTransfers = activeTransfers
        self.lastSync = lastSync; self.endpoint = endpoint; self.path = path; self.pushConnected = pushConnected
        self.needsALook = needsALook; self.message = message; self.updated = updated; self.journal = journal
        self.downloads = downloads; self.lowDiskSpace = lowDiskSpace; self.pausedRefusals = pausedRefusals; self.pid = pid
    }

    /// One line for the menu bar, in plain words (finding 106): no route jargon ("direct", "connected");
    /// only the alternate address is mentioned, and the route stays in Diagnostics and the tooltip.
    public func line(now: Date = Date()) -> String {
        var s: String
        switch state {
        case .upToDate: s = "Up to date"
        // what is waiting, not only what transfers this moment (261: "Syncing 1 item" for 30 files)
        case .syncing:
            let n = max(activeTransfers, pendingUploads)
            s = n > 0 ? "Syncing \(Wording.count(n, "item"))" : "Syncing"
        case .offline: s = "Can't reach the server" // the Mac may be online while the server is down (finding 137)
        case .signedOut: return "Signed out"
        case .paused: s = "Paused"
        case .error: s = message.flatMap { $0.isEmpty ? nil : $0 } ?? "Can't sync right now"
        }
        if pendingUploads > 0 && state != .syncing && state != .error { s += ", \(Wording.count(pendingUploads, "item")) waiting to upload" }
        if state == .offline, let l = lastSync { s += ". Last synced " + RelativeTime.ago(l, now: now) + "." }
        else if let p = path, state != .offline, p.route == .alternate { s += " · Using your other address" }
        // what is coming down, in bytes (the incident: 300 GB downloaded with nothing in the menu)
        if state != .paused, let d = downloads?.line { s += " · " + d }
        if lowDiskSpace == true { s += " · Downloads stopped: low on space" }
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
        // a failed write's own (journal) row says it; older versions also added an uploadRejected conflict
        // row for the same failure, shown twice and never resolved (finding 200)
        for c in try await store.openConflicts() where c.reason != .uploadRejected {
            let kind: NeedsALookItem.Kind
            switch c.reason {
            case .editedOnBoth, .nameTaken, .savedElsewhere: kind = .keptBoth
            case .deletedOnServerWhileEdited: kind = .keptBoth
            case .uploadRejected: kind = .uploadFailed
            case .caseTwin: kind = .caseTwin
            case .deleteRefused: kind = .deleteRefused
            }
            out.append(NeedsALookItem(id: "c\(c.rowID ?? 0)", kind: kind, library: libs[c.repo]?.name ?? c.repo.value, path: c.path,
                                      copyPath: c.copyPath, itemID: c.itemID.raw,
                                      detail: c.reason == .savedElsewhere ? NeedsALookItem.theirsTag : nil, date: c.created))
        }
        for e in try await store.journal(states: [.failed]) {
            out.append(NeedsALookItem(id: "j\(e.opID)", kind: libs[e.repo].map(isReadOnly) == true ? .readOnlyEdit : .uploadFailed,
                                      library: libs[e.repo]?.name ?? e.repo.value, path: e.path, copyPath: nil, itemID: e.itemID.raw,
                                      detail: e.failReason?.rawValue, date: e.updated)) // a category, never the server's text (201)
        }
        // what was refused before it was journaled, still on this Mac (finding 252)
        for r in await refusals() {
            out.append(NeedsALookItem(id: "r\(r.key)", kind: .refusedHere, library: r.library, path: r.path, copyPath: nil,
                                      itemID: r.itemID, detail: r.why.rawValue, date: r.date))
        }
        out += await stuckFolderRows() // 268
        out += await leftoverRows() // 269
        out += await heldDeleteRows() // 269c
        if let low = await lowDiskSpace() { out.append(low.row) } // DiskGuard
        // one row per encrypted library the person shows, until they mark it resolved (finding 199)
        for l in libs.values where l.encrypted && !hiddenLibraries.contains(l.id) {
            if (try? await store.meta(Self.encryptedNotedKey(l.id))) != nil { continue }
            out.append(NeedsALookItem(id: "enc\(l.id.value)", kind: .encryptedLibrary, library: l.name, path: "/", copyPath: nil,
                                      itemID: ItemID.library(l.id).raw, detail: nil, date: Date(timeIntervalSince1970: 0)))
        }
        return out.sorted { $0.date > $1.date }
    }

    /// `signedOut`: the extension's AuthGate is closed; the state is then always signedOut, never "Up to
    /// date" (finding 91), and "Sign in again" leads the Needs-a-look list.
    public func statusSnapshot(accountID: String, online: Bool, pushConnected: Bool, path: PathReport?, lastSync: Date?, active: Int,
                               signedOut: Bool = false, pid: Int32? = nil) async -> StatusSnapshot {
        let all = (try? await store.journal(states: [.pending, .sent, .failed, .cancelled, .conflict])) ?? []
        let open = all.filter { $0.state == .pending || $0.state == .sent }
        let pending = open.count
        var look = (try? await needsALook()) ?? []
        if signedOut { look.insert(NeedsALookItem.signIn(), at: 0) }
        var state = StatusSnapshot.State.derive(signedOut: signedOut, online: online, pending: pending, active: active)
        var message: String?
        // every waiting write has failed more than once and none is running: not "Syncing" (finding 201)
        if state == .syncing, active == 0, let m = Self.stuckMessage(open, running: executing) { state = .error; message = m }
        // nothing else waits and writes failed for good (quota, read-only...: their rows): "Can't upload",
        // not "Up to date", which the app showed as "Can't reach the server" (finding 263, VERIFY 135b)
        let failedForGood = all.filter { $0.state == .failed }
        if state == .upToDate, pending == 0, active == 0, !failedForGood.isEmpty, let m = Self.stuckMessage(failedForGood, running: executing) {
            state = .error; message = m
        }
        // nothing else waits and the only writes left were refused here: not "Up to date", and not the
        // system's "Syncing" for good (finding 252, Mac VERIFY 137)
        if state == .upToDate || state == .syncing, pending == 0, active == 0, let m = Self.refusedMessage(look) { state = .error; message = m }
        if paused { state = .paused; message = nil }
        let low = await lowDiskSpace()
        return StatusSnapshot(accountID: accountID, state: state, pendingUploads: pending, activeTransfers: active, lastSync: lastSync,
                              endpoint: await client.endpoints.current?.host, path: path, pushConnected: pushConnected, needsALook: look,
                              message: message,
                              journal: JournalSummary(all, recent: await diagnostics.recent(20, minimum: .warning)),
                              downloads: downloadProgress(), lowDiskSpace: low == nil ? nil : true,
                              pausedRefusals: paused && pausedRefusals > 0 ? pausedRefusals : nil,
                              pid: pid)
    }

    /// "Can't upload N items (<reason>)" for the refused-here rows (252), nil when there are none.
    static func refusedMessage(_ look: [NeedsALookItem]) -> String? {
        // a stuck folder (268) is not on the server either: never "Syncing" for good
        let refused = look.filter { $0.kind == .refusedHere || $0.kind == .stuckFolder }
        guard !refused.isEmpty else { return nil }
        // a folder's and a file's refused name are one reason here (265)
        let whys = Set(refused.map { $0.kind == .stuckFolder ? "stuck"
                                     : $0.detail == Refusal.Why.fileNameRefused.rawValue ? Refusal.Why.nameRefused.rawValue : $0.detail })
        let why = whys.count > 1 ? "see Needs a look"
            : whys.first == Refusal.Why.topLevel.rawValue ? "only libraries can be at the top level"
            : whys.first == "stuck" ? "see Needs a look" : "the server doesn't accept a name"
        return "Can't upload \(Wording.count(refused.count, "item")) (\(why))"
    }

    /// "Can't upload N items: <reason>" when every open write has failed at least twice, or for good, and
    /// none runs now.
    static func stuckMessage(_ open: [JournalEntry], running: Set<String>) -> String? {
        // a write that failed for good (quota, read-only...: finding 247) counts at its first attempt
        guard !open.isEmpty, open.allSatisfy({ ($0.attempts >= 2 || $0.state == .failed) && $0.lastError != nil && !running.contains($0.opID) }) else { return nil }
        let reasons = Set(open.map { $0.failReason ?? .other })
        let why: String
        switch reasons.count == 1 ? reasons.first! : .other {
        case .quota: why = "your storage on the server is full"
        case .readOnly: why = "the library is read-only"
        case .badName: why = "the server doesn't accept a name"
        case .tooLarge: why = "a file is too large for the server"
        case .unreachable: why = "the server can't be reached"
        case .serverError: why = "the server has a problem"
        case .refused: why = "the server refuses the change"
        case .nameCollision: why = "a name differs only in capitals from one already there"
        case .other: why = "retrying"
        }
        return "Can't upload \(Wording.count(open.count, "item")) (\(why))"
    }

    static func encryptedNotedKey(_ repo: RepoID) -> String { "noted.encrypted.\(repo.value)" }
    static func declinedKey(_ repo: RepoID, _ path: String) -> String { "declined.\(repo.value).\(nfc(path))" }

    /// Whether the person chose Don't Upload for exactly this content at this path (finding 202). Other
    /// content there clears the choice: a new edit is offered as usual.
    func declined(_ repo: RepoID, _ path: String, _ content: ObjectID) async -> Bool {
        let k = Self.declinedKey(repo, path)
        guard let v = try? await store.meta(k) else { return false }
        if v == content.hex { return true }
        try? await store.setMeta(k, nil)
        return false
    }

    /// Dismisses a Needs-a-look entry (conflict rows are resolved; failed writes are cancelled; an encrypted
    /// library's row is remembered as noted, finding 199).
    public func dismiss(_ item: NeedsALookItem) async throws {
        if item.id.hasPrefix("enc"), let repo = RepoID(String(item.id.dropFirst(3))) {
            try await store.setMeta(Self.encryptedNotedKey(repo), "1")
        }
        if item.id.hasPrefix("r") { await clearRefusals([String(item.id.dropFirst())]) } // 252
        if item.id.hasPrefix("s") { await clearStuckFolder(String(item.id.dropFirst())) } // 268
        if item.id.hasPrefix("l") { await clearLeftover(String(item.id.dropFirst())) } // 269
        if item.id == NeedsALookItem.lowDiskID { await clearLowDiskSpace(); return }
        if item.id.hasPrefix("h") { await confirmHeldDelete(String(item.id.dropFirst())) } // 269c
        if item.id.hasPrefix("c"), let row = Int64(item.id.dropFirst()) { try await store.resolveConflict(rowID: row); await conflictsChanged() }
        if item.id.hasPrefix("j"), var e = try await store.journalEntry(String(item.id.dropFirst())) {
            // Don't Upload: this content at this path is not sent when the system offers it again (finding 202)
            if e.kind == .createFile || e.kind == .modify, let x = e.expectedFileID {
                try await store.setMeta(Self.declinedKey(e.repo, e.path), x.hex)
            }
            e.state = .cancelled; e.updated = Date()
            // through closed(): the item's dirty mark is derived from what is still open, in the same
            // transaction as the journal row (review finding 32)
            try await closed(e, removeStaged: false)
        }
    }

    /// Retries a failed write.
    public func retry(_ item: NeedsALookItem) async throws {
        if item.id.hasPrefix("s") { try await retryStuckFolder(String(item.id.dropFirst())); return } // 268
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


/// What the write journal holds, for the diagnostics report (finding 204). Kinds, states, attempts and
/// failure categories are public; `lastError` is redacted (no tokens) and file names are left out.
public struct JournalSummary: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var kind: String
        public var state: String
        public var attempts: Int
        public var reason: String?
        public var lastError: String?
        public var updated: Date
    }
    public var counts: [String: Int]
    public var entries: [Entry]
    public var recent: [DiagnosticEvent]
    public static let maxEntries = 30

    public init(_ journal: [JournalEntry], recent: [DiagnosticEvent] = []) {
        counts = Dictionary(grouping: journal, by: { $0.state == .sent ? "open" : ($0.state == .pending ? "open" : $0.state.rawValue) }).mapValues(\.count)
        entries = journal.filter { [.pending, .sent, .failed].contains($0.state) }.suffix(Self.maxEntries).map { e in
            Entry(kind: e.kind.rawValue, state: e.state.rawValue, attempts: e.attempts, reason: e.failReason?.rawValue,
                  lastError: e.lastError.map { Self.withoutNames(Redact.text($0), paths: [e.path, e.targetPath].compactMap { $0 }) },
                  updated: e.updated)
        }
        self.recent = recent
    }

    /// The entry's own path and name replaced by placeholders (the report may be shared).
    static func withoutNames(_ s: String, paths: [String]) -> String {
        var out = s
        for p in paths where p.count > 1 {
            out = out.replacingOccurrences(of: p, with: "<path>")
            let name = (p as NSString).lastPathComponent
            if name.count > 1 { out = out.replacingOccurrences(of: name, with: "<name>") }
        }
        return out
    }

    /// Lines for the report.
    public var lines: [String] {
        var out = ["  journal: " + ["open", "failed", "cancelled", "done", "conflict"].compactMap { k in counts[k].map { "\(k) \($0)" } }.joined(separator: ", ")]
        for e in entries {
            out.append("    \(e.kind) \(e.state) attempts \(e.attempts)\(e.reason.map { " reason \($0)" } ?? "")\(e.lastError.map { ": \($0)" } ?? "")")
        }
        // always there, so its absence is never a question (finding 249, Mac VERIFY 138); the report may be
        // shared, so a line shows its public form, or only its level and category (messages name files)
        out.append(recent.isEmpty ? "  recent warnings and errors: none since the extension started" : "  recent warnings and errors:")
        for r in recent {
            out.append("    \(ISO8601DateFormatter.seafileFormat(r.time)) \(r.level.rawValue) \(r.category): \(r.publicText ?? "(details withheld: they name files)")")
        }
        return out
    }
}

/// The "N items need a look" count: the items of the listed accounts, which are exactly the rows the
/// Needs a Look window shows. A status file of an account no longer listed doesn't count.
public enum NeedsALookCount {
    public static func count(accounts: [String], status: [String: StatusSnapshot]) -> Int {
        accounts.reduce(0) { $0 + (status[$1]?.needsALook.count ?? 0) }
    }
    /// One public log line per row, by id and kind (no names), to tell which items were counted.
    public static func logLine(accounts: [String], status: [String: StatusSnapshot]) -> String {
        accounts.flatMap { a in (status[a]?.needsALook ?? []).map { "\($0.kind.rawValue):\($0.id)" } }.joined(separator: " ")
    }
}
