import Foundation

extension ItemID {
    /// The domain root (Apple: `.rootContainer`). Its children are the libraries.
    public static let root = ItemID(raw: "root")
    /// Apple's trash container (`.trashContainer`): items moved to Finder's Trash (finding 151, Trash.swift).
    public static let trash = ItemID(raw: "trash")
}

/// A platform-neutral description of one item: the File Provider extension turns this into an
/// `NSFileProviderItem` without any logic of its own.
public struct ProviderItem: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case library, folder, file }
    public var id: ItemID
    public var parent: ItemID
    public var filename: String
    public var kind: Kind
    public var size: Int64
    public var mtime: Date
    public var contentVersion: Data
    public var metadataVersion: Data
    public var readOnly: Bool
    public var isOwned: Bool = true     // for libraries: owned ("repo") vs shared/group ("srepo"/"grepo")
    public var ownerName: String? = nil // for shared libraries: display name or email of owner
    public var pinned: Bool             // "Keep on this Mac" (contentPolicy downloadEagerlyAndKeepDownloaded)
    public var hasLocalChanges: Bool    // in the journal, not yet on the server
    public var repo: RepoID?
    public var path: String             // library-relative ("/" for a library)
    public var fileID: ObjectID?        // server content id (files)
    /// Finder's tags, last-used date and favourite rank: kept on this Mac (Seafile has nowhere to put
    /// them), so what the system sets is what it reads back (review finding 46).
    public var tagData: Data?
    public var lastUsedDate: Date?
    public var favoriteRank: Int64?
    /// A kept-both copy of an open conflict: the only items "Why Is There a Copy?" shows on (finding 130).
    public var keptCopy = false
    /// A directory the system keeps as one document (finding 257), as this side decided it; never one the
    /// system made as a folder (259). The extension types it from this, not from the name alone.
    public var isPackage = false
    public var isDirectory: Bool { kind != .file }
    public var localMetadata: StateStore.LocalMetadata {
        .init(tagData: tagData, lastUsedDate: lastUsedDate, favoriteRank: favoriteRank)
    }

    public init(id: ItemID, parent: ItemID, filename: String, kind: Kind, size: Int64, mtime: Date,
                contentVersion: Data, metadataVersion: Data, readOnly: Bool, pinned: Bool, hasLocalChanges: Bool,
                repo: RepoID?, path: String, fileID: ObjectID?, local: StateStore.LocalMetadata = .init(),
                isOwned: Bool = true, ownerName: String? = nil) {
        self.id = id; self.parent = parent; self.filename = filename; self.kind = kind; self.size = size
        self.mtime = mtime; self.contentVersion = contentVersion; self.metadataVersion = metadataVersion
        self.readOnly = readOnly; self.isOwned = isOwned; self.ownerName = ownerName; self.pinned = pinned; self.hasLocalChanges = hasLocalChanges
        self.repo = repo; self.path = path; self.fileID = fileID
        tagData = local.tagData; lastUsedDate = local.lastUsedDate; favoriteRank = local.favoriteRank
    }
}

public enum EngineError: Error, Equatable, Sendable {
    case noSuchItem(ItemID)
    case notAllowed(String)         // e.g. deleting a library from Finder
    case versionMismatch            // the system's base version is not what we have
    case versionNoLongerAvailable   // a strict fetch asked for a version the server no longer has
    case encryptedLibrary
    case excludedFromSync           // junk files and symbolic links stay on this Mac (finding 42)
    case nameTaken                  // a move found the target name taken (finding 43)
    case keptLocal                  // a re-import of an item the server never had: kept, retried (finding 85)
    case paused                     // the person paused syncing in the app's menu (SyncPause)
    case lowDiskSpace               // a download would leave this Mac too little free space (DiskGuard)
    case pausedFetch                // paused: a bulk or system download refused at once (PausedFetches)

    /// A notAllowed reason as a fixed tag for public logs: the known reasons by a phrase they hold, the
    /// rest "other". No part of the reason's text is copied, so a name in it never reaches the log.
    public static func reasonTag(_ why: String) -> String {
        let tags: [(String, String)] = [
            ("held:", "held delete"), ("is shared with you", "shared read-only"), ("already running", "already running"), ("is read-only", "read-only"),
            ("Docs is read-only", "read-only"), ("not a file", "not a file"), ("not a package", "not a package"),
            ("no thumbnail", "no thumbnail"), ("in the Trash", "trash"), ("library's trash", "trash"),
            ("parent is not a folder", "parent not a folder"), ("libraries are", "library"),
            ("has changes not yet uploaded", "not yet uploaded"), ("no files on the server yet", "package not on server"),
            ("plain http", "insecure transport"), ("re-import", "re-import"), ("no manager", "no manager"),
            (RootContainer.addRefusal, "top level"), (NameRules.emojiRefusal, "name refused"),
            (TrashChild.readOnlyReason, "trash"), ("unexpected", "unexpected"), ("a folder", "a folder"),
        ]
        return tags.first { why.contains($0.0) }?.1 ?? "other"
    }
}

