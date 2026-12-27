import Foundation
import Synchronization

/// One write, recorded before it is sent (ARCHITECTURE.md, D3). After a crash, a dropped connection or a killed
/// extension, `OperationExecutor.recover` asks the server what actually happened; nothing is retried blind.
public struct JournalEntry: Sendable, Equatable {
    public enum Kind: String, Sendable { case createFile, createDirectory, modify, move, delete, moveAcross, modifyPackage }
    public enum State: String, Sendable, CaseIterable { case pending, sent, done, conflict, failed, cancelled }

    public var opID: String
    public var kind: Kind
    public var itemID: ItemID
    public var repo: RepoID
    public var path: String
    public var targetPath: String?       // move/rename destination
    public var targetRepo: RepoID?       // moveAcross: the library it goes to (review finding 63)
    public var baseFileID: ObjectID?     // the version the person edited (modify, delete)
    public var stagedFile: String?       // our own copy of the content, kept until done
    public var expectedFileID: ObjectID? // what the server will call our content (ContentHasher)
    public var state: State
    public var attempts: Int
    public var created: Date
    public var updated: Date
    public var lastError: String?
    public var resultFileID: ObjectID?
    public var resultName: String?
    /// createItem's template identifier: the system replays createItem with the same one after a crash
    /// (Apple: createItem(basedOn:)), so a replay finds the create it repeats (finding 81).
    public var templateID: String?
    /// Why the last attempt failed, in words that can be shown (finding 201). nil: no failure, or none yet.
    public var failReason: WriteFailure?
    /// The fork's upload session this write is sending through (finding 245), so a retry continues it.
    public var uploadSession: String? {
        didSet { if uploadSession != oldValue { sessionSHA256 = nil } }
    }
    var sessionSHA256: String?
    var stagedBinding: String?
    /// The system was told this write was done before its upload finished (a large file, "Large uploads
    /// and cancellation" in ARCHITECTURE.md): the engine shows the item as not yet uploaded and finishes it
    /// in the background, and recovery after a relaunch does too (schema 10).
    public var answeredEarly = false
    /// Every time this write was sent, across launches, never lowered (schema 11). `attempts` is the
    /// failure budget: a cancellation (the extension reaped mid-upload) gives its attempt back, so it
    /// read "attempt 1" on every launch of a long upload. This one says how often it really started.
    public var sends = 0
    public var isDirectory: Bool { kind == .createDirectory || kind == .modifyPackage || (kind != .createFile && kind != .modify && stagedFile == nil && baseFileID == nil) }

    public init(kind: Kind, itemID: ItemID, repo: RepoID, path: String, targetPath: String? = nil, targetRepo: RepoID? = nil,
                baseFileID: ObjectID? = nil, stagedFile: String? = nil, expectedFileID: ObjectID? = nil, now: Date = Date()) {
        opID = UUID().uuidString.lowercased(); self.kind = kind; self.itemID = itemID; self.repo = repo; self.path = path
        self.targetPath = targetPath; self.targetRepo = targetRepo; self.baseFileID = baseFileID; self.stagedFile = stagedFile
        self.expectedFileID = expectedFileID; state = .pending; attempts = 0; created = now; updated = now
    }

    /// The columns `row` fills, in its order. Named in every insert and select (rollback: a later build may
    /// add a column, and this build must still write and read the table, ARCHITECTURE.md "Updates").
    static let columns = "op_id,kind,item_id,repo,path,target_path,base_fs_id,staged_file,expected_fs_id,state,attempts,created,updated,last_error,result_fs_id,result_name,target_repo,template_id,fail_reason,upload_session,answered_early,sends,session_sha256,staged_binding"
    static let placeholders = "?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?"

    var row: [SQLiteDB.Value] {
        func t(_ s: String?) -> SQLiteDB.Value { s.map { .text($0) } ?? .null }
        return [.text(opID), .text(kind.rawValue), .text(itemID.raw), .text(repo.value), .text(path), t(targetPath), t(baseFileID?.hex),
                t(stagedFile), t(expectedFileID?.hex), .text(state.rawValue), .int(Int64(attempts)), .double(created.timeIntervalSinceReferenceDate),
                .double(updated.timeIntervalSinceReferenceDate), t(lastError), t(resultFileID?.hex), t(resultName), t(targetRepo?.value), t(templateID), t(failReason?.rawValue), t(uploadSession), .int(answeredEarly ? 1 : 0), .int(Int64(sends)), t(sessionSHA256), t(stagedBinding)]
    }

