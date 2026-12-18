import Foundation

extension ItemID {
    /// The domain root (Apple: `.rootContainer`). Its children are the libraries.
    public static let root = ItemID(raw: "root")
    /// Apple's trash container, if we ever surface it (`.trashContainer`).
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
    public var pinned: Bool             // "Keep on this Mac" (contentPolicy downloadEagerlyAndKeepDownloaded)
    public var hasLocalChanges: Bool    // in the journal, not yet on the server
    public var repo: RepoID?
    public var path: String             // library-relative ("/" for a library)
    public var fileID: ObjectID?        // server content id (files)
    public var isDirectory: Bool { kind != .file }

    public init(id: ItemID, parent: ItemID, filename: String, kind: Kind, size: Int64, mtime: Date,
                contentVersion: Data, metadataVersion: Data, readOnly: Bool, pinned: Bool, hasLocalChanges: Bool,
                repo: RepoID?, path: String, fileID: ObjectID?) {
        self.id = id; self.parent = parent; self.filename = filename; self.kind = kind; self.size = size
        self.mtime = mtime; self.contentVersion = contentVersion; self.metadataVersion = metadataVersion
        self.readOnly = readOnly; self.pinned = pinned; self.hasLocalChanges = hasLocalChanges
        self.repo = repo; self.path = path; self.fileID = fileID
    }
}

public enum EngineError: Error, Equatable, Sendable {
    case noSuchItem(ItemID)
    case notAllowed(String)         // e.g. deleting a library from Finder
    case versionMismatch            // the system's base version is not what we have
    case encryptedLibrary
}