/// The core of the client: one per File Provider domain (account). Owns the identity map, the state
/// store and the journal; everything the extension does goes through here. Logic lives here (Linux-
/// tested), the extension only translates.
public actor SyncEngine {
    public let client: SeafileClient
    public let store: StateStore
    public let diagnostics: Diagnostics
    public var executor: OperationExecutor
    var map: IdentityMap
    public private(set) var libraries: [RepoID: Library] = [:]
    private var unlockedEncryptedRepos: Set<RepoID> = []
    private var pins: Set<ItemID> = []
    private var syncing: [RepoID: Task<Int, any Error>] = [:]
    /// Journal entries being executed right now (never run twice at once).
    var executing: Set<String> = []
    /// Libraries missing from the last library list (removed only when missing twice in a row).
    /// When each library was first missing from the list (finding 238): it goes only once it has been
    /// missing in two refreshes at least `libraryGoneAfter` apart.
    private var missingSince: [RepoID: Date] = [:]
    var libraryGoneAfter: TimeInterval = 600
    func setLibraryGoneAfter(_ t: TimeInterval) { libraryGoneAfter = t } // tests
    private var sources: [RepoID: RemoteDirectorySource] = [:]
    /// Journal recovery, started in the background at launch (review finding 27).
    var recovery: Task<Void, Never>?
    /// Saves to the store, one after another in the order their changes were taken (review finding 37).
    private var persistTail: Task<Void, Never>?
    private(set) var shutDown = false
    /// Tags, last-used dates and favourite ranks the system set (review finding 46).
    private var localMeta: [ItemID: StateStore.LocalMetadata] = [:]
    /// Open conflicts' copies (KeptCopies.key), refreshed whenever conflicts change (finding 130).
    private var keptCopies: Set<String> = []
    /// Files the server could not make a thumbnail for (by content id): not asked again (finding 44).
    private var noThumbnail: Set<String> = []
    /// Items in Finder's Trash (finding 151), by identifier.
    var trashed: [ItemID: TrashRecord] = [:]
    /// What is inside trashed folders, as last listed (finding 171), by identifier.
    var trashKids: [ItemID: TrashChild] = [:]
    /// Whether the server has stable file ids, and when that was checked (finding 186).
    var fileIDSupport: (on: Bool, at: ContinuousClock.Instant)?
    var caseFolding: [RepoID: (on: Bool, at: ContinuousClock.Instant)] = [:]
    /// The write each running entry is doing, by op id, so one can be stopped from outside its caller: a
    /// create whose file the person deleted while it uploaded (VERIFY 132, finding 246).
    var running: [String: Task<WriteOutcome, any Error>] = [:]
    /// Cancelled creates being settled now (one settlement each).
    var settling: Set<String> = []
    /// Large writes the system was told were done before their upload finished, by item: shown as not
    /// yet uploaded until they land ("Large uploads and cancellation", ARCHITECTURE.md). Rebuilt from
    /// the journal at start.
    var early: [ItemID: EarlyWrite] = [:]
    /// Their background runs, by op id: cancelled by a delete of the item or by shutdown.
    var backgroundRuns: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// At most this many background uploads at once; the rest wait their turn, journalled.
    let backgroundLimiter = AsyncLimiter(2)
    /// Files at least this large are answered early (UploadPolicy.backgroundThreshold; tests lower it).
    var backgroundThreshold = UploadPolicy.backgroundThreshold
    /// The first wait before a background upload that failed is tried again (tests shorten it).
    var backgroundRetry: Duration = .seconds(15)
    /// Where a write answered early stages its upload-session chunks, sent detached so they outlive the
    /// extension (DetachedUpload.swift; the App Group container on the Mac). nil: chunks in memory.
    var chunkDirectory: URL?
    /// This process's name in `upload_leases` (the app's agent has its own, UploadAgent.swift).
    let leaseOwner = "ext:" + UUID().uuidString.lowercased()
    /// Writes refused for quota whose recovery was already reported (finding 247): reported once.
    var quotaReported: Set<String> = []
    /// Folders being listed again for ids the server had not made yet ("<repo>:<nfc path>").
    var relisting: Set<String> = []
    /// How many change-log generations to keep; older anchors re-enumerate (review finding 31).
    public var changeLogKeep: Int64 = 100_000
    /// Pause (SyncEngine+Pause.swift): no download or upload runs while it is on.
    var paused = false
    /// Downloads in flight, by token: their size and bytes written so far.
    var downloads: [UUID: (total: Int64, done: Int64)] = [:]
    /// Partial fetches in flight, by item: with ReadAhead's streams, one download per item in the menu.
    var partialDownloads: [UUID: ItemID] = [:]
    var readAhead = ReadAhead()
    /// Downloads let through while paused, and when whole ones started (PausedFetches).
    var admittedWhilePaused: Set<UUID> = []
    var pausedFetchStarts: [Date] = []
    /// Downloads refused since this Pause began (the app tells the person once per pause).
    var pausedRefusals = 0
    /// The volume downloads go to (tests give a fake disk).
    var diskReading: @Sendable (URL) -> DiskReading? = { DiskReading.of($0) }
    /// How long a write answered early waits for a running app to take it before this process uploads it
    /// itself (the app takes waiting writes every 2 s). A trial Mac (3a1786e): with the app quit, a
    /// heartbeat still fresh made the extension leave a 1 GiB copy "to the app" and stop; nothing moved.
    var appTakeWait: Duration = .seconds(6)
    /// How often a running download looks at the disk again (DiskGuard.recheckEvery; tests lower it).
    var diskRecheckEvery = DiskGuard.recheckEvery
    /// Called after anything changed that enumerators should see (Apple: signalEnumerator(.workingSet)).
    public var onChange: (@Sendable () -> Void)?

    public init(client: SeafileClient, store: StateStore, deviceName: String, diagnostics: Diagnostics = Diagnostics()) async throws {
        self.client = client; self.store = store; self.diagnostics = diagnostics
        executor = OperationExecutor(client: client, namer: ConflictNamer(deviceName: deviceName))
        map = try await store.loadIdentity()
        pins = try await store.pinned()
        localMeta = try await store.localMetadata()
        keptCopies = KeptCopies.keys(try await store.openConflicts())
        let cachedLibraries = try await store.libraries()
        await client.rememberEncryption(cachedLibraries)
        for l in cachedLibraries { libraries[l.id] = l }
        for t in try await store.trashRecords() { trashed[t.id] = t }
        for k in try await store.trashKids() { trashKids[k.id] = k } // finding 177
        plainFolders = Set(((try? await store.meta(Self.plainFoldersKey)) ?? "").split(separator: ",").map { ItemID(raw: String($0)) })
        // writes answered early and not yet landed: shown as the system was told, their paths held for them
        for e in try await store.journal(states: Self.openStates) where e.answeredEarly {
            early[e.itemID] = EarlyWrite(e)
            if e.kind == .createFile { map.reserve(e.itemID, repo: e.repo, path: e.path) }
        }
        await hideJunkOnce()
    }

    /// Names that stay on each Mac (.DS_Store, ._*, Icon\r and the rest of NameRules.junk) are never items
    /// in Finder, whichever side has them (P0 2026-12-19: a server .DS_Store was listed, Finder rewrote
    /// it, the system sent deleteItem, and the delete reached a library shared with the person). The map
    /// keeps them, so a folder delete still knows everything in it.
    func isJunk(_ r: ItemRecord) -> Bool { r.path.split(separator: "/").contains { NameRules.isJunk(String($0)) } }
    static let junkHiddenKey = "junk_hidden"

    /// Items an earlier build listed with such names are reported deleted once, so the system drops them.
    func hideJunkOnce() async {
        guard (try? await store.meta(Self.junkHiddenKey)) != "1" else { return }
        let ids = map.allRecords.filter(isJunk).map(\.id)
        do {
            if !ids.isEmpty { try await store.logChanges(ids, deleted: true) }
            try await store.setMeta(Self.junkHiddenKey, "1")
            if !ids.isEmpty {
                await diagnostics.log(.info, "sync", "\(ids.count) local-only name(s) no longer listed",
                                      public: "\(ids.count) item(s) with local-only names (.DS_Store and the like) no longer listed")
            }
        } catch {
            await diagnostics.log(.error, "sync", "hiding local-only names: \(Redact.error(error))")
        }
    }

    /// A write to an item with a local-only name: finished here, nothing sent (P0, the second line of
    /// defence behind not listing them).
    func junkWrite(_ id: ItemID, _ what: String) async -> Bool {
        guard let r = map.record(id), isJunk(r) else { return false }
        await diagnostics.log(.info, "write", "\(what) of \(r.path): a local-only name; not sent",
                              public: "\(what) of \(id.raw): a local-only name (.DS_Store and the like); not sent")
        return true
    }

    func localMetadata(for id: ItemID) -> StateStore.LocalMetadata { localMeta[id] ?? .init() }

    /// Test seam (finding 153): runs between the executor's version check and its commit.
    func setBeforeCommit(_ f: (@Sendable () async throws -> Void)?) { executor.beforeCommit = f }
    func setPreconditionKnown(_ v: Bool) { executor.precondition.set(v) }

    public func setOnChange(_ f: (@Sendable () -> Void)?) { onChange = f }
    /// Asks the system to re-import what is on disk below an item (the extension's
    /// `reimportItems(below:)`; finding 268). nil where there is no system to ask.
    public var reimportBelow: (@Sendable (ItemID) async throws -> Void)?
    public func setReimportBelow(_ f: (@Sendable (ItemID) async throws -> Void)?) { reimportBelow = f }
    /// Called after every journal transition (a write starts, fails, finishes, is cancelled), so the
    /// extension can write the status file then rather than on its 15 s loop only (finding 203).
    public var onJournalChange: (@Sendable () -> Void)?
    public func setOnJournalChange(_ f: (@Sendable () -> Void)?) { onJournalChange = f }
    public func setChangeLogKeep(_ n: Int64) { changeLogKeep = n }

    /// Starts finishing interrupted writes in the background and returns at once, so the first request
    /// of a launch never waits for a recovery that may re-upload gigabytes (review finding 27). Entries
    /// recovery has not reached yet can be superseded by new writes meanwhile; `resume` re-reads each
    /// entry before acting on it.
    @discardableResult
    public func startRecovery() -> Task<Void, Never> {
        if let recovery { return recovery }
        let t = Task { await self.recoverJournal() }
        recovery = t
        return t
    }

    /// The extension is going away (invalidate): stop background work so nothing outlives it (finding 37).
    public func shutdown() {
        shutDown = true
        recovery?.cancel()
        for t in syncing.values { t.cancel() }
        // left pending: the next start's recovery continues them from the server's offset
        for r in backgroundRuns.values { r.task.cancel() }
    }

    func source(_ repo: RepoID) -> RemoteDirectorySource {
        if let s = sources[repo] { return s }
        let s = RemoteDirectorySource(client: client, repo: repo)
        sources[repo] = s
        return s
    }

    // MARK: items

    func libraryItem(_ l: Library) -> ProviderItem {
        let id = ItemID.library(l.id)
        // unique among the libraries shown: two with one name made the second fail to appear (EEXIST)
        let filename = NameRules.libraryFilenames(visibleLibraries.map { ($0.name, $0.id.value) })[l.id.value]
            ?? NameRules.libraryFilename(l.name, id: l.id.value)
        return ProviderItem(id: id, parent: .root, filename: filename, kind: .library, size: 0,
                            // the server's time; a library without one has its first-seen time (review finding 77)
                            mtime: Date(timeIntervalSince1970: TimeInterval(l.mtime ?? Int64(Date().timeIntervalSince1970))),
                            contentVersion: Data(), metadataVersion: Data(SHA1.digest(Data("\(filename)\u{0}\(l.permission)\u{0}\(l.mtime ?? 0)".utf8))),
                            readOnly: isReadOnly(l), pinned: pins.contains(id), hasLocalChanges: false, repo: l.id, path: "/", fileID: nil,
                            local: localMeta[id] ?? .init(), isOwned: l.isOwned, ownerName: l.owner)
    }

    /// Which names are packages (finding 257). The system keeps a package as one document, so what is in
    /// its server folder is never listed as items of its own.
    public private(set) var isPackageName: @Sendable (String) -> Bool = PackageTree.defaultIsPackageName
    public func setPackageRule(_ f: @escaping @Sendable (String) -> Bool) { isPackageName = f }

    /// Directories the system created here as plain folders though their names look like packages (259:
    /// macOS made a .photoslibrary as public.folder and sends its children as creates). Kept, so they are
    /// answered and listed as folders from then on, after a restart too.
    var plainFolders: Set<ItemID> = []
    static let plainFoldersKey = "plain_folders"

    func notePlainFolder(_ id: ItemID) async {
        guard plainFolders.insert(id).inserted else { return }
        try? await store.setMeta(Self.plainFoldersKey, plainFolders.map(\.raw).sorted().joined(separator: ","))
        try? await store.logChanges([id]) // re-reported with its folder type
    }

    func isPackage(_ r: ItemRecord) -> Bool { r.entry.isDirectory && !plainFolders.contains(r.id) && isPackageName(r.name) }

    /// A digest of what is inside the package: each path below it with its object id.
    func packageVersion(_ r: ItemRecord) -> Data {
        let prefix = r.path + "/"
        let lines = map.subtree(of: r.id).filter { $0.path.hasPrefix(prefix) }
            .map { "\(nfc(String($0.path.dropFirst(prefix.count))))\u{0}\($0.entry.isDirectory ? "d" : $0.entry.id)" }.sorted()
        return Data(SHA1.digest(Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined().utf8)
    }

    /// The outermost package `r` is inside (not `r` itself), nil when none.
    func packageAncestor(_ r: ItemRecord) -> ItemRecord? {
        var found: ItemRecord?
        var p = r.parent
        while let pr = map.record(p) { if isPackage(pr) { found = pr }; p = pr.parent }
        return found
    }

    func providerItem(_ r: ItemRecord) -> ProviderItem {
        let ro = libraries[r.repo].map(isReadOnly) ?? true
        var item = ProviderItem(id: r.id, parent: r.parent, filename: r.name, kind: r.entry.isDirectory ? .folder : .file, size: r.entry.size,
                            mtime: Date(timeIntervalSince1970: TimeInterval(r.entry.mtime)), contentVersion: r.contentVersion,
                            metadataVersion: r.metadataVersion, readOnly: ro, pinned: isPinned(r), hasLocalChanges: r.dirty,
                            repo: r.repo, path: r.path, fileID: r.entry.isDirectory ? nil : ObjectID(r.entry.id),
                            local: localMeta[r.id] ?? .init())
        item.keptCopy = !r.entry.isDirectory && keptCopies.contains(KeptCopies.key(repo: r.repo, path: r.path))
        // a package's version is its contents' (257): an edit inside changes it, so the system fetches it
        // again; the folder's own record is not updated when only something inside changes
        if isPackage(r) { item.contentVersion = packageVersion(r); item.isPackage = true }
        // an edit the system was told was done (answered early): the version it was given, until it lands
        if let w = early[r.id], w.kind == .modify { w.apply(to: &item) }
        return item
    }

    /// Re-reads which items are kept copies (after a conflict is added or resolved).
    func conflictsChanged() async {
        if let c = try? await store.openConflicts() { keptCopies = KeptCopies.keys(c) }
    }

    /// Pinned if the item or any ancestor is pinned (Apple's `.inherited` does the same on its side).
    func isPinned(_ r: ItemRecord) -> Bool {
        if pins.contains(r.id) || pins.contains(.library(r.repo)) { return true }
        var p = r.parent
        while let pr = map.record(p) { if pins.contains(pr.id) { return true }; p = pr.parent }
        return false
    }

    public func item(_ id: ItemID) -> ProviderItem? {
        if id == .root { return nil }
        if let repo = id.libraryRepo { return libraries[repo].flatMap { isVisible(repo) ? libraryItem($0) : nil } }
        // inside a package: not an item the system has (257)
        if let r = map.record(id) { return isVisible(r.repo) && packageAncestor(r) == nil && !isJunk(r) ? providerItem(r) : nil }
        if let w = early[id], let i = earlyItem(w) { return i } // answered early, not on the server yet
        if let k = trashKid(id) { return isVisible(k.repo) ? trashChildItem(k) : nil } // finding 171
        return trashedRecord(id).flatMap { isVisible($0.repo) ? trashedItem($0) : nil } // finding 151
    }

    /// Children of a container. Loads a library's tree the first time it is opened.
    public func children(of id: ItemID) async throws -> [ProviderItem] {
        if id == .root {
            if libraries.isEmpty { _ = try await refreshLibraries() }
            return visibleLibraries.map(libraryItem)
        }
        if id == .trash { return trashedItems() } // finding 151
        if isTrashed(id) || trashKid(id) != nil { return try await trashedChildren(of: id) } // finding 171
        if let repo = id.libraryRepo {
            guard let l = libraries[repo] else { throw EngineError.noSuchItem(id) }
            if l.encrypted {
            let unlocked = await isEncryptedUnlocked(repo)
            if !unlocked { throw EngineError.encryptedLibrary }
        }
            if try await store.anchor(repo) == nil { try await listFirst(repo, path: "/") }
        } else if let r = map.record(id), r.entry.isDirectory, try await store.anchor(r.repo) == nil {
            try await listFirst(r.repo, path: r.path)
        }
        guard id.libraryRepo != nil || map.record(id) != nil else { throw EngineError.noSuchItem(id) }
        // a package is a document: no children (257); nor has anything inside one
        if let r = map.record(id), isPackage(r) || packageAncestor(r) != nil { return [] }
        return map.children(of: id).filter { !isJunk($0) }.map(providerItem) + earlyItems(in: id)
    }

    /// A library not synced yet: list the one folder being opened (one request) so Finder shows it at
    /// once, and bring the whole library in behind it (review finding 39). The full sync keeps the ids
    /// given here (same paths) and drops what this listing showed but the tree no longer has.
    func listFirst(_ repo: RepoID, path: String) async throws {
        let withIDs = await fileIDOn()
        let entries = withIDs ? try await client.listEntries(repo, path: path) : nil
        let list: [Dirent]
        if let entries { list = entries.map(\.dirent) } else { list = try await client.listDirectory(repo, path: path) }
        let base = path == "/" ? "" : path
        let names = Set(list.map { nfc($0.name) })
        var changes = list.map { TreeChange.added(path: base + "/" + $0.name, entry: $0) }
        let parent = map.id(repo: repo, path: path) ?? .library(repo)
        for c in map.children(of: parent) where !names.contains(nfc(c.name)) {
            changes.append(.deleted(path: c.path, entry: Dirent(id: ObjectID(c.entry.id) ?? .empty, mode: c.entry.mode, mtime: c.entry.mtime, name: c.name)))
        }
        let u = map.apply(changes, repo: repo)
        if let entries { await learnListed(repo, folder: path, entries) }
        try await persist()
        if !u.updated.isEmpty || !u.deleted.isEmpty { onChange?() }
        if syncing[repo] == nil { Task { _ = try? await self.sync(repo) } }
    }

    /// One page of the working set in id order, after `cursor` ("" for the first page), and the cursor
    /// for the next page (nil at the end). Keyset paging over the store's index: stable while items are
    /// added or removed between pages, and no sync is started (review finding 38).
    public func workingSetPage(after cursor: String, limit: Int = 500) async throws -> (items: [ProviderItem], next: String?) {
        await persistTail?.value // what the map holds is in the store
        var out: [ProviderItem] = []
        var cur = cursor
        while out.count < limit {
            let libs = visibleLibraries.map { ItemID.library($0.id) }.filter { $0.raw > cur }
            let ids = try await store.itemIDs(after: cur, limit: limit - out.count)
            let merged = (libs + ids).sorted { $0.raw < $1.raw }.prefix(limit - out.count)
            // the last page also carries what is in Finder's Trash: a re-enumeration (rescan, re-import)
            // that left them out made the system forget them (finding 160)
            // and creates answered early: a re-enumeration without them would make the system delete them
            if merged.isEmpty { return (out + trashedItems() + trashedFolderContents() + earlyItems(), nil) }
            for id in merged {
                if let i = item(id) { out.append(i) }
                cur = id.raw
            }
        }
        return (out, cur)
    }

    /// Every known item (the working set's first enumeration).
    public func allItems() -> [ProviderItem] {
        visibleLibraries.map(libraryItem) + map.allRecords.filter { isVisible($0.repo) && packageAncestor($0) == nil && !isJunk($0) }.map(providerItem)
            + earlyItems()
    }

    /// Libraries the person chose to hide, and encrypted ones (listed in Needs a look instead), are not shown.
    public private(set) var hiddenLibraries: Set<RepoID> = []

    /// Hides or shows libraries, and tells the system (review finding 48): a library that is hidden now is
    /// logged as deleted with everything in it, one shown again as updated. The last set is kept in the
    /// store, so a launch that applies the same set changes nothing.
    public func setHiddenLibraries(_ h: Set<RepoID>) async {
        let before = (try? await store.meta("hidden_libraries")).map { Set($0.split(separator: ",").compactMap { RepoID(String($0)) }) } ?? hiddenLibraries
        hiddenLibraries = h
        let hidden = h.subtracting(before), shown = before.subtracting(h)
        do {
            for (repos, deleted) in [(hidden, true), (shown, false)] where !repos.isEmpty {
                let ids = repos.map(ItemID.library) + map.allRecords.filter { repos.contains($0.repo) }.map(\.id)
                try await store.logChanges(ids, deleted: deleted)
            }
            try await store.setMeta("hidden_libraries", h.map(\.value).sorted().joined(separator: ","))
        } catch {
            await diagnostics.log(.error, "sync", "hidden libraries: \(Redact.error(error))")
        }
        if !hidden.isEmpty || !shown.isEmpty { onChange?() }
    }
    /// Libraries the person doesn't own but allowed changes to from this Mac (Settings). Every other
    /// library they don't own is read-only in Finder (P0 2026-12-19: a .DS_Store delete reached two
    /// libraries shared with the person).
    public private(set) var writableShared: Set<RepoID> = []

    /// Read-only in Finder: by the server's permission, or as a library the person doesn't own and didn't
    /// allow changes to.
    public func isReadOnly(_ l: Library) -> Bool { l.isReadOnly || (!l.isOwned && !writableShared.contains(l.id)) }

    static func sharedReadOnly(_ name: String) -> String {
        "\(name) is shared with you, so it's read-only on this Mac. To change files in it from this Mac, turn on Allow Changes for it in Seafile's Settings."
    }

    /// Sets the shared libraries changes are allowed to; every item in one that changes is re-reported, so
    /// the system takes its new capabilities.
    public func setWritableShared(_ w: Set<RepoID>) async {
        let changed = w.symmetricDifference(writableShared)
        writableShared = w
        guard !changed.isEmpty else { return }
        let ids = changed.map(ItemID.library) + map.allRecords.filter { changed.contains($0.repo) }.map(\.id)
        try? await store.logChanges(ids)
        await diagnostics.log(.info, "sync", "changes allowed to \(w.count) shared librar(ies)",
                              public: "shared libraries with changes allowed: \(w.count)")
        onChange?()
    }

    func isVisible(_ repo: RepoID) -> Bool {
        !hiddenLibraries.contains(repo) && (libraries[repo]?.encrypted != true || unlockedEncryptedRepos.contains(repo))
    }
    var visibleLibraries: [Library] { libraries.values.filter { isVisible($0.id) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    /// The anchor the system keeps (ChangeAnchor bytes: the change log's epoch and generation).
    public func currentAnchor() async throws -> Data { try await store.currentAnchor().data }

    public enum Changes: Sendable, Equatable {
        case changes(updated: [ProviderItem], deleted: [ItemID], anchor: Data, more: Bool)
        case expired
    }

    /// Changes since an anchor from `currentAnchor` or an earlier answer. Anything else (an older 8-byte
    /// anchor, another epoch after a reset, a pruned generation) has expired (review finding 31).
    public func changes(after anchorData: Data) async throws -> Changes {
        guard let anchor = ChangeAnchor(data: anchorData) else { return .expired }
        await adoptLanded() // uploads the app finished: reported uploaded in this answer
        switch try await store.changes(after: anchor) {
        case .expired: return .expired
        case .changes(let up, let del, let upTo, let more):
            // an id logged as updated may have been removed (or hidden) since: report what is true now
            var updated: [ProviderItem] = [], deleted: [ItemID] = []
            var seen = Set<ItemID>()
            for id in up {
                // a change inside a package is a change of the package (257): its version moved with it
                if let r = map.record(id), let pkg = packageAncestor(r) {
                    if seen.insert(pkg.id).inserted, let i = item(pkg.id) { updated.append(i) }
                    continue
                }
                if let i = item(id) { if seen.insert(id).inserted { updated.append(i) } } else { deleted.append(id) }
            }
            // a trashed item left the tree but is in Finder's Trash: an update, not a delete (finding 151)
            // so is what a trashed folder held (finding 177)
            for id in del { if isTrashed(id) || trashKid(id) != nil, let i = item(id) { updated.append(i) } else { deleted.append(id) } }
            return .changes(updated: updated, deleted: deleted, anchor: ChangeAnchor(epoch: anchor.epoch, generation: upTo).data, more: more)
        }
    }

    // MARK: sync

    /// Sets or clears the decryption key for an encrypted library (also updating the underlying client).
    public func setRepoCrypt(_ repo: RepoID, _ crypt: SeafileCrypt?) async {
        await client.setRepoCrypt(repo, crypt)
        if crypt != nil {
            unlockedEncryptedRepos.insert(repo)
        } else {
            unlockedEncryptedRepos.remove(repo)
        }
    }

    /// Refreshes the library list; returns whether it changed.
    @discardableResult
    public func refreshLibraries() async throws -> Bool {
        var fresh = try await client.libraries()
        let old = libraries
        // no time from the server: keep the one stored, else the time we first saw it, never the epoch (77)
        let seen = Int64(Date().timeIntervalSince1970)
        for i in fresh.indices where fresh[i].mtime == nil { fresh[i].mtime = old[fresh[i].id]?.mtime ?? seen }
        var now = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // the fork's lists carry each library's case setting (245): no repo-info call per library
        for l in fresh { if let on = l.caseInsensitiveNames { caseFolding[l.id] = (on, .now) } }
        // A library missing once may be a server hiccup (a share being re-synced, a partial answer): it is
        // kept until it is missing twice in a row (review finding 12), the first and last at least
        // `libraryGoneAfter` apart (238: two refreshes a second apart during one hiccup removed it).
        var gone: [RepoID] = []
        let at = Date()
        for (id, l) in old where now[id] == nil {
            if let since = missingSince[id], at.timeIntervalSince(since) >= libraryGoneAfter { gone.append(id) } else { now[id] = l }
        }
        let freshIDs = Set(fresh.map(\.id))
        missingSince = Dictionary(old.keys.filter { !freshIDs.contains($0) }.map { ($0, missingSince[$0] ?? at) }, uniquingKeysWith: { a, _ in a })
        libraries = now
        var unlocked: Set<RepoID> = []
        for l in now.values where l.encrypted {
            if await client.repoCrypt(l.id) != nil { unlocked.insert(l.id) }
        }
        unlockedEncryptedRepos = unlocked
        // a library going away stays in the stored list until its items are removed below (finding 219: a
        // crash in between left item rows for a library no list held, never cleaned up)
        try await store.saveLibraries(Array(now.values) + gone.compactMap { old[$0] })
        var changed = false
        // a new time alone re-reports the library item only (one change-log row, at most once per refresh;
        // the stored list is rewritten only when it differs, finding 58, and the head moves with it anyway)
        for l in fresh where old[l.id]?.name != l.name || old[l.id]?.permission != l.permission || old[l.id]?.mtime != l.mtime {
            var ids = [ItemID.library(l.id)]
            // a permission change changes every item's capabilities: the system must see them all (finding 43)
            if let o = old[l.id], o.permission != l.permission { ids += map.records(inLibrary: l.id).map(\.id) }
            try await store.logChanges(ids); changed = true
        }
        for id in gone {
            // library gone (deleted or unshared): its items go, except ones with edits not yet uploaded,
            // which stay (and their writes fail into Needs a look) rather than vanish with the edits
            let dirty = map.records(inLibrary: id).filter(\.dirty)
            if dirty.isEmpty {
                map.removeLibrary(id) // one walk over the library, not one scan per record (finding 56)
                try await store.setAnchor(id, nil)
                try await persist(extra: [.library(id)])
                libraries[id] = nil
                missingSince[id] = nil
                try await store.saveLibraries(Array(libraries.values))
            } else {
                libraries[id] = old[id]
                await diagnostics.log(.warning, "sync", "library \(old[id]?.name ?? id.value) is gone but has \(dirty.count) unsaved edit(s); kept")
            }
            changed = true
        }
        if changed { onChange?() }
        return changed
    }

    /// Brings one library up to date; returns how many items changed. Concurrent calls share one run.
    @discardableResult
    public func sync(_ repo: RepoID) async throws -> Int {
        if let t = syncing[repo] { return try await t.value }
        let t = Task { try await self.runSync(repo) }
        syncing[repo] = t
        defer { syncing[repo] = nil }
        return try await t.value
    }

    /// The paths our finished writes touched (source, target and where they landed), NFC.
    static func freshPaths(_ entries: [JournalEntry]) -> Set<String> {
        var out = Set<String>()
        for e in entries {
            out.insert(nfc(e.path))
            if let t = e.targetPath { out.insert(nfc(t)) }
        }
        return out
    }

    /// Whether a change could undo one of our writes at `paths`: one at the same path, inside it (a
    /// folder of ours), or a delete or rename of a folder that holds it. An add or edit of a folder above
    /// is not: it doesn't touch what is inside.
    static func touches(_ c: TreeChange, _ paths: Set<String>) -> Bool {
        func at(_ p: String) -> Bool { let q = nfc(p); return paths.contains { $0 == q || q.hasPrefix($0 + "/") } }
        func atOrAbove(_ p: String) -> Bool { let q = nfc(p); return at(p) || paths.contains { $0.hasPrefix(q + "/") } }
        switch c {
        case .added(let p, _), .modified(let p, _, _): return at(p)
        case .deleted(let p, _): return atOrAbove(p)
        case .renamed(let a, let b, _, _): return atOrAbove(a) || atOrAbove(b)
        }
    }

    /// Re-checks Keychain/client lock state live and updates `unlockedEncryptedRepos`.
    private func isEncryptedUnlocked(_ repo: RepoID) async -> Bool {
        let unlocked = await client.repoCrypt(repo) != nil
        if unlocked { unlockedEncryptedRepos.insert(repo) } else { unlockedEncryptedRepos.remove(repo) }
        return unlocked
    }

    func runSync(_ repo: RepoID) async throws -> Int {
        guard let lib = libraries[repo] else { return 0 }
        if lib.encrypted {
            let unlocked = await isEncryptedUnlocked(repo)
            guard unlocked else { return 0 }
        }
        let known = try await store.anchor(repo)
        let started = Date()
        // where the first full sync starts from: what the quick listing showed, as it was before the head
        // was read (finding 215; a rebuild, below, takes it later)
        let listedAtStart: [ItemID: String]? = known == nil
            ? Dictionary(map.records(inLibrary: repo).map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a }) : nil
        let head = try await client.headCommitID(repo)
        if known == head { return 0 }
        let feed = ChangeFeed(client: client, repo: repo, source: source(repo))
        var steps: [ChangeFeed.Step]
        var rebuilt = false
        do { steps = try await feed.changes(since: known, to: head) }
        catch {
            guard let known, Self.historyGone(error) ? true : ((try? await anchorMissing(repo, known)) ?? false) else { throw error }
            // the commit we last synced to (or its folders) is gone: a restore, or a cleanup that keeps
            // limited history. Compare the whole library instead of being stuck here (finding 192).
            await diagnostics.log(.warning, "sync", "\(lib.name): the version last synced is gone on the server (\(Redact.error(error))); comparing the whole library")
            steps = try await feed.changes(since: nil, to: head)
            rebuilt = true
            // what is still at its path is the same item; a server edit of something edited here is a
            // keep-both, as in any sync (rule 4), so those come as modifications
            for i in steps.indices {
                steps[i].changes = steps[i].changes.map { c in
                    if case .added(let p, let e) = c, let id = map.id(repo: repo, path: p), map.record(id)?.entry.isDirectory == e.isDirectory {
                        return .modified(path: p, old: e, new: e)
                    }
                    return c
                }
            }
        }
        // first full sync after a quick listing (listFirst), or a rebuild: what is not in the tree goes,
        // unless it moved since the sync started (finding 215: a rename made during the first sync was
        // removed, with its subtree, and came back under new ids)
        let listedBefore: [ItemID: String] = listedAtStart ?? (rebuilt
            ? Dictionary(map.records(inLibrary: repo).map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a }) : [:])
        let since = rebuilt ? nil : known
        // the server's id log for the same span, where it has one (finding 186)
        let guide = since == nil ? nil : await readFileIDLog(repo)
        // what Finder's Trash shows from this library: restored on the server (or by Put Back), it comes
        // back under the same identifiers, and leaves the trash (finding 170)
        let restoring = Dictionary(trashed.values.filter { $0.repo == repo && map.record($0.id) == nil }.map { (nfc($0.path), $0) },
                                   uniquingKeysWith: { a, b in a.trashedAt > b.trashedAt ? a : b })
        let restoringIDs = Set(restoring.values.map(\.id))
        let restoringKids = Dictionary(trashKids.values.filter { restoringIDs.contains($0.trashID) }.map { (nfc($0.path), $0.id) },
                                       uniquingKeysWith: { a, _ in a })
        // the library may have been removed while we listened to the server: its records stay gone (37)
        guard libraries[repo] != nil, !shutDown else { return 0 }
        var n = 0
        var dropIDs: [ServerFileID] = []
        // Writes of ours that finished after the head was read are newer than this diff: a change it has
        // for their paths is stale (finding 216: a delete from the old tree removed a file just uploaded
        // again, and an open document vanished). Those changes wait, and so does the anchor: the next sync
        // compares from the same commit and sees our write.
        let fresh = Self.freshPaths(try await store.journal(states: [.done]).filter { $0.repo == repo && $0.updated >= started })
        var held = 0
        for var s in steps {
            if !fresh.isEmpty {
                let before = s.changes.count
                s.changes = s.changes.filter { !Self.touches($0, fresh) }
                held += before - s.changes.count
            }
            let (changes, learn) = await pairWithServer(s, repo: repo, known: since, head: head, guide: guide)
            let u = map.apply(changes, repo: repo, reuse: restoring.isEmpty ? { _, _ in nil } : { p, e in Self.reusedID(p, e, restoring, kids: restoringKids) })
            n += u.updated.count + u.deleted.count
            for c in u.conflicts {
                // a server change hit an item with a pending local change: the pending write keeps both
                try await store.addConflict(ConflictRecord(itemID: c.id, repo: repo, path: c.path, copyPath: nil,
                                                           reason: u.deleted.contains(c.id) ? .deletedOnServerWhileEdited : .editedOnBoth)); await conflictsChanged()
                await diagnostics.log(.warning, "sync", "server changed \(c.path) while it has local changes; both will be kept")
            }
            // a conflict copy the server made ("x (SFConflict user date).txt") is where our edit went:
            // the open record for the original gets it as its copy (finding 162b)
            for case .added(let p, let entry) in s.changes where !entry.isDirectory {
                let (dir, name) = OperationExecutor.split(p)
                let originals = Set(SFConflictName.originals(of: name).map { nfc(OperationExecutor.join(dir, $0)) })
                guard !originals.isEmpty else { continue }
                for o in try await store.openConflicts() where o.repo == repo && o.copyPath == nil && originals.contains(nfc(o.path)) {
                    if let r = o.rowID { try await store.setConflictCopy(rowID: r, copyPath: p); await conflictsChanged() }
                }
            }
            await learnServerIDs(learn, repo: repo, drops: &dropIDs)
        }
        guard libraries[repo] != nil else { map.removeLibrary(repo); return 0 }
        for t in restoring.values where map.record(t.id) != nil {
            try await store.trashRemove(t.id)
            trashed[t.id] = nil
            trashKids = trashKids.filter { $0.value.trashID != t.id }
            await saveTrashKids()
            await diagnostics.log(.info, "trash", "\(t.path) is back in the library; it left the trash")
        }
        // restored before 170 under a new identifier: the same file is at its place, so the trash's
        // entry is the stale one; it leaves the trash (the server's trash is untouched)
        for t in trashed.values where t.repo == repo && !t.isDirectory && map.record(t.id) == nil {
            guard let fid = t.fileID, let cur = map.id(repo: repo, path: t.path), map.record(cur)?.entry.id == fid.hex else { continue }
            try await removeFromTrash(t.id)
            await diagnostics.log(.info, "trash", "\(t.path) is in the library under another identifier; stale trash entry dropped")
        }
        if since == nil, !listedBefore.isEmpty {
            var inTree = Set<String>()
            for s in steps {
                for c in s.changes {
                    switch c {
                    case .added(let p, _), .modified(let p, _, _): inTree.insert(nfc(p))
                    default: break
                    }
                }
            }
            for (id, pathThen) in listedBefore {
                // never with something inside that has changes not on the server (rule 4), nor one that
                // moved since the listing (ours, while this sync ran: the tree is older than that)
                if let r = map.record(id), !r.dirty, nfc(r.path) == nfc(pathThen), !inTree.contains(nfc(r.path)),
                   !fresh.contains(nfc(r.path)),
                   !map.subtree(of: id).contains(where: \.dirty) { map.removeLocal(id); n += 1 }
            }
        }
        try await persist()
        if held > 0 {
            await diagnostics.log(.info, "sync", "\(lib.name): \(held) change(s) older than our own writes held; compared again next time")
            if n > 0 { onChange?() }
            return n
        }
        try await store.setAnchor(repo, head)
        if guide != nil || !dropIDs.isEmpty { try? await store.dropServerIDs(dropIDs) }
        await advanceFileIDCursor(repo, head: head, guide: guide)
        await diagnostics.log(.info, "sync", "\(lib.name): \(n) change(s) to \(head.hex.prefix(8))")
        if n > 0 { onChange?() }
        return n
    }

    private var catchingUp: Task<Int, any Error>?
    private var lastCatchUp: ContinuousClock.Instant?

    /// Brings the engine up to the server after a time it was not watching (review finding 72): the
    /// library list, then every opened library whose head moved. Run when the system asks for working-set
    /// changes, which is what the app's signal leads to; at most once per `minInterval` (our own signals
    /// ask too), and concurrent calls share one run. Returns how many items changed.
    @discardableResult
    public func catchUp(minInterval: Duration = .seconds(10)) async throws -> Int {
        if let t = catchingUp { return try await t.value }
        if let last = lastCatchUp, ContinuousClock.now - last < minInterval { return 0 }
        let t = Task { try await self.runCatchUp() }
        catchingUp = t
        defer { catchingUp = nil; lastCatchUp = .now }
        return try await t.value
    }

    func runCatchUp() async throws -> Int {
        var n = try await refreshLibraries() ? 1 : 0
        for (repo, l) in libraries where isVisible(repo) {
            guard let known = try await store.anchor(repo), l.headCommitID != known else { continue }
            do { n += try await sync(repo) } catch { await diagnostics.log(.error, "sync", "\(l.name): \(Redact.error(error))") }
        }
        return n
    }

    /// The libraries worth watching for changes (finding 207): shown, not encrypted, and opened by the system
    /// (they have an anchor). Each watched library costs a notification token and shows on the server's
    /// device list; ones nobody opened, hidden and encrypted ones are not watched.
    public func watchedLibraries() async -> [RepoID] {
        var out: [RepoID] = []
        for repo in libraries.keys.sorted(by: { $0.value < $1.value }) where isVisible(repo) {
            if (try? await store.anchor(repo)) != nil { out.append(repo) }
        }
        return out
    }

    /// Syncs a library only if it is shown and the system has opened it (it has an anchor): libraries
    /// nobody opened, and hidden ones, cost nothing (review findings 38, 45).
    @discardableResult
    public func syncIfOpened(_ repo: RepoID) async throws -> Int {
        guard isVisible(repo), try await store.anchor(repo) != nil else { return 0 }
        return try await sync(repo)
    }

    public func syncAll() async {
        do { try await refreshLibraries() } catch { await diagnostics.log(.error, "sync", "library list: \(error)") }
        for (repo, l) in libraries where isVisible(repo) {
            do { try await syncIfOpened(repo) } catch { await diagnostics.log(.error, "sync", "\(l.name): \(error)") }
        }
        // keep the change log bounded (review finding 31): enumerators further behind re-enumerate
        do { try await store.pruneChangeLog(keep: changeLogKeep) } catch { await diagnostics.log(.error, "sync", "change log: \(error)") }
    }

    // MARK: content

    /// Saves what the map changed (and journal rows that go with it, in the same transaction). Saves run
    /// in the order their changes were taken from the map, so an older snapshot of an item can never land
    /// after a newer one (review finding 37).
    func persist(extra: [ItemID] = [], journal: [JournalEntry] = []) async throws {
        let (ups, dels) = map.drainChanges()
        let prev = persistTail, store = self.store
        let t = Task { () async throws -> Void in
            await prev?.value
            try await persistGate?()
            _ = try await store.save(upserts: ups, deletes: dels, reportDeleted: extra, journal: journal)
        }
        persistTail = Task { _ = try? await t.value }
        do { try await t.value } catch {
            // nothing of it reached the store: keep the changes for the next save (review finding 62)
            map.requeue(ups.map(\.id) + dels)
            throw error
        }
        if !journal.isEmpty { onJournalChange?() }
    }

    /// Test seam: runs before each save reaches the store.
    var persistGate: (@Sendable () async throws -> Void)?
    func setPersistGate(_ g: (@Sendable () async throws -> Void)?) { persistGate = g }

    func record(_ id: ItemID) throws -> ItemRecord {
        guard let r = map.record(id) else { throw EngineError.noSuchItem(id) }
        return r
    }

    public func layout(_ id: ItemID) async throws -> FileLayout {
        let r = try record(id)
        guard !r.entry.isDirectory, let fid = ObjectID(r.entry.id) else { throw EngineError.notAllowed("not a file") }
        return try await BlockReader(client: client, repo: r.repo).layout(file: fid)
    }

    /// Downloads a whole file into `url` (created or truncated), blocks in parallel, each verified.
    /// Returns the item as it was fetched (its version is what the content matches).
    public func fetchContents(_ id: ItemID, to url: URL, maxInFlight: Int = BlockReader.defaultMaxInFlight, asker: FetchAsker = .person,
                              progress: (@Sendable (Int64) -> Void)? = nil) async throws -> ProviderItem {
        let admitted = try await admitFetch(whole: true, asker: asker)
        // a trashed file is read through its file id while the server still has it (finding 151)
        let (item, repo, path, layout): (ProviderItem, RepoID, String, FileLayout)
        if let t = trashedRecord(id) {
            guard let fid = t.fileID else { throw EngineError.notAllowed("not a file") }
            (item, repo, path) = (trashedItem(t), t.repo, t.path)
            layout = try await BlockReader(client: client, repo: t.repo).layout(file: fid)
        } else if let k = trashKid(id) { // inside a trashed folder (finding 171)
            guard !k.entry.isDirectory else { throw EngineError.notAllowed("not a file") }
            (item, repo, path) = (trashChildItem(k), k.repo, k.path)
            layout = try await BlockReader(client: client, repo: k.repo).layout(file: k.entry.id)
        } else {
            let r = try record(id)
            (item, repo, path) = (providerItem(r), r.repo, r.path)
            layout = try await self.layout(id)
        }
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.truncate(atOffset: UInt64(layout.plaintextSize))
            let writer = BlockFileWriter(handle: h)
            let isEncrypted = await client.repoCrypt(repo) != nil
            // refused while paused or when the disk would get too full; stopped mid-way by either (DiskGuard)
            try await guardedDownload(size: layout.size, to: url, admitted: admitted) { written in
                if isEncrypted {
                    // For encrypted libraries, block-map reports ciphertext sizes (with PKCS7 padding),
                    // so plaintext offsets are only known after decrypting blocks in index order.
                    let ordered = OrderedBlockWriter(handle: h)
                    try await BlockReader(client: client, repo: repo, maxInFlight: maxInFlight).fetch(layout, blocks: 0..<layout.blockIDs.count) { i, d in
                        try await ordered.put(i, d)
                        progress?(Int64(d.count))
                        try await written(Int64(d.count))
                    }
                    let finalSize = await ordered.bytesWritten
                    guard finalSize == layout.plaintextSize else {
                        throw SeafileError.corrupt("decrypted file is \(finalSize) bytes, expected \(layout.plaintextSize)")
                    }
                    try h.truncate(atOffset: UInt64(finalSize))
                } else {
                    try await BlockReader(client: client, repo: repo, maxInFlight: maxInFlight).fetch(layout, blocks: 0..<layout.blockIDs.count) { i, d in
                        try await writer.write(d, at: layout.start(ofBlock: i))
                        progress?(Int64(d.count))
                        try await written(Int64(d.count))
                    }
                }
            }
            if !isEncrypted, libraries[repo]?.encrypted != true, let fid = item.fileID {
                _ = await fileIDOn() // shared, cached server-info probe, also on a cold fetch
                try await client.verifyDownload(repo, path: path, fileID: fid, url: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: url) // a half-written file is nobody's (review finding 35)
            throw error
        }
        await diagnostics.log(.info, "fetch", "\(path): \(layout.size) bytes", public: "whole: \(layout.size) bytes")
        return item
    }

    /// For partial content fetching (Apple's contract): `url` gets a file that ends where the returned
    /// range ends (finding 83), with real bytes at their real offsets over that range, which covers `range`, starts on a
    /// multiple of `alignment` and ends on one or at end of file. `version` is the content version the
    /// system asked for: it is served if the server still has it (content is addressed by file id), else
    /// the current version, unless `strictVersion` (the system's strictVersioning option), which throws
    /// `versionNoLongerAvailable` instead. The returned item describes the version actually served.
    public func fetchPartial(_ id: ItemID, range: Range<Int64>, alignment: Int = 1, version: Data? = nil,
                             strictVersion: Bool = false, to url: URL) async throws -> (ProviderItem, Range<Int64>) {
        let admitted = try await admitFetch(whole: false, asker: .person)
        let r = try record(id)
        guard !r.entry.isDirectory else { throw EngineError.notAllowed("not a file") }
        var item = providerItem(r)
        let reader = BlockReader(client: client, repo: r.repo)
        let layout: FileLayout
        var layoutVersion = r.entry.id
        if let v = version, !v.isEmpty, v != r.contentVersion {
            do {
                guard let old = ObjectID(String(decoding: v, as: UTF8.self)) else { throw EngineError.versionNoLongerAvailable }
                layout = try await reader.layout(file: old)
                layoutVersion = old.hex
                item.contentVersion = v
                item.size = layout.size
            } catch {
                if strictVersion { throw EngineError.versionNoLongerAvailable }
                layout = try await reader.layout(file: try ObjectID(r.entry.id).orThrow(EngineError.notAllowed("not a file")))
            }
        } else {
            layout = try await reader.layout(file: try ObjectID(r.entry.id).orThrow(EngineError.notAllowed("not a file")))
        }
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            if await client.repoCrypt(r.repo) != nil {
                // Encrypted block-map holds ciphertext sizes, so decrypt sequentially from block 0 until
                // covering the requested plaintext range.
                let ordered = OrderedBlockWriter(handle: h)
                var servedEnd: Int64 = 0
                try await guardedDownload(size: layout.plaintextSize, to: url, item: id, admitted: admitted) { written in
                    for i in 0..<layout.blockIDs.count {
                        try await reader.fetch(layout, blocks: i..<(i + 1)) { idx, d in
                            try await ordered.put(idx, d)
                            try await written(Int64(d.count))
                        }
                        servedEnd = await ordered.bytesWritten
                        if servedEnd >= range.upperBound { break }
                    }
                }
                let served = 0..<servedEnd
                try h.truncate(atOffset: UInt64(servedEnd))
                try h.synchronize()
                readAhead.served(id, version: layoutVersion, range: served, size: layout.plaintextSize)
                onJournalChange?()
                return (item, served)
            }
            // report what was written (whole blocks), aligned; never an empty range for a non-empty file (78)
            // a read that follows this item's last one gets more than it asked (ReadAhead)
            let planned = readAhead.plan(id, version: layoutVersion, asked: range, size: layout.size)
            let (idx, served, variant) = Self.partialAnswer(layout, requested: planned, alignment: alignment)
            guard !idx.isEmpty else { return (item, 0..<0) } // an empty file: nothing to fetch
            let writer = BlockFileWriter(handle: h)
            let size = idx.isEmpty ? 0 : layout.ends[idx.upperBound - 1] - layout.start(ofBlock: idx.lowerBound)
            try await guardedDownload(size: size, to: url, item: id, admitted: admitted) { written in
                try await reader.fetch(layout, blocks: idx) { i, d in try await writer.write(d, at: layout.start(ofBlock: i)); try await written(Int64(d.count)) }
            }
            // The temp file ends where the served range ends (finding 83): a file longer than the range (we
            // used to make it the full size, sparse) is refused by the system with EINVAL / cannotMaterialize
            // ("extent length is not as expected", Apple developer forums thread 802063), whatever the
            // documentation says about sparse space after the range.
            try h.truncate(atOffset: UInt64(served.upperBound))
            try h.synchronize()
            readAhead.served(id, version: layoutVersion, range: served, size: layout.size)
            onJournalChange?() // the menu's download line
            let ahead = planned == range ? "" : ", read ahead to \(planned.upperBound)"
            await diagnostics.log(.info, "fetch", "partial \(r.path): asked \(range) align \(alignment), served \(served) of \(layout.size) (\(variant.rawValue))\(ahead)",
                                  public: "partial: asked \(range.lowerBound)..<\(range.upperBound), served \(served.lowerBound)..<\(served.upperBound) of \(layout.size) (\(variant.rawValue))\(ahead)")
            return (item, served)
        } catch {
            try? FileManager.default.removeItem(at: url) // review finding 35
            throw error
        }
    }

    /// How a partial fetch was answered, logged so the Mac shows which one ran (finding 83).
    public enum PartialVariant: String, Sendable { case wholeSmall = "whole file, small", wholeAsked = "whole file", range = "range" }
    /// Files up to this size are answered whole: one answer, no partial bookkeeping (finding 83).
    public static let partialWholeFileLimit: Int64 = 16 << 20

    /// The blocks to fetch and the range to report for a partial request. The temp file is cut at the
    /// end of the reported range.
    public static func partialAnswer(_ layout: FileLayout, requested: Range<Int64>, alignment: Int) -> (blocks: Range<Int>, served: Range<Int64>, variant: PartialVariant) {
        if layout.size <= partialWholeFileLimit {
            return (layout.size == 0 ? 0..<0 : 0..<layout.ends.count, 0..<layout.size, .wholeSmall)
        }
        let (idx, served) = layout.partialPlan(requested: requested, alignment: alignment)
        return (idx, served, served == 0..<layout.size ? .wholeAsked : .range)
    }

    /// At most `ThumbnailPolicy.maxInFlight` thumbnail requests at a time, however many Finder asks for
    /// (review finding 35).
    public func thumbnail(_ id: ItemID, size: Int) async throws -> Data {
        let r = try record(id)
        guard !noThumbnail.contains(r.entry.id) else { throw EngineError.notAllowed("no thumbnail") }
        let client = self.client
        do { return try await thumbnails.run { try await client.thumbnail(r.repo, path: r.path, size: size) } }
        catch SeafileError.server(let status, _) where (400..<500).contains(status) { noThumbnail.insert(r.entry.id); throw EngineError.notAllowed("no thumbnail") }
        catch SeafileError.notFound { noThumbnail.insert(r.entry.id); throw EngineError.notAllowed("no thumbnail") }
    }
    let thumbnails = AsyncLimiter(ThumbnailPolicy.maxInFlight)

    /// Name search across libraries; hits are mapped to known items (libraries are synced first if needed).
    public func search(_ query: String, limit: Int = 200) async throws -> [ProviderItem] {
        var out: [ProviderItem] = []
        var seen = Set<ItemID>() // not out.contains per record: that was O(N x limit) (review finding 59)
        // Only libraries the system has opened (they have an anchor): a search no longer loads the whole
        // tree of every library with a hit, which then stayed watched for good (finding 206). Hits in
        // libraries nobody opened are not shown until the library is opened.
        for repo in libraries.keys.sorted(by: { $0.value < $1.value }) where isVisible(repo) {
            try Task.checkCancellation() // the system invalidated the search (finding 206)
            guard try await store.anchor(repo) != nil else { continue }
            guard let hits = try? await client.searchNames(repo, query: query) else { continue }
            for h in hits {
                let p = h.path.hasSuffix("/") && h.path != "/" ? String(h.path.dropLast()) : h.path
                if let id = map.id(repo: repo, path: p), let r = map.record(id), seen.insert(id).inserted { out.append(providerItem(r)) }
                if out.count >= limit { return out }
            }
        }
        // also match names we already know locally (covers servers where search-file is unavailable)
        let q = query.lowercased()
        for r in map.allRecords where isVisible(r.repo) && r.name.lowercased().contains(q) && seen.insert(r.id).inserted {
            out.append(providerItem(r))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: pins

    public func setPinned(_ id: ItemID, _ on: Bool) async throws {
        if on { pins.insert(id) } else { pins.remove(id) }
        // children inherit: tell the system about the subtree too, in one transaction (review finding 57)
        var subtree: [ItemID] = []
        if map.record(id) != nil { subtree = map.subtree(of: id).map(\.id) }
        else if let repo = id.libraryRepo { subtree = map.allRecords.filter { $0.repo == repo }.map(\.id) }
        try await store.setPinned(id, on, subtree: subtree)
        onChange?()
    }

    // MARK: writes (journaled)

    func path(in parent: ItemID, name: String) throws -> (RepoID, String) {
        if let repo = parent.libraryRepo { return (repo, "/" + name) }
        if parent == .trash { throw EngineError.notAllowed("nothing is created in the Trash") } // finding 175
        let p = try record(parent)
        guard p.entry.isDirectory else { throw EngineError.notAllowed("parent is not a folder") }
        return (p.repo, p.path + "/" + name)
    }

    func checkWritable(_ repo: RepoID) async throws {
        guard let l = libraries[repo] else { throw EngineError.noSuchItem(.library(repo)) }
        if l.isReadOnly { throw EngineError.notAllowed("\(l.name) is read-only") }
        if isReadOnly(l) { throw EngineError.notAllowed(Self.sharedReadOnly(l.name)) }
        if l.encrypted {
            let unlocked = await isEncryptedUnlocked(repo)
            if !unlocked { throw EngineError.encryptedLibrary }
        }
    }

    static let openStates: [JournalEntry.State] = [.pending, .sent, .failed]

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// What the executor needs that the journal row doesn't carry.
    func recordUploadSession(_ opID: String, _ id: String?, _ digest: String?) async {
        do { try await store.setUploadSession(opID, id, sha256: digest) }
        catch { await diagnostics.log(.warning, "write", "could not record the upload session: \(Redact.error(error))") }
    }

    /// Whether a library ignores case in names (the fork's per-library setting, 245): from the library
    /// list when it carries the flag, else from repo info, at most every 10 minutes; false when it can't
    /// be read.
    func caseInsensitive(_ repo: RepoID) async -> Bool {
        if let c = caseFolding[repo], ContinuousClock.now - c.at < Self.fileIDRecheck { return c.on }
        let on = (try? await client.caseInsensitiveNames(repo)) ?? caseFolding[repo]?.on ?? false
        caseFolding[repo] = (on, .now)
        return on
    }

    func context(_ e: JournalEntry, mtime: Date?, failOnConflict: Bool, recursive: Bool) async -> OperationExecutor.Context {
        var c = OperationExecutor.Context(mtime: mtime)
        c.failOnConflict = failOnConflict
        c.recursive = recursive
        if e.kind == .modify, let mine = try? await store.journal(itemID: e.itemID) {
            // what our own earlier writes of this item sent or stored (finding 189)
            c.ownVersions = Set(mine.filter { $0.opID != e.opID }.flatMap { [$0.expectedFileID, $0.resultFileID].compactMap { $0 } })
        }
        if [.createFile, .modify].contains(e.kind), executor.features.uploadSessions {
            let op = e.opID
            // an early answer's upload runs with no call open: its chunks are sent detached, for the item
            // the system has (the system is told the transfer is that item's)
            let detach = e.answeredEarly ? chunkDirectory.map { DetachHint(directory: $0, itemID: e.itemID, source: e.stagedFile) } : nil
            c.uploadSession = SessionResume(entry: e, detach: detach) { [weak self] id, digest in
                await self?.recordUploadSession(op, id, digest)
            }
            let entry = e
            c.uploadSession?.abandon = { [weak self] sid in await self?.abandonSession(sid, entry) }
            let kind = e.kind.rawValue, diagnostics = self.diagnostics
            c.uploadSession?.resumed = { offset, size in
                await diagnostics.log(.info, "write", "\(kind) continues at \(offset) of \(size) bytes",
                                      public: "write \(Self.opTag(op)) \(kind) continues at \(offset) of \(size) bytes")
            }
        }
        if [.move, .createDirectory].contains(e.kind), executor.features.caseInsensitiveNames {
            c.caseInsensitive = await caseInsensitive(e.repo)
        }
        if e.kind == .moveAcross, executor.features.caseInsensitiveNames, let t = e.targetRepo {
            c.caseInsensitive = await caseInsensitive(t) // the destination library's setting decides
        }
        if e.kind == .delete, map.record(e.itemID)?.entry.isDirectory == true, let r = map.record(e.itemID) {
            var known: [String: String] = [:]
            for d in map.subtree(of: e.itemID) { known[String(d.path.dropFirst(r.path.count + 1))] = d.entry.id }
            c.knownSubtree = known
        }
        return c
    }

    /// Runs one journal entry to the end and applies the result to the map. One run per entry at a time.
    /// After an error once the request may have left (anything but a cancellation before sending), the
    /// server is asked what happened (review finding 4): a write that landed is finished, never reported
    /// as failed. A cancellation is not an attempt.
    func run(_ e0: JournalEntry, mtime: Date?, failOnConflict: Bool = false, recursive: Bool = true,
             progress: (@Sendable (Int64) -> Void)? = nil) async throws -> WriteOutcome {
        guard !executing.contains(e0.opID) else { throw EngineError.notAllowed("already running") }
        executing.insert(e0.opID)
        defer { executing.remove(e0.opID) }
        var e = await following(e0)
        // answered early, the system has the file's own date: the server gets it too, on a relaunch as well
        let mtime = mtime ?? (e.answeredEarly ? Self.modificationDate(e.stagedFile) : nil)
        e.state = .sent; e.attempts += 1; e.sends += 1; e.updated = Date()
        try await store.journalUpdate(e)
        onJournalChange?()
        // every write's start and outcome by op id and kind, no names (269c: the Mac's file creates
        // left no public line, so a create that never finished could not be told from one never made)
        await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path) sent",
                              public: "write \(Self.opTag(e.opID)) \(e.kind.rawValue) sent (attempt \(e.attempts), send \(e.sends))")
        do {
            // a write recorded before its library became read-only here (a shared library, P0) is not sent
            if let l = libraries[e.repo], isReadOnly(l) {
                throw EngineError.notAllowed(l.isReadOnly ? "\(l.name) is read-only" : Self.sharedReadOnly(l.name))
            }
            _ = await fileIDOn() // also what else the fork offers (conditional ops, 245); cached 10 minutes
            var ctx = await context(e, mtime: mtime, failOnConflict: failOnConflict, recursive: recursive)
            ctx.progress = progress
            let probe = e
            ctx.relocate = { [weak self] in await self?.relocate(probe) }
            var out: WriteOutcome
            do { out = try await stoppable(e, ctx) }
            catch ExecutorError.moved(let p) {
                // the item was renamed or moved on the server before any sync told us (finding 190b)
                await diagnostics.log(.info, "write", "\(e.path) is now \(p) on the server; the \(e.kind.rawValue) follows it")
                e.path = p; e.updated = Date()
                if let row = try? await store.journalEntry(e.opID) { e.uploadSession = row.uploadSession; e.sessionSHA256 = row.sessionSHA256 }
                try await store.journalUpdate(e)
                onJournalChange?()
                ctx.relocate = nil // once
                out = try await stoppable(e, ctx)
            }
            e.uploadSession = nil // committed: the session is spent
            try await finish(&e, out)
            await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path) done",
                                  public: "write \(Self.opTag(e.opID)) \(e.kind.rawValue) done (attempt \(e.attempts))")
            return out
        } catch {
            // an upload session recorded while this ran is kept for the retry (245)
            if let row = try? await store.journalEntry(e.opID) { e.uploadSession = row.uploadSession; e.sessionSHA256 = row.sessionSHA256 }
            if !Self.isCancellation(error), let rec = try? await recoverOwn(e), case .alreadyDone(let out) = rec {
                try await finish(&e, out)
                await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path) landed despite \(error)")
                return out
            }
            e.lastError = Redact.error(error); e.updated = Date()
            if Self.isCancellation(error) { e.attempts -= 1 } else { e.failReason = WriteFailure.of(error) }
            let final = Self.isFinal(error)
            e.state = (e.attempts >= 5 || final) ? .failed : .pending
            if final, error is ExecutorError { e.state = error as? ExecutorError == .serverVersionConflict ? .cancelled : .failed }
            if e.state == .cancelled { try await closed(e, removeStaged: true) } else { try await store.journalUpdate(e); onJournalChange?() }
            await diagnostics.log(.info, "write", "\(e.kind.rawValue) \(e.path) \(e.state.rawValue)",
                                  public: "write \(Self.opTag(e.opID)) \(e.kind.rawValue) \(e.state.rawValue): \(Redact.code(error))\(e.failReason.map { " (\($0.rawValue))" } ?? "")")
            if e.state == .failed {
                // the journal row is the Needs a look row; no second (conflict) row for the same failure (finding 200)
                await diagnostics.log(.error, "write", "gave up on \(e.kind.rawValue) \(e.path): \(error); local copy kept")
            }
            throw error
        }
    }

    /// The executor's run of one entry, as its own task recorded in `running`: cancelled when the caller
    /// is, and by `dropCreate` (finding 246), whichever task called run (a create, or recovery after a
    /// relaunch).
    func stoppable(_ e: JournalEntry, _ ctx: OperationExecutor.Context) async throws -> WriteOutcome {
        let executor = self.executor
        let t = Task { try await executor.execute(e, ctx) }
        running[e.opID] = t
        defer { running[e.opID] = nil }
        return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
    }

    /// The entry, aimed at where its item is now. A rename or move on the server since the entry was
    /// recorded moved the record (sync): the write follows it rather than going to the old name, where it
    /// brought the old file back and left the renamed one without a record (finding 190). An item parked
    /// by an interrupted move of ours keeps the recorded path: the move finds its parking name itself.
    func following(_ e0: JournalEntry) async -> JournalEntry {
        var e = e0
        guard [.modify, .delete, .move, .moveAcross].contains(e.kind), let r = map.record(e.itemID), r.repo == e.repo,
              nfc(r.path) != nfc(e.path), !r.name.hasPrefix(".sfp-moving-") else { return e }
        await diagnostics.log(.info, "write", "\(e.path) is now \(r.path) on the server; the \(e.kind.rawValue) follows it")
        e.path = r.path
        return e
    }

    /// Where an item whose recorded path is empty on the server is now (finding 190b: a write queued
    /// offline ran before any sync saw the rename, so it re-created the old name or deleted nothing).
    /// The fork's file id answers directly; otherwise the library is synced and the map asked. nil:
    /// gone, or not found.
    func relocate(_ e: JournalEntry) async -> String? {
        if await fileIDOn(), let u = try? await store.serverID(e.itemID) {
            switch try? await client.resolveFileID(u, repo: e.repo) {
            case .live(let r, let p, let dir)? where r == e.repo && dir == (map.record(e.itemID)?.entry.isDirectory ?? dir): return p
            case .deleted?: return nil
            default: break
            }
        }
        _ = try? await sync(e.repo)
        guard let r = map.record(e.itemID), r.repo == e.repo, nfc(r.path) != nfc(e.path), !r.name.hasPrefix(".sfp-moving-") else { return nil }
        return r.path
    }

    /// The server's answer to "did this write land?", minus one it can't vouch for (finding 193): a
    /// keep-both copy at a path the map already gives another item is that item, not our copy.
    func recoverOwn(_ e: JournalEntry) async throws -> OperationExecutor.Recovery {
        let rec = try await executor.recover(e, relocate: { [weak self] in await self?.relocate(e) })
        if case .alreadyDone(.keptBoth(_, let copyPath, _)) = rec, let other = map.id(repo: e.repo, path: copyPath), other != e.itemID {
            await diagnostics.log(.info, "recover", "\(copyPath) has the same content but is another item; \(e.path) is sent again")
            return .retry
        }
        return rec
    }

    /// Another item in the same folder whose name differs only in case (finding 196).
    func caseTwin(of r: ItemRecord) -> ItemRecord? {
        let key = Self.caseKey(r.name)
        return map.children(of: r.parent).first { $0.id != r.id && Self.caseKey($0.name) == key }
    }
    static func caseKey(_ name: String) -> String { nfc(name).folding(options: [.caseInsensitive], locale: nil) }

    /// Whether `newName` only makes room for a case twin: the twin's name or the item's own in other case,
    /// or either with " <number>" before the extension, as a system resolving a collision names it.
    static func looksLikeCollisionRename(_ newName: String, of name: String, twin: String) -> Bool {
        let n = caseKey(newName)
        for base in [name, twin] {
            if n == caseKey(base) { return true }
            let (b, ext) = ConflictNamer.split(caseKey(base))
            let tail = ext.map { "." + $0 } ?? ""
            guard n.hasPrefix(b + " "), n.hasSuffix(tail) else { continue }
            let mid = n.dropFirst(b.count + 1).dropLast(tail.count)
            if !mid.isEmpty, mid.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        }
        return false
    }

    /// Whether the commit last synced to is gone from the server (finding 192). Asked after a delta from it
    /// fails: Seafile answers the fs-id-list for an unknown client head with a bare 500, the commit
    /// itself with a 404 (measured on the scratch server, stock 13.0).
    func anchorMissing(_ repo: RepoID, _ known: ObjectID) async throws -> Bool {
        do { _ = try await client.commit(repo, known); return false }
        catch SeafileError.notFound { return true }
    }

    /// The server no longer has a commit or folder object the sync started from (finding 192).
    static func historyGone(_ error: any Error) -> Bool {
        switch error {
        case SeafileError.notFound, SeafileError.corrupt: return true
        default: return false
        }
    }

    /// Errors no retry can fix.
    static func isFinal(_ error: any Error) -> Bool {
        switch error {
        case ExecutorError.serverVersionConflict, ExecutorError.directoryNotEmpty: return true
        case SeafileError.forbidden: return true
        // what a retry can't fix (quota, read-only, a name refused, too large) fails at once, into Needs
        // a look (finding 247: quota stayed pending, each system retry a new create, never a row)
        case _ where !WriteFailure.of(error).retryHelps: return true
        default: return false
        }
    }

    /// An entry left the open states: clear what it held (reservation, expected id, staged copy) and
    /// derive the item's dirty mark from the entries still open (review finding 4). The entry's final row
    /// is written in the same transaction as the items (review finding 32).
    func closed(_ e: JournalEntry, removeStaged: Bool) async throws {
        try? await store.dropUploadLease(e.opID) // whoever held it: the write is over
        // closed with a session still open on the server (a commit clears it): it is dropped there
        if e.state != .done, let sid = e.uploadSession { await abandonSession(sid, e) }
        if e.kind == .createFile || e.kind == .createDirectory { map.release(repo: e.repo, path: e.path) }
        map.unexpect(e.itemID, fileID: e.expectedFileID)
        let stillOpen = try await store.journal(states: Self.openStates).contains { $0.itemID == e.itemID && $0.opID != e.opID }
        map.markDirty(e.itemID, stillOpen)
        try await persist(journal: [e])
        if removeStaged, let f = e.stagedFile { try? FileManager.default.removeItem(atPath: f) }
        if early[e.itemID]?.opID == e.opID {
            // answered early: the system hears how it ended through the working set, uploaded (the item as
            // the server has it) or gone (dropped, or merged into another item)
            early[e.itemID] = nil
            try? await store.logChange(e.itemID)
        }
    }

    func finish(_ e: inout JournalEntry, _ out: WriteOutcome) async throws {
        let isCreate = e.kind == .createFile || e.kind == .createDirectory
        switch out {
        case .done(let p, let entry), .doneRescued(let p, let entry, _):
            switch e.kind {
            case .delete:
                map.removeLocal(e.itemID)
            case .move:
                map.moveLocal(e.itemID, toPath: p)
                if let entry { map.setEntry(e.itemID, entry) }
            case .moveAcross:
                if let tRepo = e.targetRepo { map.moveAcross(e.itemID, toRepo: tRepo, toPath: p) }
                if let entry { map.setEntry(e.itemID, entry) }
            default:
                if isCreate, let other = map.id(repo: e.repo, path: p), other != e.itemID, map.record(e.itemID) == nil {
                    // merged into what was already there and known (a folder, or the same content): the
                    // created item is that one; the system is told its id (createItem returns it)
                    if let entry { map.setEntry(other, entry) }
                    e.resultName = other.raw
                } else if map.record(e.itemID) == nil, let entry {
                    map.adopt(e.itemID, repo: e.repo, path: p, entry: entry)
                } else {
                    if let entry { map.setEntry(e.itemID, entry) }
                    if map.record(e.itemID)?.path != p { map.moveLocal(e.itemID, toPath: p) }
                }
            }
            e.state = .done
            e.resultFileID = entry?.id
            if case .doneRescued(_, _, let theirs) = out {
                // one Needs a Look item per version put back (finding 153), never twice for the same copy
                let open = try await store.openConflicts()
                for t in theirs where !open.contains(where: { $0.repo == e.repo && $0.copyPath.map(nfc) == nfc(t) }) {
                    try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: e.repo, path: e.path, copyPath: t, reason: .savedElsewhere))
                    await diagnostics.log(.warning, "write", "\(e.path) was saved elsewhere at the same moment; that version is kept as \(t)")
                }
                await conflictsChanged()
            }
        case .keptBoth(let serverEntry, let copyPath, let copyEntry):
            // our item is now the copy (it holds our content); the server's version keeps the name and
            // reaches the system as a new item (or the item already known there)
            if map.record(e.itemID) == nil, let copyEntry { map.adopt(e.itemID, repo: e.repo, path: copyPath, entry: copyEntry) }
            else { map.moveLocal(e.itemID, toPath: copyPath); if let copyEntry { map.setEntry(e.itemID, copyEntry) } }
            if isCreate { map.release(repo: e.repo, path: e.path) }
            if let serverEntry, map.id(repo: e.repo, path: e.path) == nil {
                let (dir, _) = OperationExecutor.split(e.path)
                map.adopt(.mint(), repo: e.repo, path: OperationExecutor.join(dir, serverEntry.name), entry: serverEntry)
            }
            try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: e.repo, path: e.path, copyPath: copyPath,
                                                       reason: isCreate ? .nameTaken : .editedOnBoth)); await conflictsChanged()
            await diagnostics.log(.warning, "write", "kept both: \(e.path) and \(copyPath)")
            e.state = .conflict
            e.resultName = copyPath
        case .deleteRefused(let serverEntry):
            if let serverEntry { map.setEntry(e.itemID, serverEntry) }
            try await store.logChange(e.itemID) // the system must see the item again
            await diagnostics.log(.warning, "write", "did not delete \(e.path): it was changed elsewhere",
                                  public: "delete \(Self.opTag(e.opID)) not done: changed on the server since; shown in Needs a look")
            try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: e.repo, path: e.path, copyPath: nil, reason: .deleteRefused))
            await conflictsChanged()
            e.state = .conflict
        }
        e.updated = Date()
        try await closed(e, removeStaged: true)
        onChange?()
    }

    /// Records a new write. Older open entries for the same item (or, for creates, the same path) are
    /// superseded first (review finding 4): one that may have landed is settled from the server, the
    /// rest are cancelled and their staged copies removed, so nothing stale replays later.
    /// `keeping`: open entries of the item left as they are (an edit held by Pause that a move goes
    /// ahead of; followMove aims it at the new path afterwards).
    func begin(_ e: JournalEntry, keeping: Set<String> = []) async throws {
        let isCreate = e.kind == .createFile || e.kind == .createDirectory
        func related(_ old: JournalEntry) -> Bool {
            guard !keeping.contains(old.opID) else { return false }
            return old.itemID == e.itemID
                || (isCreate && (old.kind == .createFile || old.kind == .createDirectory) && old.repo == e.repo && nfc(old.path) == nfc(e.path))
        }
        // One write per item at a time (finding 191): a write of the same item that is running now is
        // waited for, so this one starts from what it left (and never races it to the same name).
        while try await store.journal(states: Self.openStates).contains(where: { executing.contains($0.opID) && related($0) }) {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        var superseded: [JournalEntry] = []
        for var old in try await store.journal(states: Self.openStates) where !executing.contains(old.opID) {
            guard related(old) else { continue }
            // Sent, or run before (a cancellation after the commit leaves it pending): ask the server
            // whether it landed (findings 4, 189)
            if old.state == .sent || old.attempts > 0 || old.lastError != nil, let rec = try? await recoverOwn(old), case .alreadyDone(let out) = rec {
                try await finish(&old, out)
                continue
            }
            if old.state == .sent, old.kind == .move || old.kind == .moveAcross {
                // a move that was under way may have parked the item under a temporary name: finish it
                // rather than cancel it, which left the item there (finding 195)
                do { try await resume(old) } catch { await diagnostics.log(.warning, "write", "finishing an earlier move of \(old.path): \(Redact.error(error))") }
                // finished, or still open because it could not finish now: never cancelled under the new write
                continue
            }
            old.state = .cancelled; old.lastError = "superseded by \(e.opID)"; old.updated = Date()
            if let sid = old.uploadSession { await abandonSession(sid, old); old.uploadSession = nil }
            if old.kind == .createFile || old.kind == .createDirectory { map.release(repo: old.repo, path: old.path) }
            map.unexpect(old.itemID, fileID: old.expectedFileID)
            superseded.append(old)
        }
        if isCreate { map.reserve(e.itemID, repo: e.repo, path: e.path) }
        map.expect(e.itemID, fileID: e.expectedFileID)
        map.markDirty(e.itemID)
        // the new entry, the ones it supersedes and the dirty mark: one transaction (review finding 32)
        try await persist(journal: superseded + [e])
        for old in superseded where early[old.itemID]?.opID == old.opID {
            early[old.itemID] = nil // answered early and superseded: the item is what the new write says
            try? await store.logChange(old.itemID)
        }
        for old in superseded { if let f = old.stagedFile, f != e.stagedFile { try? FileManager.default.removeItem(atPath: f) } }
    }

    /// The item a finished create stands for: ours, or the one already there we merged into.
    func createdItem(_ id: ItemID, opID: String) async throws -> ProviderItem {
        if let i = item(id) { return i }
        if let other = try await store.journalEntry(opID)?.resultName, let i = item(ItemID(raw: other)) { return i }
        throw EngineError.noSuchItem(id)
    }

    private struct ImportParent: Hashable {
        let repo: RepoID
        let path: Data // Server paths are byte-sensitive, unlike Swift String equality.
    }
    private var importListings: [ImportParent: Task<[ListedEntry], any Error>] = [:]

    // Share only an outstanding parent read, never a completed answer or a claim.
    private func importListing(_ repo: RepoID, path: String) async throws -> [ListedEntry] {
        let key = ImportParent(repo: repo, path: Data(path.utf8))
        if let task = importListings[key] { return try await task.value }
        let task = Task {
            defer { importListings[key] = nil }
            return try await client.listEntries(repo, path: path)
        }
        importListings[key] = task
        return try await task.value
    }

    private func liveFolder(_ record: ItemRecord) async throws -> Bool {
        let parentPath = String(record.path.prefix(upTo: record.path.lastIndex(of: "/")!))
        let entries: [ListedEntry]
        do { entries = try await importListing(record.repo, path: parentPath.isEmpty ? "/" : parentPath) }
        catch SeafileError.notFound { return false }
        let matches = entries.filter { $0.dirent.name == record.name }
        guard matches.count == 1, let remote = matches.first, remote.dirent.isDirectory else { return false }
        // Directory hashes change with children. A known stable UUID, unlike the hash,
        // must still be present and identical; stock servers have no binding to check.
        guard let known = try await store.serverID(record.id) else { return true }
        return remote.serverID == known
    }

    /// Creates a file or folder. `stagedFile` is our own copy of the content (moved into the staging area by
    /// the caller); it is deleted once the server has it. Returns the item; its name may differ if the server
    /// kept both, and its id may be that of an item already there (same content, or a folder merged into).
    ///
    /// Idempotent across a crash (finding 81): `template` is createItem's template identifier, which the
    /// system keeps when it replays the call after a kill. A replay of a create the journal still holds (or
    /// finished within `replayWindow`) gets that create's item back instead of a second upload or a
    /// keep-both copy; so does the same content at the same name without a template.
    /// `systemPackage`: for a directory, whether the system hands it over as a package (its type conforms
    /// to com.apple.package, or contents came). False keeps it a folder whatever its name (259); nil: not
    /// said (tests, older callers), the name decides.
    /// `background`: a file of at least `UploadPolicy.backgroundThreshold` is journalled and answered at
    /// once, as not yet uploaded (`hasLocalChanges`), and sent in the background ("Large uploads and
    /// cancellation", ARCHITECTURE.md); `progress` keeps counting its bytes.
    /// `mayAlreadyExist` permits initial read-only folder adoption; a replay can prove ownership instead.
    public func create(in parent: ItemID, name: String, isDirectory: Bool, stagedFile: String?, mtime: Date?,
                       template: String? = nil, systemPackage: Bool? = nil, mayAlreadyExist: Bool = false, background: Bool = false,
                       progress: (@Sendable (Int64) -> Void)? = nil) async throws -> ProviderItem {
        // paused: a file is journalled and answered early, and sent after Resume (createItem); never an
        // error the system takes as an outage (it would hold every read too, 081c225)
        let made = try await createItem(in: parent, name: name, isDirectory: isDirectory, stagedFile: stagedFile, mtime: mtime,
                                        template: template, mayAlreadyExist: mayAlreadyExist,
                                        packageWithoutContents: isDirectory && stagedFile == nil && systemPackage == true,
                                        background: background, progress: progress)
        // the system hands a folder we keep as plain over as a package now: it is one again (269, the
        // filled photoslibrary after the 268 re-import), so its type and fetch follow the system
        if isDirectory, systemPackage == true, stagedFile != nil, plainFolders.remove(made.id) != nil {
            try? await store.setMeta(Self.plainFoldersKey, plainFolders.map(\.raw).sorted().joined(separator: ","))
            try? await store.logChanges([made.id])
            await clearStuckFolder(made.id.raw)
            await diagnostics.log(.info, "write", "\(made.path): handed over as a package now",
                                  public: "create of \(made.id.raw): the system hands it over as a package now; answered as one")
            return item(made.id) ?? made
        }
        guard isDirectory, systemPackage == false, made.repo != nil, made.id.libraryRepo == nil, isPackageName(name) else { return made }
        await notePlainFolder(made.id)
        await diagnostics.log(.info, "write", "\(made.path): a folder as the system made it, not a package",
                              public: "create of \(made.id.raw): kept a folder as the system made it (name looks like a package)")
        return item(made.id) ?? made
    }

    func createItem(in parent: ItemID, name: String, isDirectory: Bool, stagedFile: String?, mtime: Date?,
                    template: String?, mayAlreadyExist: Bool = false, packageWithoutContents: Bool = false, background: Bool = false,
                    progress: (@Sendable (Int64) -> Void)?) async throws -> ProviderItem {
        // The staged copy is ours from the call: removed on every throw before the journal holds it
        // (findings 49, 70), the top-level and junk refusals included.
        var journaled = false
        defer { if !journaled, let f = stagedFile { try? FileManager.default.removeItem(atPath: f) } }
        // .DS_Store, ._* and the like stay on this Mac (review finding 42)
        if NameRules.isJunk(name) { throw EngineError.excludedFromSync }
        // a refusal recorded for this create (252) is over: it goes now, or is refused and noted again
        let refusalKey = Refusal.createKey(template: template, parent: parent, name: name)
        await clearRefusals([refusalKey])
        if isDirectory { // uploads take such names, stock too (243)
            do { try await checkNameAccepted(name) } catch {
                let place = try? path(in: parent, name: name)
                await noteRefusal(Refusal(key: refusalKey, why: .nameRefused, library: place.flatMap { libraries[$0.0]?.name } ?? "",
                                          path: place?.1 ?? "/\(name)", itemID: template))
                throw error
            }
        }
        if parent == .root {
            if isDirectory, stagedFile == nil {
                // a library of that name is already there (a re-import, finding 82, or a replay): merge into it,
                // as a folder create does, never a second library of the same name
                if let lib = visibleLibraries.first(where: { nfc($0.name) == nfc(name) }), let i = item(.library(lib.id)) { return i }
                // A new folder at the domain root creates a new Seafile library.
                let repoID = try await client.createLibrary(name: name)
                _ = try? await refreshLibraries()
                if libraries[repoID] == nil {
                    let lib = Library(id: repoID, name: name, type: "repo", permission: "rw", encrypted: false,
                                      mtime: Int64(Date().timeIntervalSince1970))
                    libraries[repoID] = lib
                    try? await store.saveLibraries(Array(libraries.values))
                    try? await store.logChanges([.library(repoID)])
                    onChange?()
                }
                await diagnostics.log(.info, "write", "created library at the top level: \(name) (\(repoID.value))")
                guard let created = item(.library(repoID)) else { throw EngineError.noSuchItem(.library(repoID)) }
                return created
            }
            // Loose files (or packages with contents) are refused at the top level: only libraries live here.
            await diagnostics.log(.info, "write", "refused at the top level: file")
            // the row's Show in Finder asks for the system's own identifier (the template)
            await noteRefusal(Refusal(key: refusalKey, why: .topLevel, library: "", path: "/\(name)", itemID: template))
            throw EngineError.notAllowed(RootContainer.addRefusal)
        }
        let (repo, path) = try path(in: parent, name: name)
        // During reimport the system can replay a server folder as a local create.
        // This is a lookup, never a write. Don't adopt files, packages, ambiguous
        // templates, or stale mappings. Protect adopted trees even if writes are enabled later.
        if isDirectory, stagedFile == nil, let library = libraries[repo], isReadOnly(library) {
            let refusal = EngineError.notAllowed(library.isReadOnly ? "\(library.name) is read-only" : Self.sharedReadOnly(library.name))
            guard !library.encrypted, !packageWithoutContents, !isPackageName(name),
                  let template, !template.isEmpty,
                  let id = map.id(repo: repo, path: path), let record = map.record(id),
                  record.entry.isDirectory, record.path == path, record.parent == parent,
                  !ReimportMatch.isOurs(template) || template == id.raw,
                  item(id)?.hasLocalChanges == false else { throw refusal }
            let owner = try await store.owner(id.raw)
            guard owner.map({ $0.template == template }) ?? (mayAlreadyExist || template == id.raw),
                  try await liveFolder(record), !Task.isCancelled,
                  map.record(id) == record, item(id)?.readOnly == true,
                  try await claimAdoption(id, template: template),
                  map.id(repo: repo, path: path) == id, map.record(id) == record,
                  let matched = item(id), matched.readOnly, matched.isDirectory, !matched.hasLocalChanges else {
                throw refusal
            }
            return matched
        }
        try await checkWritable(repo)
        let id = ItemID.mint()
        var expected: ObjectID?
        if !isDirectory, let f = stagedFile { expected = try await ContentHasher().hashInBackground(try FileSource(url: URL(fileURLWithPath: f))).fileID }
        if let x = expected, await declined(repo, path, x) {
            await diagnostics.log(.info, "write", "\(path): not uploaded (Don't Upload was chosen for this version)")
            throw EngineError.excludedFromSync
        }
        if let prior = try await replayed(repo: repo, path: path, isDirectory: isDirectory, expected: expected, template: template) {
            // the reason in the clear, so the Mac can tell which item it was (257)
            let why = isDirectory ? "same template and path" : "same content and path"
            // a template whose item no longer holds the id (269): the system gave it to another of its
            // items, so this is a leftover. Without contents it is kept on this Mac only, for good.
            // conservative (269b): unless this template provably holds the id, a filled folder is never
            // answered to a create that brings nothing
            if isDirectory, stagedFile == nil, let template,
               await mustNotAnswer(prior.id, template: template, packageWithoutContents: packageWithoutContents) {
                try await leftover(template, repo: repo, path: path, heldBy: prior.id)
            }
            if isDirectory, let f = stagedFile, PackageTree.isPackage(f), let pr = map.record(prior.id), pr.entry.isDirectory {
                // the repeat brings the package's contents: they go into the item, whatever an earlier call
                // left there (257: "the existing item kept" settled a package on an empty folder)
                _ = try await executor.putPackage(repo, path: pr.path, local: URL(fileURLWithPath: f), prune: false)
                _ = try? await sync(repo)
                await diagnostics.log(.info, "write", "\(path): same create again, with the package's contents: sent into it",
                                      public: "create repeated by the system with package contents (\(why)); tree sent into \(prior.id.raw)")
                await noteOwner(prior.id, template: template, kind: .contents)
                return item(prior.id) ?? prior
            }
            await diagnostics.log(.info, "write", "\(path): same create again, the existing item kept",
                                  public: "create repeated by the system (\(why)); the existing item \(prior.id.raw) kept")
            if let template, await recordedOwner(of: prior.id) == nil {
                // allowed by mustNotAnswer: an empty folder, or a plain folder from before 269. Given with
                // nothing while its folder has files, it is "adopted": its delete is held (269c).
                var adopted = false
                if isDirectory, stagedFile == nil, let r = map.record(prior.id) { adopted = await hasFiles(r) }
                await noteOwner(prior.id, template: template, kind: adopted ? .adopted : (isDirectory && stagedFile == nil ? .made : .contents))
            }
            return prior
        }
        // the folder already at that path, for a create that brings nothing (269b): the same rule, so a
        // template the journal never saw is not given a filled folder either
        if isDirectory, stagedFile == nil, let template, let there = map.id(repo: repo, path: path),
           await mustNotAnswer(there, template: template, packageWithoutContents: packageWithoutContents) {
            try await leftover(template, repo: repo, path: path, heldBy: there)
        }
        var e = JournalEntry(kind: isDirectory ? .createDirectory : .createFile, itemID: id, repo: repo, path: path,
                             stagedFile: stagedFile, expectedFileID: expected)
        e.templateID = template
        // a large file is answered now and sent in the background: only a plain file, at a name nothing
        // known holds (else the answer could not be exact: a keep-both name, or another item's id)
        let size = stagedFile.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value } ?? 0
        e.answeredEarly = background && !isDirectory && stagedFile != nil && !PackageTree.isPackage(stagedFile)
            && UploadPolicy.answersEarly(size: size, threshold: paused ? 0 : backgroundThreshold) && map.id(repo: repo, path: path) == nil
        // paused: only what can wait in the journal goes; a package or a file at a taken name is refused
        if paused, stagedFile != nil, !e.answeredEarly { throw EngineError.paused }
        try await begin(e)
        journaled = true
        if e.answeredEarly {
            await startEarly(e, mtime: mtime, progress: progress)
            await noteOwner(id, template: template, kind: .contents)
            return try item(id).orThrow(EngineError.noSuchItem(id))
        }
        let out: WriteOutcome
        do { out = try await run(e, mtime: mtime, progress: progress) }
        catch where Self.isCancellation(error) {
            // The system cancelled the create (the file was deleted or replaced here meanwhile). Left
            // pending, recovery uploaded it later and the deleted file came back (finding 210): settle it
            // now, outside the cancelled task, and keep it only if the server already has it.
            let opID = e.opID
            _ = await Task { await self.settleCancelledCreate(opID) }.value
            throw error
        }
        switch out {
        case .done, .keptBoth, .doneRescued:
            let made = try await createdItem(id, opID: e.opID)
            // the system's item for this template holds it now (269); a folder create that brought nothing
            // and was answered with a folder that already had files is "adopted" (269c)
            var adopted = false
            if isDirectory, stagedFile == nil, made.id != id, let r = map.record(made.id) { adopted = await hasFiles(r) }
            await noteOwner(made.id, template: template, kind: adopted ? .adopted : (stagedFile != nil ? .contents : .made))
            return made
        case .deleteRefused: throw EngineError.notAllowed("unexpected")
        }
    }

    /// A directory create kept on this Mac only, for good: `id`'s folder has files and this template does
    /// not provably hold it (269, 269b). A Needs a look row; its delete stays local (dropCreate).
    func leftover(_ template: String, repo: RepoID, path: String, heldBy id: ItemID) async throws -> Never {
        let holder = await recordedOwner(of: id)?.template ?? "none recorded"
        await noteLeftover(Leftover(template: template, library: libraries[repo]?.name ?? repo.value, path: path,
                                    heldBy: id.raw, date: Date()))
        await diagnostics.log(.warning, "write", "\(path): a second local item for \(id.raw)'s folder; kept on this Mac only",
                              public: "create of \(template): \(id.raw) is held by another item (\(holder)); kept on this Mac only")
        throw EngineError.excludedFromSync
    }

    /// A create the system cancelled: done if it landed on the server (it is there; nothing of the
    /// person's is deleted), otherwise cancelled and its staged copy removed, so no recovery sends it
    /// later. A replay of the create by the system starts afresh (finding 210).
    /// Also an edit (modify) the system cancelled before it was answered (a): settled the same way, so
    /// recovery never sends it after the system gave up on it; the system sends it again itself.
    /// `failedToo`: a write that gave up is closed as well (the person deleted its item).
    @discardableResult
    func settleCancelledCreate(_ opID: String, why: String = "cancelled by the system", failedToo: Bool = false) async -> DroppedCreate {
        guard !shutDown, !settling.contains(opID), var e = try? await store.journalEntry(opID),
              e.state == .pending || e.state == .sent || (failedToo && e.state == .failed),
              [.createFile, .createDirectory, .modify].contains(e.kind), !executing.contains(opID) else { return .none }
        settling.insert(opID)
        defer { settling.remove(opID) }
        if let rec = try? await recoverOwn(e), case .alreadyDone(let out) = rec {
            try? await finish(&e, out)
            // the public line carries the op id only, no names (VERIFY checks read it, 246c)
            await diagnostics.log(.info, "write", "\(e.path): \(e.kind.rawValue) \(why) after it landed; kept",
                                  public: "\(e.kind == .modify ? "modify" : "create") \(Self.opTag(opID)) \(why) after it landed; kept")
            return .landed(e.itemID)
        }
        // an upload session the server holds for it goes too: its bytes are never committed (246)
        if let sid = e.uploadSession {
            await abandonSession(sid, e)
            e.uploadSession = nil
        }
        e.state = .cancelled; e.lastError = why; e.updated = Date()
        try? await closed(e, removeStaged: true)
        let what = e.kind == .modify ? "modify" : "create"
        await diagnostics.log(.info, "write", "\(e.path): \(what) \(why); not sent", public: "\(what) \(Self.opTag(opID)) \(why); not sent")
        return .notSent
    }
    static func opTag(_ opID: String) -> String { String(opID.prefix(12)) }

    public enum DroppedCreate: Sendable, Equatable {
        case none            // no create of that item is open: nothing to do
        case notSent         // stopped before the server had it; nothing is on the server
        case landed(ItemID)  // the server had it already: the caller deletes or trashes it as asked
    }

    /// The person deleted, or moved to the Trash, a file whose create had not finished (VERIFY 132,
    /// finding 246). The system knows the item only by the create's template identifier then, and asks
    /// again with that one (a create into the Trash, or a delete). The running upload is stopped (no more
    /// bytes, no commit), its upload session dropped on the server, and the create closed. A create the
    /// server finished first is reported as landed, for the caller to delete as asked.
    public func dropCreate(template: String) async -> DroppedCreate {
        await clearRefusals([template]) // a refused create the person deleted (252)
        // a leftover, or a template whose item no longer holds the id it was answered with (269): its delete
        // stays on this Mac; the server folder belongs to another item
        if await leftovers().contains(where: { $0.template == template }) {
            await clearLeftover(template)
            await diagnostics.log(.info, "write", "delete of leftover \(template): local only",
                                  public: "delete of \(template): a leftover with nothing of its own on the server; local only")
            return .none
        }
        guard let entries = try? await store.journal(templateID: template) else { return .none }
        var result = DroppedCreate.none
        for e in entries where [.createFile, .createDirectory].contains(e.kind) {
            switch e.state {
            case .pending, .sent, .failed:
                // a create that gave up stays the system's to retry, unless it was answered early (the
                // system thinks it done): then the person's delete closes it
                if e.state == .failed, !e.answeredEarly { break }
                switch await stop(e.opID) {
                case .notSent: if result == .none { result = .notSent }
                case .landed: if await holds(template, e) { result = .landed(e.itemID) }
                case .none: break
                }
            case .done where Date().timeIntervalSince(e.updated) < Self.replayWindow:
                if result == .none, map.record(e.itemID) != nil, await holds(template, e) { result = .landed(e.itemID) }
            default: break
            }
        }
        return result
    }

    /// Whether `template`'s item still holds the id its create `e` was answered with (269). Another
    /// template holding it: the delete is local only, with a public line.
    func holds(_ template: String, _ e: JournalEntry) async -> Bool {
        let id = e.resultName.map { ItemID(raw: $0) } ?? e.itemID
        guard let holder = await owner(of: id), holder != template else { return true }
        await diagnostics.log(.info, "write", "delete of \(template): \(id.raw) is held by another item; local only",
                              public: "delete of \(template): \(id.raw) is held by another item (\(holder)); local only")
        return false
    }

    /// How long a finished create still answers a replay of itself that carries no template (finding 81).
    static let replayWindow: TimeInterval = 15 * 60

    /// The item an earlier create of the same thing made, finishing that create first if the journal still
    /// holds it (a recovery running it is waited for). nil: nothing to reuse, create as usual.
    func replayed(repo: RepoID, path: String, isDirectory: Bool, expected: ObjectID?, template: String?) async throws -> ProviderItem? {
        let kind: JournalEntry.Kind = isDirectory ? .createDirectory : .createFile
        let usable: Set<JournalEntry.State> = [.pending, .sent, .done]
        func same(_ c: JournalEntry) -> Bool {
            c.kind == kind && c.repo == repo && nfc(c.path) == nfc(path) && (isDirectory || (expected != nil && c.expectedFileID == expected))
        }
        var candidates: [JournalEntry] = []
        var byTemplate = Set<String>()
        if let template {
            let t = try await store.journal(templateID: template).filter { usable.contains($0.state) && same($0) }
            candidates += t; byTemplate.formUnion(t.map(\.opID))
        }
        if !isDirectory, expected != nil {
            let now = Date()
            candidates += try await store.journal(states: [.pending, .sent, .done]).reversed()
                .filter { same($0) && ($0.state != .done || now.timeIntervalSince($0.updated) < Self.replayWindow) }
        }
        var seen = Set<String>()
        for c in candidates where seen.insert(c.opID).inserted {
            // a recovery (or the original call) is running it now: wait for it rather than race it
            while executing.contains(c.opID) {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard var cur = try await store.journalEntry(c.opID) else { continue }
            if cur.state == .pending || cur.state == .sent {
                try? await resume(cur)
                guard let again = try await store.journalEntry(c.opID) else { continue }
                cur = again
            }
            guard cur.state == .done, let i = try? await createdItem(cur.itemID, opID: cur.opID) else { continue }
            // matched by content only: the item must still be where that create put it, or this is a new
            // file that happens to be the same (dropped again after a rename: finding 194)
            if !byTemplate.contains(cur.opID), i.repo != repo || nfc(i.path) != nfc(path) { continue }
            return i
        }
        return nil
    }

    /// The item already at `name` in `parent`, for a re-import that brings no content (Apple: createItem
    /// with mayAlreadyExist and no URL): matched by name, as there is no local content to lose. nil: none,
    /// and the system then drops its empty local copy.
    public func existing(in parent: ItemID, name: String, isDirectory: Bool) throws -> ProviderItem? {
        if parent == .root {
            guard isDirectory, let lib = visibleLibraries.first(where: { nfc($0.name) == nfc(name) }) else { return nil }
            return item(.library(lib.id))
        }
        let (repo, path) = try path(in: parent, name: name)
        guard let id = map.id(repo: repo, path: path), let i = item(id), i.isDirectory == isDirectory else { return nil }
        return i
    }

    /// New content for a file. `baseContentVersion` is the version the system edited (from the item it
    /// gave us). With `failOnConflict` (macOS 26) a server version other than the base is reported
    /// (`ExecutorError.serverVersionConflict`) instead of keeping both; nothing is written then.
    /// `background`: a file of at least `UploadPolicy.backgroundThreshold` is answered as soon as it is
    /// journalled (Apple: modifyItem may complete before the upload finishes) and sent in the background;
    /// never with `failOnConflict`, whose conflict must be the call's answer.
    public func modifyContents(_ id: ItemID, baseContentVersion: Data?, stagedFile: String, mtime: Date?, failOnConflict: Bool = false,
                               background: Bool = false, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> ProviderItem {
        var journaled = false
        defer { if !journaled { try? FileManager.default.removeItem(atPath: stagedFile) } }
        if trashKid(id) != nil { throw EngineError.notAllowed(TrashChild.readOnlyReason) } // finding 171
        // new content for a create answered early that has not landed: it is sent instead; an edit
        // answered early ends first (one write per item)
        if early[id] != nil, map.record(id) == nil, let restarted = try await retargetEarly(id, stagedFile: stagedFile) {
            journaled = true
            return restarted
        }
        try await waitForEarly(id)
        if await junkWrite(id, "edit") { throw EngineError.excludedFromSync } // P0
        let r = try record(id)
        try await checkWritable(r.repo)
        if r.entry.isDirectory, PackageTree.isPackage(stagedFile) {
            // a package edited (TextEdit saving an .rtfd): its tree goes to the folder, what it no longer
            // has to the library trash (finding 250)
            let e = JournalEntry(kind: .modifyPackage, itemID: id, repo: r.repo, path: r.path, stagedFile: stagedFile)
            try checkRunning() // a package's tree goes in the call: refused while paused
            try await begin(e)
            journaled = true
            _ = try await run(e, mtime: mtime, progress: progress)
            return try item(id).orThrow(EngineError.noSuchItem(id))
        }
        guard !r.entry.isDirectory, let base = ObjectID(r.entry.id) else { throw EngineError.notAllowed("not a file") }
        if let b = baseContentVersion, b != r.contentVersion {
            // the system edited an older version than the one we know: the base check keeps both
            await diagnostics.log(.warning, "write", "\(r.path): edited an older version")
        }
        let baseID = baseContentVersion.flatMap { ObjectID(String(decoding: $0, as: UTF8.self)) } ?? base
        let expected = try await ContentHasher().hashInBackground(try FileSource(url: URL(fileURLWithPath: stagedFile))).fileID
        if expected == baseID, baseID == base { // nothing changed in content (e.g. touched): no upload
            return providerItem(r)
        }
        if await declined(r.repo, r.path, expected) {
            await diagnostics.log(.info, "write", "\(r.path): not uploaded (Don't Upload was chosen for this version)")
            throw EngineError.excludedFromSync
        }
        var e = JournalEntry(kind: .modify, itemID: id, repo: r.repo, path: r.path, baseFileID: baseID, stagedFile: stagedFile, expectedFileID: expected)
        let size = (try? FileManager.default.attributesOfItem(atPath: stagedFile)[.size] as? NSNumber)?.int64Value ?? 0
        e.answeredEarly = background && !failOnConflict && UploadPolicy.answersEarly(size: size, threshold: paused ? 0 : backgroundThreshold)
        // paused: an edit waits in the journal, answered early, and is sent after Resume
        if paused, !e.answeredEarly { throw EngineError.paused }
        try await begin(e)
        journaled = true
        if e.answeredEarly {
            await startEarly(e, mtime: mtime, progress: progress)
            return try item(id).orThrow(EngineError.noSuchItem(id))
        }
        do { _ = try await run(e, mtime: mtime, failOnConflict: failOnConflict, progress: progress) }
        catch where Self.isCancellation(error) && Task.isCancelled {
            // the system cancelled the edit (a): settled now, outside the cancelled task, so recovery never
            // sends what the system gave up on; it sends the edit again itself (Apple: other errors retry).
            // A request cancelled under a call that goes on is not that: left pending, as before (finding 4)
            let opID = e.opID
            _ = await Task { await self.settleCancelledCreate(opID) }.value
            throw error
        }
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// A name the server would refuse with a bare HTTP 400 is refused here with a sentence (245): emoji in
    /// a new folder, a rename or a move (measured on stock 13.0.32: mkdir and rename answer 400, so does a
    /// move, which renames through a parking name; an upload is accepted), until the fork lists
    /// non-bmp-names.
    func checkNameAccepted(_ name: String) async throws {
        guard NameRules.emojiRefusedUpstream(name) else { return }
        _ = await fileIDOn()
        if !executor.features.nonBMPNames { throw EngineError.notAllowed(NameRules.emojiRefusal) }
    }

    /// Rename and/or move within a library.
    public func move(_ id: ItemID, toParent: ItemID, newName: String) async throws -> ProviderItem {
        // paused: renames, moves and deletes still go (no bulk data; an error here would hold every read, 081c225)
        var heldEdit: String?
        if let repo = id.libraryRepo {
            if toParent == .trash {
                return try await deleteLibrary(repo)
            }
            return try await renameLibrary(repo, toParent: toParent, newName: newName)
        }
        if trashKid(id) != nil { throw EngineError.notAllowed(TrashChild.readOnlyReason) } // finding 171
        // P0: an item with a local-only name is never moved or renamed on the server, nor is one renamed to
        // such a name (it would leave Finder and stay on the server)
        if await junkWrite(id, "move") { throw EngineError.excludedFromSync }
        if NameRules.isJunk(newName), map.record(id) != nil {
            await diagnostics.log(.info, "write", "rename to a local-only name not sent", public: "rename of \(id.raw) to a local-only name not sent")
            throw EngineError.notAllowed(NameRules.junkRenameRefusal)
        }
        // an upload answered early (not on the server yet, or still sending): Move to Trash stops it; a
        // create that never landed stays in Finder's Trash on this Mac only, as one moved there mid-create
        // (finding 246); any other move waits for it to land (one write per item)
        if let w = early[id] {
            if toParent == .trash {
                if await stopEarly(id) == .notSent, w.kind == .createFile { throw EngineError.excludedFromSync }
            } else if let moved = try await retargetEarly(id, toParent: toParent, newName: newName) {
                return moved // a create not landed yet: aimed at the new place, sent again from there
            } else if paused, w.kind == .modify, !executing.contains(w.opID) {
                // paused: the edit waits for Resume, the rename or move doesn't (Mac results for 5ddf70f:
                // it waited here for the edit, so nothing reached the server until Resume). The move goes
                // now; the edit is kept open and follows the file to its new path (followMove)
                heldEdit = w.opID
            } else {
                try await waitForEarly(id)
            }
        }
        // a move into another library refuses an item with changes not yet uploaded; Put Back is rare:
        // both wait for the edit, as before
        if let h = heldEdit, isTrashed(id) || (try? path(in: toParent, name: newName))?.0 != (try? record(id))?.repo {
            _ = h; heldEdit = nil
            try await waitForEarly(id)
        }
        // Finder's Trash (finding 151): into it is Move to Trash, out of it is Put Back
        if isTrashed(id) {
            if toParent == .trash { return try item(id).orThrow(EngineError.noSuchItem(id)) }
            return try await putBack(id, toParent: toParent, newName: newName)
        }
        if toParent == .trash {
            do { return try await trash(id) } catch EngineError.versionMismatch {
                // changed on the server since (finding 251, Mac VERIFY 150): the server keeps it, so it is
                // answered as it is there, in its folder with the new version, and Finder puts it back
                // (as for a rename not applied, 196b); an error left it hidden in Finder's Trash
                let r = try record(id)
                _ = try? await sync(r.repo)
                let now = try item(id).orThrow(EngineError.noSuchItem(id))
                await diagnostics.log(.info, "trash", "move to trash of \(r.path) refused: changed on the server; put back with the server's version",
                                      public: "move to trash of \(id.raw) refused: changed on the server; put back with the server's version")
                return now
            } catch EngineError.notAllowed(let why) where why.hasPrefix(Self.heldPrefix) {
                // held (269c): answered as it is on the server, so Finder puts it back, as above
                return try item(id).orThrow(EngineError.noSuchItem(id))
            }
        }
        await clearRefusals([id.raw]) // 252: renamed again, or refused and noted again
        do { try await checkNameAccepted(newName) } catch { // a move to another folder renames too (parking, finding 8)
            if let r = try? record(id) {
                let (dir, _) = OperationExecutor.split(r.path)
                // a file's rename says "file names" (finding 265)
                await noteRefusal(Refusal(key: id.raw, why: r.entry.isDirectory ? .nameRefused : .fileNameRefused, library: libraries[r.repo]?.name ?? "",
                                          path: OperationExecutor.join(dir, newName), itemID: id.raw))
            }
            throw error
        }
        let r = try record(id)
        try await checkWritable(r.repo)
        if let twin = caseTwin(of: r), nfc(newName) != nfc(r.name) || toParent != r.parent,
           Self.looksLikeCollisionRename(newName, of: r.name, twin: twin.name) {
            // The Mac's disk ignores case, the server doesn't (finding 196). A rename that only makes room
            // for the twin (its name with " 2", or the twin's own name in other case) may be the system's,
            // and would rename someone else's file on the server: not applied. The item is answered as the
            // server has it, so Finder puts the name back (finding 196b: an error left Finder's new name
            // waiting to upload for good), and Needs a look says why. A name of the person's own choosing
            // is applied: it is their item, and it ends the clash on the server too.
            await diagnostics.log(.warning, "write", "\(r.path): rename not applied, \(twin.name) next to it differs only in case")
            if !(try await store.openConflicts()).contains(where: { $0.itemID == id && $0.reason == .caseTwin }) {
                try await store.addConflict(ConflictRecord(itemID: id, repo: r.repo, path: r.path, copyPath: nil, reason: .caseTwin))
                await conflictsChanged()
            }
            return providerItem(r)
        }
        let (repo, target) = try path(in: toParent, name: newName)
        guard repo == r.repo else { return try await moveAcross(r, toRepo: repo, target: target) }
        if target == r.path && target.unicodeScalars.elementsEqual(r.path.unicodeScalars) { return providerItem(r) }
        let base = r.entry.isDirectory ? nil : ObjectID(r.entry.id)
        let e = JournalEntry(kind: .move, itemID: id, repo: r.repo, path: r.path, targetPath: target, baseFileID: base)
        if let h = heldEdit { try await prepareToFollow(h) }
        try await begin(e, keeping: heldEdit.map { [$0] } ?? [])
        _ = try await run(e, mtime: nil)
        if let h = heldEdit { try await followMove(h, id) }
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// Renames an owned writable library at the domain root. Reparenting, shared/group/read-only
    /// libraries, and blank or invalid names are rejected.
    private func renameLibrary(_ repo: RepoID, toParent: ItemID, newName: String) async throws -> ProviderItem {
        let id = ItemID.library(repo)
        guard let lib = libraries[repo] else { throw EngineError.noSuchItem(id) }
        guard toParent == .root else { throw EngineError.notAllowed("libraries are top-level and cannot be moved") }
        guard lib.isOwned else { throw EngineError.notAllowed("\(lib.name) is shared with you and cannot be renamed") }
        guard !isReadOnly(lib) else { throw EngineError.notAllowed("\(lib.name) is read-only") }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || newName.contains("/") || newName.contains("\\") || trimmed == "." || trimmed == ".." {
            throw EngineError.notAllowed("invalid library name")
        }
        try await checkNameAccepted(newName)
        if nfc(newName) == nfc(lib.name) {
            return try item(id).orThrow(EngineError.noSuchItem(id))
        }
        try await client.renameLibrary(repo, name: newName)
        _ = try? await refreshLibraries()
        if libraries[repo]?.name != newName {
            var updated = libraries[repo] ?? lib
            updated.name = newName
            libraries[repo] = updated
            try? await store.saveLibraries(Array(libraries.values))
            try? await store.logChanges([id])
            onChange?()
        }
        await diagnostics.log(.info, "write", "renamed library \(repo.value) to \(newName)",
                              public: "renamed library \(repo.value)")
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// Soft-deletes an owned writable library into Seafile's 30-day Deleted Libraries trash
    /// (`DELETE /api2/repos/<id>/`), removes it from local state, and signals changes.
    /// Shared/group and read-only libraries are rejected.
    func deleteLibrary(_ repo: RepoID) async throws -> ProviderItem {
        let id = ItemID.library(repo)
        guard let lib = libraries[repo] else { throw EngineError.noSuchItem(id) }
        guard lib.isOwned else { throw EngineError.notAllowed("\(lib.name) is shared with you and cannot be deleted") }
        guard !isReadOnly(lib) else { throw EngineError.notAllowed("\(lib.name) is read-only") }
        var snapshot = libraryItem(lib)
        snapshot.parent = .trash
        try await client.deleteLibrary(repo)
        map.removeLibrary(repo)
        try? await store.setAnchor(repo, nil)
        try await persist(extra: [id])
        libraries[repo] = nil
        missingSince[repo] = nil
        try await store.saveLibraries(Array(libraries.values))
        await diagnostics.log(.info, "write", "deleted library \(lib.name) (\(repo.value))",
                              public: "deleted library \(repo.value)")
        onChange?()
        return snapshot
    }

    /// A move into another library: Seafile moves it server-side (sync-batch-move), then renames it if the
    /// name changed. The item and everything below it keep their ids (review finding 42). A lost answer is
    /// settled by looking: gone from the source and present at the target means it happened.
    func moveAcross(_ r: ItemRecord, toRepo: RepoID, target: String) async throws -> ProviderItem {
        try await checkWritable(toRepo)
        if r.dirty { throw EngineError.notAllowed("\(r.name) has changes not yet uploaded; try again when they are") }
        let (tdir, tname) = OperationExecutor.split(target)
        // the target library up to date first, so the commits our move makes can be recognised after
        if try await store.anchor(toRepo) != nil { _ = try await sync(toRepo) }
        let base = try await store.anchor(toRepo)
        if try await client.dirent(toRepo, path: target) != nil { throw EngineError.nameTaken }
        let landed = OperationExecutor.join(tdir, r.name)
        if tname != r.name, try await client.dirent(toRepo, path: landed) != nil { throw EngineError.nameTaken }
        // journaled like every other write (review finding 63): a crash between the move and the rename
        // is finished by recovery, and the map follows in `finish`
        let e = JournalEntry(kind: .moveAcross, itemID: r.id, repo: r.repo, path: r.path, targetPath: target, targetRepo: toRepo,
                             baseFileID: r.entry.isDirectory ? nil : ObjectID(r.entry.id))
        try await begin(e)
        _ = try await run(e, mtime: nil)
        // Replaying our own commits (add under the old name, then rename) would give the items new ids:
        // when the target's new commits are exactly ours, the map already shows them.
        if let base, let head = try? await client.headCommitID(toRepo) {
            var cur = head, ours = true
            for _ in 0..<(tname != r.name ? 2 : 1) {
                guard let c = try? await client.commit(toRepo, cur), c.secondParentID == nil, let p = c.parentID else { ours = false; break }
                cur = p
            }
            if ours && cur == base { try await store.setAnchor(toRepo, head) }
        }
        await diagnostics.log(.info, "write", "moved \(r.path) to another library")
        onChange?()
        return try item(r.id).orThrow(EngineError.noSuchItem(r.id))
    }

    /// Finder's tags, last-used date and favourite rank for an item, kept on this Mac (review finding 46).
    public func setLocalMetadata(_ id: ItemID, _ m: StateStore.LocalMetadata) async throws {
        localMeta[id] = m.isEmpty ? nil : m
        try await store.setLocalMetadata(id, m)
    }

    /// Deletes to the library trash. Refused (nothing deleted) when the server's copy changed since the
    /// version the person saw, or (folders) when the server holds anything below it the person hasn't
    /// seen; returns false then. A folder delete without `recursive` fails on a non-empty server folder.
    @discardableResult
    public func delete(_ id: ItemID, baseContentVersion: Data?, recursive: Bool = true) async throws -> Bool {
        // paused: renames, moves and deletes still go (no bulk data; an error here would hold every read, 081c225)
        await clearRefusals([id.raw])
        if let repo = id.libraryRepo {
            _ = try await deleteLibrary(repo)
            return true
        }
        // deleting from Finder's Trash forgets our record; the server's trash keeps its copy (finding 151)
        if isTrashed(id) { try await removeFromTrash(id); return true }
        // inside a trashed folder (finding 171): it goes with the folder; the server's trash keeps it
        if trashKid(id) != nil { trashKids[id] = nil; return true }
        if await junkWrite(id, "delete") { return true } // P0: local only; the server keeps its copy
        // a write answered early still uploading: stopped, not waited for ("Large uploads and cancellation")
        var base0 = baseContentVersion
        if let w = early[id] {
            let stopped = await stopEarly(id)
            if w.kind == .createFile, stopped == .notSent || map.record(id) == nil { return true } // nothing on the server
            // an edit stopped: the server keeps the version it had, which is what is deleted
            if stopped == .notSent, base0 == w.expected.map({ Data($0.hex.utf8) }) { base0 = nil }
        }
        try await holdDeleteIfUnproven(id) // 269c
        let r = try record(id)
        // inside a package (an id an earlier build listed, 257): the system keeps packages as documents,
        // so this is not a person's delete; nothing is sent, and the package keeps its file
        if packageAncestor(r) != nil {
            await diagnostics.log(.info, "write", "delete of \(r.path) inside a package not sent",
                                  public: "delete of \(id.raw) inside a package not sent (the package is one document)")
            return true
        }
        try await checkWritable(r.repo)
        let base = r.entry.isDirectory ? nil : (base0.flatMap { ObjectID(String(decoding: $0, as: UTF8.self)) } ?? ObjectID(r.entry.id))
        if r.entry.isDirectory { try await settleInside(r) }
        let e = JournalEntry(kind: .delete, itemID: id, repo: r.repo, path: r.path, baseFileID: base)
        try await begin(e)
        if case .deleteRefused = try await run(e, mtime: nil, recursive: recursive) { return false }
        return true
    }

    /// Before a folder is deleted: writes inside it that are running finish first, and the ones still
    /// waiting are cancelled (the person deleted them with the folder). A pending upload inside re-created
    /// the folder after the delete (finding 217).
    func settleInside(_ folder: ItemRecord) async throws {
        let prefix = nfc(folder.path) + "/"
        func inside(_ x: JournalEntry) -> Bool { x.repo == folder.repo && nfc(x.path).hasPrefix(prefix) }
        // uploads answered early are stopped, not waited for: the person deleted them with the folder
        for x in try await store.journal(states: Self.openStates) where inside(x) && x.answeredEarly { _ = await stop(x.opID) }
        while try await store.journal(states: Self.openStates).contains(where: { inside($0) && executing.contains($0.opID) }) {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        for var x in try await store.journal(states: Self.openStates) where inside(x) && !executing.contains(x.opID) {
            x.state = .cancelled; x.lastError = "its folder was deleted"; x.updated = Date()
            try await closed(x, removeStaged: true)
            await diagnostics.log(.info, "write", "\(x.kind.rawValue) \(x.path) cancelled: its folder is being deleted")
        }
    }

    /// Settles one open entry: finished if the server shows it happened, re-run if not, abandoned if the
    /// world moved on.
    func resume(_ e0: JournalEntry) async throws {
        guard !executing.contains(e0.opID), !paused else { return } // paused: Resume runs recovery again
        // what the store says now, not what a list read earlier said: a new write may have superseded it
        guard let e = try await store.journalEntry(e0.opID), [.pending, .sent].contains(e.state), !executing.contains(e.opID) else { return }
        // a write answered early that the app uploads, or will: left to it; one it landed is finished here
        if e.answeredEarly {
            switch await appDeferral(e.opID) {
            case .holds: return
            // the app runs but hasn't taken it: a background run waits for it a few seconds, then sends it here
            case .alive: if backgroundRuns[e.opID] == nil { launchEarly(e.opID, mtime: nil, progress: nil) }; return
            case .none: break
            }
            if (try? await store.uploadLease(e.opID))?.handoff != "landed" {
                // a fallback upload in this process: under its lease, so the app never sends it beside us
                let entry = e
                guard let r = await leased(e.opID, { try await self.resumeHere(entry) }) else { return }
                return try r.get()
            }
        }
        try await resumeHere(e)
    }

    func resumeHere(_ e0: JournalEntry) async throws {
        guard !executing.contains(e0.opID) else { return }
        var e = e0
        e = await following(e) // recovery asks about the item where it is now (finding 190)
        executing.insert(e.opID)
        let rec: OperationExecutor.Recovery
        do { rec = try await recoverOwn(e); executing.remove(e.opID) } catch { executing.remove(e.opID); throw error }
        switch rec {
        case .alreadyDone(let out):
            try await finish(&e, out)
            await diagnostics.log(.info, "recover", "\(e.kind.rawValue) \(e.path) had already happened")
        case .retry:
            _ = try await run(e, mtime: nil)
            await diagnostics.log(.info, "recover", "re-ran \(e.kind.rawValue) \(e.path)")
        case .abandon(let why):
            e.state = .cancelled; e.lastError = why; e.updated = Date()
            try await closed(e, removeStaged: false)
        }
    }

    /// Finishes writes interrupted by a crash or a kill. Call at extension start. Entries running now are
    /// left alone (review finding 5).
    public func recoverJournal() async {
        await AbandonedSessions.sweep(client: client, store: store, diagnostics: diagnostics)
        await adoptLanded()
        guard let open = try? await store.journal(states: [.pending, .sent]) else { return }
        for e in open where !executing.contains(e.opID) {
            if Task.isCancelled || shutDown { return }
            do { try await resume(e) } catch { await diagnostics.log(.error, "recover", "\(e.kind.rawValue) \(e.path): \(error)") }
        }
    }

    /// Whether writes refused for quota can go now (finding 247): the server has room for the smallest of
    /// them, or no quota. True once per refused write, for the extension to tell the system the
    /// insufficientQuota it was given is resolved (Apple: signalErrorResolved), so it retries them; it
    /// waits for that signal and never retried after space was freed.
    public func quotaRecovered() async -> Bool {
        guard let open = try? await store.journal(states: [.failed, .pending]) else { return false }
        let blocked = open.filter { $0.failReason == .quota && !quotaReported.contains($0.opID) }
        guard !blocked.isEmpty else { return false }
        let left: Int64?
        do { left = try await client.spaceLeft() } catch { return false }
        let sizes = blocked.map { e in e.stagedFile.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value } ?? 0 }
        if let left, left < sizes.min() ?? 0 { return false }
        quotaReported.formUnion(blocked.map(\.opID))
        await diagnostics.log(.info, "write", "space on the server again for \(blocked.count) write(s) refused for quota",
                              public: "space on the server again for \(blocked.count) write(s) refused for quota")
        return true
    }

    /// Retries one failed write (Needs a look: Try again); nothing else is touched (review finding 5).
    public func retryEntry(_ opID: String) async throws {
        guard var e = try await store.journalEntry(opID), e.state == .failed || e.state == .pending else { return }
        e.state = .pending; e.lastError = nil; e.attempts = 0; e.updated = Date()
        try await store.journalUpdate(e)
        onJournalChange?()
        try await resume(e)
    }

    /// Items with writes not yet on the server (Apple: the pending set).
    public func pendingItems() async throws -> [ProviderItem] {
        try await store.journal(states: [.pending, .sent, .failed]).compactMap { item($0.itemID) }
    }

    public func conflicts() async throws -> [ConflictRecord] { try await store.openConflicts() }
}

/// At most `limit` bodies at once; the rest wait their turn (first come, first served).
public actor AsyncLimiter {
    let limit: Int
    private var used = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    public init(_ limit: Int) { self.limit = max(1, limit) }
    func acquire() async {
        if used < limit { used += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { used -= 1 } else { waiters.removeFirst().resume() }
    }
    public nonisolated func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        do { let v = try await body(); await release(); return v } catch { await release(); throw error }
    }
}

/// Serializes writes into one file handle from parallel block fetches.
actor BlockFileWriter {
    let handle: FileHandle
    init(handle: FileHandle) { self.handle = handle }
    func write(_ d: Data, at off: Int64) throws {
        try handle.seek(toOffset: UInt64(off))
        try handle.write(contentsOf: d)
    }
}

/// Writes decrypted blocks strictly in index order so plaintext offsets are exact
/// even when blocks arrive out of order and `block-map` holds ciphertext sizes.
actor OrderedBlockWriter {
    let handle: FileHandle
    private var nextIndex = 0
    private var pending: [Int: Data] = [:]
    private(set) var bytesWritten: Int64 = 0

    init(handle: FileHandle) { self.handle = handle }

    func put(_ index: Int, _ data: Data) throws {
        pending[index] = data
        while let d = pending.removeValue(forKey: nextIndex) {
            try handle.seek(toOffset: UInt64(bytesWritten))
            try handle.write(contentsOf: d)
            bytesWritten += Int64(d.count)
            nextIndex += 1
        }
    }
}

extension Optional {
    func orThrow(_ e: @autoclosure () -> any Error) throws -> Wrapped {
        guard let v = self else { throw e() }
        return v
    }
}