    init?(row r: SQLiteDB.Row) {
        guard r.count >= 16, let kind = r[1].text.flatMap(Kind.init), let repo = r[3].text.flatMap(RepoID.init),
              let state = r[9].text.flatMap(State.init) else { return nil }
        opID = r[0].text!; self.kind = kind; itemID = ItemID(raw: r[2].text!); self.repo = repo; path = r[4].text!
        targetPath = r[5].text; baseFileID = r[6].text.flatMap(ObjectID.init); stagedFile = r[7].text
        expectedFileID = r[8].text.flatMap(ObjectID.init); self.state = state; attempts = Int(r[10].int ?? 0)
        created = Date(timeIntervalSinceReferenceDate: r[11].doubleValue); updated = Date(timeIntervalSinceReferenceDate: r[12].doubleValue)
        lastError = r[13].text; resultFileID = r[14].text.flatMap(ObjectID.init); resultName = r[15].text
        targetRepo = r.count > 16 ? r[16].text.flatMap(RepoID.init) : nil
        templateID = r.count > 17 ? r[17].text : nil
        failReason = r.count > 18 ? r[18].text.flatMap(WriteFailure.init) : nil
        uploadSession = r.count > 19 ? r[19].text : nil
        answeredEarly = r.count > 20 ? (r[20].int ?? 0) != 0 : false
        sends = r.count > 21 ? Int(r[21].int ?? 0) : 0
        sessionSHA256 = r.count > 22 ? r[22].text : nil
        stagedBinding = r.count > 23 ? r[23].text : nil
    }
}

/// What a write ended as.
public enum WriteOutcome: Sendable, Equatable {
    /// Done; `path` is where the item is now (differs from the request when the server kept both).
    case done(path: String, entry: Dirent?)
    /// The server's copy moved on: ours was kept as `copyPath`, the original name holds the server's version.
    case keptBoth(serverEntry: Dirent?, copyPath: String, copyEntry: Dirent?)
    /// A delete was refused because the server's copy changed since the person last saw it (nothing deleted).
    case deleteRefused(serverEntry: Dirent?)
    /// Our edit holds the name, but versions saved elsewhere between our check and our commit (a stock
    /// server cannot refuse them atomically) were replaced: they were put back as `theirsPaths` (153).
    case doneRescued(path: String, entry: Dirent?, theirsPaths: [String])
}

/// Whether the server enforces expected_file_id at commit time (fileserver patch 0008). Found out by the
/// first small update (a probe that never writes on a server with the extension); nil until then.
public final class PreconditionSupport: Sendable {
    private let value: Mutex<Bool?>
    public init(_ v: Bool? = nil) { value = Mutex(v) }
    public var known: Bool? { value.withLock { $0 } }
    func set(_ v: Bool) { value.withLock { $0 = v } }
}

/// What the server's fork offers beyond expected_file_id (server-info `features`, finding 245): read by
/// the executor on each write, refreshed by the engine with the file-id check (every 10 minutes).
public final class ForkFeatures: Sendable {
    private let info: Mutex<ServerInfo?>
    public init(_ info: ServerInfo? = nil) { self.info = Mutex(info) }
    func set(_ i: ServerInfo) { info.withLock { $0 = i } }
    private func has(_ f: (ServerInfo) -> Bool) -> Bool { info.withLock { $0.map(f) ?? false } }
    public var conditionalOps: Bool { has(\.supportsConditionalOps) }
    public var uploadSessions: Bool { has(\.supportsUploadSessions) }
    public var nonBMPNames: Bool { has(\.supportsNonBMPNames) }
    public var caseInsensitiveNames: Bool { has(\.supportsCaseInsensitiveNames) }
}

public enum ExecutorError: Error, Equatable, Sendable {
    /// failOnConflict: the server's version is not the one edited; nothing was written.
    case serverVersionConflict
    /// A folder delete without `.recursive` found the folder not empty on the server.
    case directoryNotEmpty
    /// A move or rename found another item holding the target name; nothing was changed.
    case targetExists
    /// Our write committed something other than what we sent (never recorded as ours).
    case resultMismatch(String)
    /// The item is not at the entry's path any more, it is at this one (finding 190b): the engine aims
    /// the entry there and runs it again.
    case moved(to: String)
}

/// Executes journal entries against the server and decides recovery. Stateless apart from what it learns
/// about the server; the SyncEngine owns the journal rows and the identity map.
public struct OperationExecutor: Sendable {
    public let client: SeafileClient
    public var namer: ConflictNamer
    /// Files above this go block by block (dedup, resumable without re-sending); smaller ones in one POST.
    public var blockUploadThreshold: Int64 = 32 << 20
    /// Updates up to this size may carry the feature probe (a server with the extension refuses them once).
    public var probeMaxBytes: Int64 = 4 << 20
    public let precondition: PreconditionSupport
    public var features = ForkFeatures()
    /// Test seam (finding 153): runs after the version check, just before the commit.
    public var beforeCommit: (@Sendable () async throws -> Void)?
    /// Set when the server is known to run the expected_file_id extension (tests, or a remembered probe).
    public var serverEnforcesPrecondition: Bool {
        get { precondition.known == true }
        set { precondition.set(newValue) }
    }