/// The core of the client: one per File Provider domain (account). Owns the identity map, the state
/// store and the journal; everything the extension does goes through here. Logic lives here (Linux-
/// tested), the extension only translates.
public actor SyncEngine {
    public let client: SeafileClient
    public let store: StateStore
    public let diagnostics: Diagnostics
    public var executor: OperationExecutor
    private var map: IdentityMap
    public private(set) var libraries: [RepoID: Library] = [:]
    private var pins: Set<ItemID> = []
    private var syncing: [RepoID: Task<Int, any Error>] = [:]
    private var sources: [RepoID: RemoteDirectorySource] = [:]
    /// Called after anything changed that enumerators should see (Apple: signalEnumerator(.workingSet)).
    public var onChange: (@Sendable () -> Void)?

    public init(client: SeafileClient, store: StateStore, deviceName: String, diagnostics: Diagnostics = Diagnostics()) async throws {
        self.client = client; self.store = store; self.diagnostics = diagnostics
        executor = OperationExecutor(client: client, namer: ConflictNamer(deviceName: deviceName))
        map = try await store.loadIdentity()
        pins = try await store.pinned()
        for l in try await store.libraries() { libraries[l.id] = l }
    }

    public func setOnChange(_ f: (@Sendable () -> Void)?) { onChange = f }

    func source(_ repo: RepoID) -> RemoteDirectorySource {
        if let s = sources[repo] { return s }
        let s = RemoteDirectorySource(client: client, repo: repo)
        sources[repo] = s
        return s
    }

    // MARK: items

    func libraryItem(_ l: Library) -> ProviderItem {
        let id = ItemID.library(l.id)
        return ProviderItem(id: id, parent: .root, filename: l.name, kind: .library, size: 0, mtime: Date(timeIntervalSince1970: 0),
                            contentVersion: Data(), metadataVersion: Data(SHA1.digest(Data("\(l.name)\u{0}\(l.permission)".utf8))),
                            readOnly: l.isReadOnly, pinned: pins.contains(id), hasLocalChanges: false, repo: l.id, path: "/", fileID: nil)
    }

    func providerItem(_ r: ItemRecord) -> ProviderItem {
        let ro = libraries[r.repo]?.isReadOnly ?? true
        return ProviderItem(id: r.id, parent: r.parent, filename: r.name, kind: r.entry.isDirectory ? .folder : .file, size: r.entry.size,
                            mtime: Date(timeIntervalSince1970: TimeInterval(r.entry.mtime)), contentVersion: r.contentVersion,
                            metadataVersion: r.metadataVersion, readOnly: ro, pinned: isPinned(r), hasLocalChanges: r.dirty,
                            repo: r.repo, path: r.path, fileID: r.entry.isDirectory ? nil : ObjectID(r.entry.id))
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
        if let repo = id.libraryRepo { return libraries[repo].map(libraryItem) }
        return map.record(id).map(providerItem)
    }

    /// Children of a container. Loads a library's tree the first time it is opened.
    public func children(of id: ItemID) async throws -> [ProviderItem] {
        if id == .root {
            if libraries.isEmpty { _ = try await refreshLibraries() }
            return visibleLibraries.map(libraryItem)
        }
        if let repo = id.libraryRepo {
            guard let l = libraries[repo] else { throw EngineError.noSuchItem(id) }
            if l.encrypted { throw EngineError.encryptedLibrary }
            if try await store.anchor(repo) == nil { _ = try await sync(repo) }
        }
        guard id.libraryRepo != nil || map.record(id) != nil else { throw EngineError.noSuchItem(id) }
        return map.children(of: id).map(providerItem)
    }

    /// Every known item (the working set's first enumeration).
    public func allItems() -> [ProviderItem] {
        visibleLibraries.map(libraryItem) + map.allRecords.filter { isVisible($0.repo) }.map(providerItem)
    }

    /// Libraries the person chose to hide, and encrypted ones (listed in Needs a look instead), are not shown.
    public private(set) var hiddenLibraries: Set<RepoID> = []
    public func setHiddenLibraries(_ h: Set<RepoID>) { hiddenLibraries = h }
    func isVisible(_ repo: RepoID) -> Bool { !hiddenLibraries.contains(repo) && libraries[repo]?.encrypted != true }
    var visibleLibraries: [Library] { libraries.values.filter { isVisible($0.id) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    public func currentAnchor() async throws -> Int64 { try await store.currentGeneration() }

    public enum Changes: Sendable, Equatable {
        case changes(updated: [ProviderItem], deleted: [ItemID], anchor: Int64, more: Bool)
        case expired
    }

    public func changes(after anchor: Int64) async throws -> Changes {
        switch try await store.changes(after: anchor) {
        case .expired: return .expired
        case .changes(let up, let del, let upTo, let more):
            // an id logged as updated may have been removed since: report what is true now
            var updated: [ProviderItem] = [], deleted = del
            for id in up { if let i = item(id) { updated.append(i) } else { deleted.append(id) } }
            return .changes(updated: updated, deleted: deleted, anchor: upTo, more: more)
        }
    }

    // MARK: sync

    /// Refreshes the library list; returns whether it changed.
    @discardableResult
    public func refreshLibraries() async throws -> Bool {
        let fresh = try await client.libraries()
        let old = libraries
        libraries = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        try await store.saveLibraries(fresh)
        var changed = false
        for l in fresh where old[l.id]?.name != l.name || old[l.id]?.permission != l.permission {
            try await store.logChange(.library(l.id)); changed = true
        }
        for (id, _) in old where libraries[id] == nil {
            // library gone (deleted or unshared): its items go too
            for r in map.allRecords where r.repo == id { map.removeLocal(r.id) }
            try await store.setAnchor(id, nil)
            try await persist(extra: [.library(id)])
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

    func runSync(_ repo: RepoID) async throws -> Int {
        guard let lib = libraries[repo], !lib.encrypted else { return 0 }
        let known = try await store.anchor(repo)
        let head = try await client.headCommitID(repo)
        if known == head { return 0 }
        let feed = ChangeFeed(client: client, repo: repo, source: source(repo))
        let steps = try await feed.changes(since: known, to: head)
        var n = 0
        for s in steps {
            let u = map.apply(s.changes, repo: repo)
            n += u.updated.count + u.deleted.count
            for c in u.conflicts {
                // a server change hit an item with a pending local change: the pending write keeps both
                try await store.addConflict(ConflictRecord(itemID: c.id, repo: repo, path: c.path, copyPath: nil,
                                                           reason: u.deleted.contains(c.id) ? .deletedOnServerWhileEdited : .editedOnBoth))
                await diagnostics.log(.warning, "sync", "server changed \(c.path) while it has local changes; both will be kept")
            }
        }
        try await persist()
        try await store.setAnchor(repo, head)
        await diagnostics.log(.info, "sync", "\(lib.name): \(n) change(s) to \(head.hex.prefix(8))")
        if n > 0 { onChange?() }
        return n
    }

    public func syncAll() async {
        do { try await refreshLibraries() } catch { await diagnostics.log(.error, "sync", "library list: \(error)") }
        for (repo, l) in libraries where isVisible(repo) {
            do { try await sync(repo) } catch { await diagnostics.log(.error, "sync", "\(l.name): \(error)") }
        }
    }

    // MARK: content

    func persist(extra: [ItemID] = []) async throws {
        let (ups, dels) = map.drainChanges()
        _ = try await store.save(upserts: ups, deletes: dels, reportDeleted: extra)
    }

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
    public func fetchContents(_ id: ItemID, to url: URL, maxInFlight: Int = 6, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> ProviderItem {
        let r = try record(id)
        let item = providerItem(r)
        let layout = try await self.layout(id)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.truncate(atOffset: UInt64(layout.size))
        let writer = BlockFileWriter(handle: h)
        try await BlockReader(client: client, repo: r.repo, maxInFlight: maxInFlight).fetch(layout, blocks: 0..<layout.blockIDs.count) { i, d in
            try await writer.write(d, at: layout.start(ofBlock: i))
            progress?(Int64(d.count))
        }
        await diagnostics.log(.info, "fetch", "\(r.path): \(layout.size) bytes")
        return item
    }

    /// For partial content fetching: the block-aligned range covering `range`, written into `url` at
    /// offset 0. Returns the item and the file range the written bytes correspond to.
    public func fetchPartial(_ id: ItemID, range: Range<Int64>, to url: URL) async throws -> (ProviderItem, Range<Int64>) {
        let r = try record(id)
        let layout = try await self.layout(id)
        let idx = layout.blocks(covering: range)
        guard !idx.isEmpty else { return (providerItem(r), 0..<0) }
        let aligned = layout.start(ofBlock: idx.lowerBound)..<layout.ends[idx.upperBound - 1]
        let data = try await BlockReader(client: client, repo: r.repo).read(layout, range: aligned)
        try data.write(to: url)
        return (providerItem(r), aligned)
    }

    public func thumbnail(_ id: ItemID, size: Int) async throws -> Data {
        let r = try record(id)
        return try await client.thumbnail(r.repo, path: r.path, size: size)
    }

    /// Name search across libraries; hits are mapped to known items (libraries are synced first if needed).
    public func search(_ query: String, limit: Int = 200) async throws -> [ProviderItem] {
        var out: [ProviderItem] = []
        for repo in libraries.keys where isVisible(repo) {
            guard let hits = try? await client.searchNames(repo, query: query) else { continue }
            if try await store.anchor(repo) == nil { _ = try? await sync(repo) }
            for h in hits {
                let p = h.path.hasSuffix("/") && h.path != "/" ? String(h.path.dropLast()) : h.path
                if let id = map.id(repo: repo, path: p), let r = map.record(id) { out.append(providerItem(r)) }
                if out.count >= limit { return out }
            }
        }
        // also match names we already know locally (covers servers where search-file is unavailable)
        let q = query.lowercased()
        for r in map.allRecords where r.name.lowercased().contains(q) && !out.contains(where: { $0.id == r.id }) {
            out.append(providerItem(r))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: pins

    public func setPinned(_ id: ItemID, _ on: Bool) async throws {
        if on { pins.insert(id) } else { pins.remove(id) }
        try await store.setPinned(id, on)
        // children inherit: tell the system about the subtree too
        if let r = map.record(id) {
            for c in map.allRecords where c.repo == r.repo && c.path.hasPrefix(r.path + "/") { try await store.logChange(c.id) }
        } else if let repo = id.libraryRepo {
            for c in map.allRecords where c.repo == repo { try await store.logChange(c.id) }
        }
        onChange?()
    }

    // MARK: writes (journaled)

    func path(in parent: ItemID, name: String) throws -> (RepoID, String) {
        if let repo = parent.libraryRepo { return (repo, "/" + nfc(name)) }
        let p = try record(parent)
        guard p.entry.isDirectory else { throw EngineError.notAllowed("parent is not a folder") }
        return (p.repo, p.path + "/" + nfc(name))
    }

    func checkWritable(_ repo: RepoID) throws {
        guard let l = libraries[repo] else { throw EngineError.noSuchItem(.library(repo)) }
        if l.isReadOnly { throw EngineError.notAllowed("\(l.name) is read-only") }
        if l.encrypted { throw EngineError.encryptedLibrary }
    }

    /// Runs one journal entry to the end and applies the result to the map.
    func run(_ e0: JournalEntry, mtime: Date?) async throws -> WriteOutcome {
        var e = e0
        e.state = .sent; e.attempts += 1; e.updated = Date()
        try await store.journalUpdate(e)
        do {
            let out = try await executor.execute(e, mtime: mtime)
            try await finish(&e, out)
            return out
        } catch {
            e.lastError = String(describing: error); e.updated = Date()
            e.state = e.attempts >= 5 ? .failed : .pending
            try await store.journalUpdate(e)
            if e.state == .failed {
                try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: e.repo, path: e.path, copyPath: e.stagedFile, reason: .uploadRejected))
                await diagnostics.log(.error, "write", "gave up on \(e.kind.rawValue) \(e.path): \(error); local copy kept")
            }
            throw error
        }
    }

    func finish(_ e: inout JournalEntry, _ out: WriteOutcome) async throws {
        switch out {
        case .done(let p, let entry):
            switch e.kind {
            case .delete:
                map.removeLocal(e.itemID)
            case .move:
                map.moveLocal(e.itemID, toPath: p)
                if let entry { map.setEntry(e.itemID, entry) }
            default:
                if map.record(e.itemID) == nil, let entry { map.adopt(e.itemID, repo: e.repo, path: p, entry: entry) }
                else if let entry { map.setEntry(e.itemID, entry) }
                if map.record(e.itemID)?.path != p { map.moveLocal(e.itemID, toPath: p) }
            }
            e.state = .done
            e.resultFileID = entry?.id
        case .keptBoth(let serverEntry, let copyPath, let copyEntry):
            // our item is now the copy (it holds our content); the server's version keeps the name and
            // reaches the system as a new item on the next sync
            if map.record(e.itemID) == nil, let copyEntry { map.adopt(e.itemID, repo: e.repo, path: copyPath, entry: copyEntry) }
            else { map.moveLocal(e.itemID, toPath: copyPath); if let copyEntry { map.setEntry(e.itemID, copyEntry) } }
            if let serverEntry, map.id(repo: e.repo, path: e.path) == nil {
                map.adopt(.mint(), repo: e.repo, path: e.path, entry: serverEntry)
            }
            try await store.addConflict(ConflictRecord(itemID: e.itemID, repo: e.repo, path: e.path, copyPath: copyPath,
                                                       reason: e.kind == .createFile || e.kind == .createDirectory ? .nameTaken : .editedOnBoth))
            await diagnostics.log(.warning, "write", "kept both: \(e.path) and \(copyPath)")
            e.state = .conflict
            e.resultName = copyPath
        case .deleteRefused(let serverEntry):
            if let serverEntry { map.setEntry(e.itemID, serverEntry) }
            try await store.logChange(e.itemID) // the system must see the item again
            await diagnostics.log(.warning, "write", "did not delete \(e.path): it was changed elsewhere")
            e.state = .conflict
        }
        map.markDirty(e.itemID, false)
        e.updated = Date()
        try await store.journalUpdate(e)
        try await persist()
        if let f = e.stagedFile { try? FileManager.default.removeItem(atPath: f) }
        onChange?()
    }

    func begin(_ e: JournalEntry) async throws {
        try await store.journalInsert(e)
        map.markDirty(e.itemID)
        try await persist()
    }

    /// Creates a file or folder. `stagedFile` is our own copy of the content (moved into the staging area by
    /// the caller); it is deleted once the server has it. Returns the item; its name may differ if the server
    /// kept both.
    public func create(in parent: ItemID, name: String, isDirectory: Bool, stagedFile: String?, mtime: Date?) async throws -> ProviderItem {
        if parent == .root {
            guard isDirectory else { throw EngineError.notAllowed("only folders (libraries) at the top level") }
            let repo = try await client.createLibrary(name: name)
            try await refreshLibraries()
            guard let i = item(.library(repo)) else { throw EngineError.noSuchItem(.library(repo)) }
            return i
        }
        let (repo, path) = try path(in: parent, name: name)
        try checkWritable(repo)
        let id = ItemID.mint()
        var expected: ObjectID?
        if !isDirectory, let f = stagedFile { expected = try ContentHasher().hash(try FileSource(url: URL(fileURLWithPath: f))).fileID }
        let e = JournalEntry(kind: isDirectory ? .createDirectory : .createFile, itemID: id, repo: repo, path: path,
                             stagedFile: stagedFile, expectedFileID: expected)
        try await begin(e)
        let out = try await run(e, mtime: mtime)
        switch out {
        case .done, .keptBoth: return try item(id).orThrow(EngineError.noSuchItem(id))
        case .deleteRefused: throw EngineError.notAllowed("unexpected")
        }
    }

    /// New content for a file. `baseContentVersion` is the version the system edited (from the item it
    /// gave us); a mismatch with what we know is refused so the system re-reads first.
    public func modifyContents(_ id: ItemID, baseContentVersion: Data?, stagedFile: String, mtime: Date?) async throws -> ProviderItem {
        let r = try record(id)
        try checkWritable(r.repo)
        guard !r.entry.isDirectory, let base = ObjectID(r.entry.id) else { throw EngineError.notAllowed("not a file") }
        if let b = baseContentVersion, b != r.contentVersion {
            // the system edited an older version than the one we know: keep both rather than overwrite
            await diagnostics.log(.warning, "write", "\(r.path): edited an older version")
        }
        let baseID = baseContentVersion.flatMap { ObjectID(String(decoding: $0, as: UTF8.self)) } ?? base
        let expected = try ContentHasher().hash(try FileSource(url: URL(fileURLWithPath: stagedFile))).fileID
        if expected == base { // nothing changed in content (e.g. touched): no upload
            try? FileManager.default.removeItem(atPath: stagedFile)
            return providerItem(r)
        }
        let e = JournalEntry(kind: .modify, itemID: id, repo: r.repo, path: r.path, baseFileID: baseID, stagedFile: stagedFile, expectedFileID: expected)
        try await begin(e)
        _ = try await run(e, mtime: mtime)
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// Rename and/or move within a library.
    public func move(_ id: ItemID, toParent: ItemID, newName: String) async throws -> ProviderItem {
        if id.libraryRepo != nil { throw EngineError.notAllowed("libraries are renamed in the web UI") }
        let r = try record(id)
        try checkWritable(r.repo)
        let (repo, target) = try path(in: toParent, name: newName)
        guard repo == r.repo else { throw EngineError.notAllowed("moving between libraries is a copy; not supported from Finder yet") }
        if target == r.path { return providerItem(r) }
        let e = JournalEntry(kind: .move, itemID: id, repo: r.repo, path: r.path, targetPath: target)
        try await begin(e)
        _ = try await run(e, mtime: nil)
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// Deletes to the library trash. Refused (nothing deleted) when the server's copy changed since the
    /// version the person saw; returns false then.
    @discardableResult
    public func delete(_ id: ItemID, baseContentVersion: Data?) async throws -> Bool {
        if id.libraryRepo != nil { throw EngineError.notAllowed("libraries are deleted in the web UI") }
        let r = try record(id)
        try checkWritable(r.repo)
        let base = r.entry.isDirectory ? nil : (baseContentVersion.flatMap { ObjectID(String(decoding: $0, as: UTF8.self)) } ?? ObjectID(r.entry.id))
        let e = JournalEntry(kind: .delete, itemID: id, repo: r.repo, path: r.path, baseFileID: base)
        try await begin(e)
        if case .deleteRefused = try await run(e, mtime: nil) { return false }
        return true
    }

    /// Finishes writes interrupted by a crash or a kill. Call at extension start.
    public func recoverJournal() async {
        guard let open = try? await store.journal(states: [.pending, .sent]) else { return }
        for var e in open {
            do {
                switch try await executor.recover(e) {
                case .alreadyDone(let out):
                    try await finish(&e, out)
                    await diagnostics.log(.info, "recover", "\(e.kind.rawValue) \(e.path) had already happened")
                case .retry:
                    _ = try await run(e, mtime: nil)
                    await diagnostics.log(.info, "recover", "re-ran \(e.kind.rawValue) \(e.path)")
                case .abandon(let why):
                    e.state = .cancelled; e.lastError = why; e.updated = Date()
                    map.markDirty(e.itemID, false)
                    try await store.journalUpdate(e)
                    try await persist()
                }
            } catch {
                await diagnostics.log(.error, "recover", "\(e.kind.rawValue) \(e.path): \(error)")
            }
        }
    }

    /// Items with writes not yet on the server (Apple: the pending set).
    public func pendingItems() async throws -> [ProviderItem] {
        try await store.journal(states: [.pending, .sent, .failed]).compactMap { item($0.itemID) }
    }

    public func conflicts() async throws -> [ConflictRecord] { try await store.openConflicts() }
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

extension Optional {
    func orThrow(_ e: @autoclosure () -> any Error) throws -> Wrapped {
        guard let v = self else { throw e() }
        return v
    }
}