    public init(client: SeafileClient, namer: ConflictNamer, precondition: PreconditionSupport = PreconditionSupport()) {
        self.client = client; self.namer = namer; self.precondition = precondition
    }

    /// What the engine knows at run time that the journal row does not carry.
    public struct Context: Sendable {
        public var mtime: Date?
        /// failOnConflict (macOS 26): report a server-side change instead of keeping both.
        public var failOnConflict = false
        /// Folder deletes: whether the system asked for a recursive delete, and the subtree as we know it
        /// (relative path -> entry id). Anything else on the server below the folder refuses the delete.
        public var recursive = true
        public var knownSubtree: [String: String]?
        /// The library treats names that differ only in case as one (the fork, 245): a name held in another
        /// case is taken. For a move into another library, the target library's setting.
        public var caseInsensitive = false
        /// Uploads over one chunk go through the fork's upload session (245): which one to continue, and
        /// where to record a new one. Nil: no sessions (block path or chunked update-api).
        public var uploadSession: SessionResume?
        /// Bytes sent so far, as they go (Finder's upload progress, review finding 40).
        public var progress: (@Sendable (Int64) -> Void)?
        /// Versions our own earlier writes of the item sent (finding 189). Found on the server instead of
        /// the base, one of them landed (a kill or a cancellation after the commit): it is the base.
        public var ownVersions: Set<ObjectID> = []
        /// Where the item is now on the server, asked when nothing is at the entry's path (finding 190b);
        /// nil: not found anywhere, gone.
        public var relocate: (@Sendable () async -> String?)?
        public init(mtime: Date? = nil) { self.mtime = mtime }
    }

    static func split(_ path: String) -> (dir: String, name: String) {
        let i = path.lastIndex(of: "/")!
        let d = String(path[..<i])
        return (d.isEmpty ? "/" : d, String(path[path.index(after: i)...]))
    }

    static func join(_ dir: String, _ name: String) -> String { (dir == "/" ? "" : dir) + "/" + name }

    /// The name an in-progress move parks the item under (unique per operation, so a step never touches
    /// someone else's file).
    static func parkingName(_ e: JournalEntry) -> String { ".sfp-moving-" + String(e.opID.prefix(12)) }

    func source(_ e: JournalEntry) throws -> any UploadSource {
        guard let f = e.stagedFile else { throw SeafileError.corrupt("no staged content for \(e.opID)") }
        var src = try FileSource(url: URL(fileURLWithPath: f))
        src.stagedBinding = e.stagedBinding
        _ = try src.checkedDigest()
        return src
    }

    /// A dirent for what we just committed, from the server's answer (never a later read-back, which may
    /// already show someone else's version).
    static func entry(_ r: UploadResult, mtime: Date?) -> Dirent {
        Dirent(id: r.fileID, mode: Dirent.fileMode, mtime: Int64((mtime ?? Date()).timeIntervalSince1970), name: r.name, size: r.size)
    }

    public func execute(_ e: JournalEntry, mtime: Date? = nil) async throws -> WriteOutcome {
        try await execute(e, Context(mtime: mtime))
    }

    public func execute(_ e: JournalEntry, _ ctx: Context) async throws -> WriteOutcome {
        let (dir, name) = Self.split(e.path)
        switch e.kind {
        case .createFile:
            let src = try source(e)
            // Same content already at the name (a retried or re-imported create): that is our item.
            if let d = try await client.dirent(e.repo, path: e.path) {
                if !d.isDirectory, let exp = e.expectedFileID, d.id == exp { return .done(path: Self.join(dir, d.name), entry: d) }
            }
            let opts = Self.options(ctx)
            let r = src.size > blockUploadThreshold && ctx.uploadSession == nil
                ? try await client.uploadByBlocks(e.repo, parentDir: dir, name: name, source: src, mtime: ctx.mtime, progress: ctx.progress)
                : try await client.upload(e.repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist, options: opts)
            if let exp = e.expectedFileID, r.fileID != exp { throw ExecutorError.resultMismatch("created \(r.fileID), sent \(exp)") }
            let finalPath = Self.join(dir, r.name)
            let mine = Self.entry(r, mtime: ctx.mtime)
            if r.keptBoth { return .keptBoth(serverEntry: try await client.dirent(e.repo, path: e.path), copyPath: finalPath, copyEntry: mine) }
            return .done(path: finalPath, entry: mine)

        case .createDirectory where PackageTree.isPackage(e.stagedFile):
            return try await createPackage(e, ctx, local: URL(fileURLWithPath: e.stagedFile!)) // 250

        case .modifyPackage:
            guard let d = try await client.dirent(e.repo, path: e.path), d.isDirectory, let staged = e.stagedFile else { throw SeafileError.notFound }
            let p = Self.join(dir, d.name)
            return .done(path: p, entry: try await putPackage(e.repo, path: p, local: URL(fileURLWithPath: staged), prune: true))

        case .createDirectory:
            // what holds the name already: a folder is merged into, a file gets ours alongside (keep both)
            func existing(ignoringCase: Bool) async throws -> WriteOutcome? {
                guard let d = try await client.dirent(e.repo, path: e.path, ignoringCase: ignoringCase) else { return nil }
                if d.isDirectory { return .done(path: Self.join(dir, d.name), entry: d) }
                let copy = Self.join(dir, try await freeName(e.repo, dir: dir, for: name, ignoringCase: ignoringCase))
                try await client.makeDirectory(e.repo, path: copy)
                return .keptBoth(serverEntry: d, copyPath: copy, copyEntry: try await client.dirent(e.repo, path: copy))
            }
            if let done = try await existing(ignoringCase: ctx.caseInsensitive) { return done }
            try await ensureFolders(e.repo, dir)
            do { try await client.makeDirectory(e.repo, path: e.path) } catch SeafileError.nameCollision(let held) {
                // the fork refused a case twin (finding 245): one made since we looked, or a library set to
                // ignore case since we last asked. The same as finding it before: merge or keep both.
                if let done = try await existing(ignoringCase: true) { return done }
                throw SeafileError.nameCollision(existing: held)
            }
            return .done(path: e.path, entry: try await client.dirent(e.repo, path: e.path))

        case .modify:
            return try await modify(e, ctx)

        case .move:
            return try await move(e, ctx)

        case .moveAcross:
            return try await moveAcross(e, ctx)

        case .delete:
            guard let current = try await client.dirent(e.repo, path: e.path) else {
                // renamed or moved on the server before we heard of it: the delete follows (190b)
                if let p = await ctx.relocate?(), nfc(p) != nfc(e.path) { throw ExecutorError.moved(to: p) }
                return .done(path: e.path, entry: nil)
            }
            if !current.isDirectory, let base = e.baseFileID, current.id != base {
                return .deleteRefused(serverEntry: current) // changed elsewhere since the person last saw it
            }
            if current.isDirectory {
                let below: [String: Dirent]
                do { below = try await client.subtree(e.repo, path: e.path) }
                catch where !SeafileClient.isCancellation(error) && !(error is CancellationError) && error as? SeafileError != .unauthorized {
                    // one recursive listing too large to read (over the response limit) made a big folder
                    // impossible to delete (finding 239): the same, folder by folder
                    below = try await client.subtreeByFolders(e.repo, path: e.path)
                }
                if !ctx.recursive && !below.isEmpty { throw ExecutorError.directoryNotEmpty }
                // Only what the person could see goes to the trash: anything on the server the map doesn't
                // know (added or changed elsewhere) refuses the whole delete.
                if let known = ctx.knownSubtree {
                    let knownN = Dictionary(known.map { (nfc($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
                    for (rel, d) in below where d.isRegularFile && knownN[nfc(rel)] != d.id.hex {
                        return .deleteRefused(serverEntry: current)
                    }
                    for (rel, d) in below where d.isDirectory && knownN[nfc(rel)] == nil { return .deleteRefused(serverEntry: current) }
                }
            }
            // the fork checks, inside the commit, that it is still what we just compared (finding 245): a
            // change in between refuses the delete instead of trashing it
            do {
                try await client.delete(e.repo, path: Self.join(dir, current.name), isDirectory: current.isDirectory,
                                        expectedID: features.conditionalOps ? current.id : nil)
            } catch SeafileError.preconditionFailed(let now) {
                guard now != nil, let d = try await client.dirent(e.repo, path: e.path) else { return .done(path: e.path, entry: nil) }
                return .deleteRefused(serverEntry: d)
            }
            return .done(path: e.path, entry: nil)
        }
    }

    /// Creates the missing folders of `dir` (a parent deleted on the server while we had edits in it).
    func ensureFolders(_ repo: RepoID, _ dir: String) async throws {
        guard dir != "/" else { return }
        if let d = try await client.dirent(repo, path: dir), d.isDirectory { return }
        try await ensureFolders(repo, Self.split(dir).dir)
        try await client.makeDirectory(repo, path: dir)
    }

    // MARK: modify

    func modify(_ e: JournalEntry, _ ctx: Context) async throws -> WriteOutcome {
        guard var base = e.baseFileID else { throw SeafileError.corrupt("modify without a base version") }
        let (dir, name) = Self.split(e.path)
        let src = try source(e)
        let expected = e.expectedFileID
        func verified(_ r: UploadResult) throws -> Dirent {
            if let x = expected, r.fileID != x { throw ExecutorError.resultMismatch("stored \(r.fileID), sent \(x)") }
            return Self.entry(r, mtime: ctx.mtime)
        }
        do {
            guard let current = try await client.dirent(e.repo, path: e.path) else {
                // renamed or moved on the server before we heard of it: the edit follows (190b)
                if let p = await ctx.relocate?(), nfc(p) != nfc(e.path) { throw ExecutorError.moved(to: p) }
                // Deleted on the server while edited here (finding 12): put it back where it was.
                if ctx.failOnConflict { throw ExecutorError.serverVersionConflict }
                try await ensureFolders(e.repo, dir)
                let opts = Self.options(ctx)
                let r = try await client.upload(e.repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist, options: opts)
                return .done(path: Self.join(dir, r.name), entry: try verified(r))
            }
            if let x = expected, current.id == x { return .done(path: e.path, entry: current) } // already there
            if current.id != base, ctx.ownVersions.contains(current.id) {
                base = current.id // our own earlier save of this item is there: build on it (finding 189)
            }
            guard current.id == base else { throw SeafileError.conflict(serverFileID: current.id) }
            let target = current.name
            var opts = Self.options(ctx)
            switch precondition.known {
            case true?:
                opts.serverEnforcesPrecondition = true
                let r = try await client.upload(e.repo, parentDir: dir, name: target, source: src, precondition: .expectFileID(base), options: opts)
                return .done(path: e.path, entry: try verified(r))
            case nil where src.size <= probeMaxBytes:
                opts.probeExpectedFileID = ObjectID(String(repeating: "0", count: 39) + "1")
                opts.beforePost = beforeCommit
                do {
                    let r = try await client.upload(e.repo, parentDir: dir, name: target, source: src, precondition: .expectFileID(base), options: opts)
                    precondition.set(false) // a stock server ignored the field and updated (after our check)
                    let mine = try verified(r)
                    // what landed between our check and our update is put back beside ours (finding 153)
                    let saved = try await rescueLost(e, mine: r.fileID, base: base)
                    return saved.isEmpty ? .done(path: e.path, entry: mine) : .doneRescued(path: e.path, entry: mine, theirsPaths: saved)
                } catch SeafileError.conflict(let cur?) where cur != base {
                    // refused the probe, naming another version: someone saved after our check. Only a server
                    // with the extension refuses a probe, so that is known too; then keep both as below.
                    precondition.set(true)
                    throw SeafileError.conflict(serverFileID: cur)
                } catch SeafileError.conflict(let cur?) where cur == base {
                    precondition.set(true) // refused the probe, naming the version we expect: the extension is there
                    opts.probeExpectedFileID = nil; opts.serverEnforcesPrecondition = true
                    let r = try await client.upload(e.repo, parentDir: dir, name: target, source: src, precondition: .expectFileID(base), options: opts)
                    return .done(path: e.path, entry: try verified(r))
                }
            case _ where ctx.uploadSession != nil && src.size > Int64(opts.chunkSize):
                // an upload session checks expected_file_id inside its commit (245): no probe, no window
                let r = try await client.upload(e.repo, parentDir: dir, name: target, source: src, precondition: .expectFileID(base), options: opts)
                return .done(path: e.path, entry: try verified(r))
            default:
                return try await modifyNarrowWindow(e, base: base, target: target, ctx)
            }
        } catch SeafileError.conflict {
            if ctx.failOnConflict { throw ExecutorError.serverVersionConflict }
            // Someone else saved first (web, another Mac). Keep both: theirs keeps the name, ours is a copy.
            let server = try await client.dirent(e.repo, path: e.path)
            // unless what is there now is exactly ours (another write of ours landed it): done (finding 191)
            if let x = expected, let server, server.id == x { return .done(path: e.path, entry: server) }
            let copyName = try await freeName(e.repo, dir: dir, for: name)
            let opts = Self.options(ctx)
            let r = try await client.upload(e.repo, parentDir: dir, name: copyName, source: src, precondition: .mustNotExist, options: opts)
            return .keptBoth(serverEntry: server, copyPath: Self.join(dir, r.name), copyEntry: try verified(r))
        }
    }

    /// A stock server can't refuse a stale update atomically. Narrow the window to one round trip: send
    /// the blocks first, check the version, then commit (replace). Afterwards read the file's history: if
    /// the version just before ours is not the one edited, someone saved in that instant, and their
    /// version is put back beside ours (nothing is lost, review finding 7).
    func modifyNarrowWindow(_ e: JournalEntry, base: ObjectID, target: String, _ ctx: Context) async throws -> WriteOutcome {
        let (dir, _) = Self.split(e.path)
        let src = try source(e)
        let hashed = try await ContentHasher().hashInBackground(src) // off every actor (finding 29)
        if let x = e.expectedFileID, hashed.fileID != x { throw ExecutorError.resultMismatch("staged copy changed: \(hashed.fileID), journal \(x)") }
        try await client.pushBlocks(e.repo, hashed: hashed, source: src, progress: ctx.progress)
        // the version checked right before the commit (the window is this one round trip)
        guard let now = try await client.fileID(e.repo, path: e.path) else { throw SeafileError.conflict(serverFileID: nil) }
        guard now == base else { throw SeafileError.conflict(serverFileID: now) }
        try await beforeCommit?()
        let (fid, _) = try await client.commitBlocks(e.repo, dir: dir, name: target, hashed: hashed, replace: true, mtime: ctx.mtime)
        guard fid == hashed.fileID else { throw ExecutorError.resultMismatch("stored \(fid), sent \(hashed.fileID)") }
        let mine = Dirent(id: fid, mode: Dirent.fileMode, mtime: Int64((ctx.mtime ?? Date()).timeIntervalSince1970), name: target, size: hashed.size)
        // the commit chain, not the file history API, which scans a fixed number of commits (finding 153)
        let saved = try await rescueLost(e, mine: fid, base: base)
        return saved.isEmpty ? .done(path: e.path, entry: mine) : .doneRescued(path: e.path, entry: mine, theirsPaths: saved)
    }

    /// Commits an existing file object (its blocks are on the server) under a new name.
    func restore(_ repo: RepoID, file: ObjectID, dir: String, name: String) async throws {
        guard case .file(let f)? = try await client.fsObjects(repo, [file])[file] else { throw SeafileError.corrupt("\(file) is not a file") }
        let sizes = try await client.blockMap(repo, file: file)
        let hashed = ContentHasher.Result(size: f.size, blockIDs: f.blockIDs, fileID: file, blockSizes: sizes.map { Int($0) })
        _ = try await client.commitBlocks(repo, dir: dir, name: name, hashed: hashed, replace: false, mtime: nil)
    }

    // MARK: move

    /// Rename and/or move, resumable from any step (review findings 8, 15): the item is found at its
    /// source, its parking name in the source or target folder, or the target; every step names our
    /// item, never a name someone else may hold.
    /// A move into another library (review findings 42, 63): Seafile's sync-batch-move lands it under its
    /// own name in the target folder, then a rename gives it the new name. Each step is checked on the
    /// server first, so a re-run after a crash picks up where the last one stopped.
    /// `ctx.caseInsensitive` is the target library's setting: a name held there in another case is taken.
    func moveAcross(_ e: JournalEntry, _ ctx: Context = Context()) async throws -> WriteOutcome {
        guard let target = e.targetPath, let tRepo = e.targetRepo else { throw SeafileError.corrupt("move without a target") }
        let (sdir, name) = Self.split(e.path)
        let (tdir, tname) = Self.split(target)
        let landed = Self.join(tdir, name)
        let ci = ctx.caseInsensitive
        if let src = try await client.dirent(e.repo, path: e.path) {
            if !src.isDirectory, let b = e.baseFileID, src.id != b { throw SeafileError.conflict(serverFileID: src.id) }
            if try await client.dirent(tRepo, path: target, ignoringCase: ci) != nil { throw ExecutorError.targetExists }
            if nfc(tname) != nfc(name), try await client.dirent(tRepo, path: landed, ignoringCase: ci) != nil { throw ExecutorError.targetExists }
            do {
                try await client.move(e.repo, path: e.path, toRepo: tRepo, toDir: tdir, expectedID: expected(src, e))
            } catch SeafileError.preconditionFailed(let now) {
                throw SeafileError.conflict(serverFileID: now) // changed since we compared: nothing moved
            } catch {
                // a lost answer: gone from the source and present at the target means it happened
                guard try await client.dirent(e.repo, path: e.path) == nil, try await client.dirent(tRepo, path: landed) != nil else { throw error }
            }
        } else if let d = try await client.dirent(tRepo, path: target) {
            return .done(path: Self.landed(target, d), entry: d) // finished before
        }
        if tname != name {
            guard let l = try await client.dirent(tRepo, path: landed) else { throw SeafileError.notFound }
            do { try await client.rename(tRepo, path: landed, to: tname, isDirectory: l.isDirectory) }
            catch SeafileError.nameCollision(let held) {
                // a case twin of the new name in the target (finding 245): as a refused rename, nothing
                // changes, so the item goes back where it was rather than wait in the target under its old name
                try await client.move(tRepo, path: landed, toRepo: e.repo, toDir: sdir)
                throw SeafileError.nameCollision(existing: held)
            }
        }
        guard let done = try await client.dirent(tRepo, path: target) else { throw SeafileError.corrupt("moved item not found at \(target)") }
        return .done(path: Self.landed(target, done), entry: done)
    }

    /// Where a move landed: the target's folder with the name the server answered (finding 214: our NFD
    /// spelling was recorded where the server keeps another, so children were asked for at a path that
    /// 404s, "deleted on the server" until the next sync).
    static func landed(_ target: String, _ d: Dirent?) -> String {
        guard let d else { return target }
        let (dir, name) = split(target)
        return nfc(d.name) == nfc(name) ? join(dir, d.name) : target
    }

    static func options(_ ctx: Context) -> UploadOptions {
        var o = UploadOptions(); o.mtime = ctx.mtime; o.progress = ctx.progress; o.session = ctx.uploadSession
        return o
    }

    /// The id a conditional rename, move or delete names (finding 245): a file's base version when the
    /// fork offers conditional ops; nil (unconditional, the check-then-act guards of 189-191 and 190b
    /// alone) on a server without them, and for folders, whose id changes with anything inside.
    func expected(_ d: Dirent, _ e: JournalEntry) -> ObjectID? {
        guard features.conditionalOps, !d.isDirectory else { return nil }
        return e.baseFileID ?? d.id
    }

    /// A refused conditional step is a version conflict, as the client-side check would have found.
    func conditional(_ step: () async throws -> Void) async throws {
        do { try await step() } catch SeafileError.preconditionFailed(let now) { throw SeafileError.conflict(serverFileID: now) }
    }

    func move(_ e: JournalEntry, _ ctx: Context = Context()) async throws -> WriteOutcome {
        guard let target = e.targetPath else { throw SeafileError.corrupt("move without a target") }
        let (dir, name) = Self.split(e.path)
        let (tdir, tname) = Self.split(target)
        let park = Self.parkingName(e)
        let srcPark = Self.join(dir, park), dstPark = Self.join(tdir, park)
        func check(_ d: Dirent) throws { if !d.isDirectory, let b = e.baseFileID, d.id != b { throw SeafileError.conflict(serverFileID: d.id) } }

        var at: String
        var isDir: Bool
        if let d = try await client.dirent(e.repo, path: dstPark), tdir != dir { at = dstPark; isDir = d.isDirectory }
        else if let d = try await client.dirent(e.repo, path: srcPark) { at = srcPark; isDir = d.isDirectory }
        else if let d = try await client.dirent(e.repo, path: e.path) {
            try check(d)
            let same: (String) -> Bool = { ctx.caseInsensitive ? NameRules.caseKey($0) == NameRules.caseKey(name) : nfc($0) == nfc(name) }
            if let t = try await client.dirent(e.repo, path: target, ignoringCase: ctx.caseInsensitive), !(tdir == dir && same(t.name)) {
                throw ExecutorError.targetExists // never replace what holds the target name (Finder: filenameCollision, finding 43)
            }
            isDir = d.isDirectory
            let want = expected(d, e)
            if tdir == dir {
                try await conditional { try await client.rename(e.repo, path: Self.join(dir, d.name), to: tname, isDirectory: isDir, expectedID: want) }
                let d = try await client.dirent(e.repo, path: target)
                return .done(path: Self.landed(target, d), entry: d)
            }
            try await conditional { try await client.rename(e.repo, path: Self.join(dir, d.name), to: park, isDirectory: isDir, expectedID: want) }
            at = srcPark
        } else if let t = try await client.dirent(e.repo, path: target) {
            return .done(path: Self.landed(target, t), entry: t) // finished before
        } else {
            if let p = await ctx.relocate?(), nfc(p) != nfc(e.path) { throw ExecutorError.moved(to: p) } // 190b
            throw SeafileError.notFound
        }
        // A case twin refused (finding 245), as a refused rename leaves everything as it was: the parked
        // item goes back to its own name and folder, then the refusal is reported.
        func unpark(_ held: String?) async throws -> Never {
            if at == dstPark { try await client.move(e.repo, path: dstPark, toRepo: e.repo, toDir: dir); at = srcPark }
            try await client.rename(e.repo, path: srcPark, to: name, isDirectory: isDir)
            throw SeafileError.nameCollision(existing: held)
        }
        if at == srcPark && tdir != dir {
            if tdir != "/", try await client.dirent(e.repo, path: tdir) == nil { throw SeafileError.notFound }
            do { try await client.move(e.repo, path: srcPark, toRepo: e.repo, toDir: tdir) }
            catch SeafileError.nameCollision(let held) { try await unpark(held) }
            at = dstPark
            guard try await client.dirent(e.repo, path: dstPark) != nil else { throw SeafileError.corrupt("moved item not found at \(dstPark)") }
        }
        if let t = try await client.dirent(e.repo, path: target, ignoringCase: ctx.caseInsensitive) {
            if nfc(t.name) != nfc(tname) { try await unpark(t.name) } // only the case differs
            throw SeafileError.conflict(serverFileID: nil)
        }
        do { try await client.rename(e.repo, path: at, to: tname, isDirectory: isDir) }
        catch SeafileError.nameCollision(let held) { try await unpark(held) }
        let done = try await client.dirent(e.repo, path: target)
        if let done, !done.isDirectory, let b = e.baseFileID, done.id != b {
            throw ExecutorError.resultMismatch("moved item at \(target) is \(done.id), expected \(b)")
        }
        return .done(path: Self.landed(target, done), entry: done)
    }

    /// `ignoringCase`: free after folding, as a case-insensitive library compares names (245).
    func freeName(_ repo: RepoID, dir: String, for name: String, ignoringCase: Bool = false) async throws -> String {
        let key: @Sendable (String) -> String = { ignoringCase ? NameRules.caseKey($0) : nfc($0) }
        let names = try await client.listDirectory(repo, path: dir).map(\.name)
        let taken = Set(names.map(key))
        return namer.copyName(for: name, taken: { taken.contains(key($0)) })
    }

    public enum Recovery: Sendable, Equatable {
        case alreadyDone(WriteOutcome)
        case retry
        case abandon(String) // the world moved on (e.g. source gone): record and let the change feed report it
    }

    /// Decides, by asking the server, whether an interrupted write happened.
    /// `relocate`: where the item is now when nothing is at its path (finding 190b); then the write is
    /// run again (and follows it), never called done or abandoned.
    public func recover(_ e: JournalEntry, relocate: (@Sendable () async -> String?)? = nil) async throws -> Recovery {
        func elsewhere() async -> Bool { if let p = await relocate?() { return nfc(p) != nfc(e.path) }; return false }
        let (dir, name) = Self.split(e.path)
        switch e.kind {
        case .createFile:
            if let d = try await client.dirent(e.repo, path: e.path), let exp = e.expectedFileID, d.id == exp {
                return .alreadyDone(.done(path: Self.join(dir, d.name), entry: d))
            }
            if let exp = e.expectedFileID, let n = try await client.findName(e.repo, dir: dir, fileID: exp, like: name) {
                let p = Self.join(dir, n)
                return .alreadyDone(.keptBoth(serverEntry: try await client.dirent(e.repo, path: e.path), copyPath: p,
                                              copyEntry: try await client.dirent(e.repo, path: p)))
            }
            return .retry
        case .createDirectory:
            // a package's folder may be there with only part of its tree: re-run, which sends the rest (250)
            if PackageTree.isPackage(e.stagedFile) { return .retry }
            if let d = try await client.dirent(e.repo, path: e.path), d.isDirectory { return .alreadyDone(.done(path: e.path, entry: d)) }
            return .retry
        case .modifyPackage:
            return .retry // idempotent: what already matches is not sent again
        case .modify:
            let d = try await client.dirent(e.repo, path: e.path)
            if let d, let exp = e.expectedFileID, d.id == exp {
                // a crash between our commit and the rescue: rescue again (idempotent) before finishing (153)
                if precondition.known != true, let base = e.baseFileID, base != exp {
                    let saved = try await rescueLost(e, mine: exp, base: base)
                    if !saved.isEmpty { return .alreadyDone(.doneRescued(path: e.path, entry: d, theirsPaths: saved)) }
                }
                return .alreadyDone(.done(path: e.path, entry: d))
            }
            // a keep-both copy of ours that landed before the interruption (finding 15): our namer's name
            if let exp = e.expectedFileID, let n = try await client.findName(e.repo, dir: dir, fileID: exp, like: name, device: namer.deviceName), nfc(n) != nfc(name) {
                let p = Self.join(dir, n)
                return .alreadyDone(.keptBoth(serverEntry: d, copyPath: p, copyEntry: try await client.dirent(e.repo, path: p)))
            }
            return .retry // base or someone else's version (execute() keeps both), or deleted (execute() puts it back)
        case .move:
            guard let t = e.targetPath else { return .abandon("no target") }
            let (tdir, _) = Self.split(t)
            let park = Self.parkingName(e)
            if try await client.dirent(e.repo, path: Self.join(dir, park)) != nil { return .retry }
            if tdir != dir, try await client.dirent(e.repo, path: Self.join(tdir, park)) != nil { return .retry }
            let src = try await client.dirent(e.repo, path: e.path), dst = try await client.dirent(e.repo, path: t)
            if src == nil, let dst { return .alreadyDone(.done(path: t, entry: dst)) }
            if src != nil { return .retry }
            if await elsewhere() { return .retry }
            return .abandon("neither source nor target exists")
        case .delete:
            if try await client.dirent(e.repo, path: e.path) != nil { return .retry }
            return await elsewhere() ? .retry : .alreadyDone(.done(path: e.path, entry: nil))
        case .moveAcross:
            guard let t = e.targetPath, let tRepo = e.targetRepo else { return .abandon("no target") }
            let src = try await client.dirent(e.repo, path: e.path), dst = try await client.dirent(tRepo, path: t)
            if src == nil, let dst { return .alreadyDone(.done(path: t, entry: dst)) }
            let landed = Self.join(Self.split(t).dir, name)
            if src != nil { return .retry } // not started
            if try await client.dirent(tRepo, path: landed) != nil { return .retry } // moved; the rename is left
            return .abandon("neither source nor target exists")
        }
    }
}
