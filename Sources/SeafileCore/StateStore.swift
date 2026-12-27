import Foundation

/// Everything a domain must remember, in one SQLite file in the extension's state directory (shared with the
/// app through the App Group): libraries, the identity map, per-library sync anchors, a change log the
/// enumerators read from, the write journal and the conflict list.
public actor StateStore {
    let db: SQLiteDB
    public static let schemaVersion: Int64 = 14
    /// Pre-v14 builds would bypass delete holds after migration from meta.
    public static let compatVersion: Int64 = 14

    /// A store this build must not open: written by a build whose changes it would misread (rollback,
    /// ARCHITECTURE.md "Updates"). Nothing in the file is changed.
    public enum OpenError: Error, Equatable, Sendable, CustomStringConvertible {
        case newerStore(stored: Int64, needs: Int64, current: Int64)
        public var description: String {
            switch self {
            case .newerStore(let stored, let needs, let current):
                "This account's sync database was written by a newer version of Seafile (schema \(stored), needs \(needs) or later; this version has \(current)). Update Seafile to go on; nothing was changed."
            }
        }
    }

    /// `path` nil = in memory (tests).
    public init(path: String?) throws {
        try self.init(path: path, schema: Self.schemaVersion, compat: Self.compatVersion)
    }

    /// Test seam: open as a build with this schema and compat version (a previous or a later build).
    init(path: String?, schema: Int64, compat: Int64) throws {
        db = try SQLiteDB(path: path)
        try Self.checkCompatible(db, schema: schema)
        try Self.migrate(db, schema: schema, compat: compat)
    }

    /// The stored schema and compat markers, nil when absent (a new store, or one from before the marker).
    static func markers(_ db: SQLiteDB) throws -> (schema: Int64?, compat: Int64?) {
        let hasMeta = try !db.query("SELECT name FROM sqlite_master WHERE type='table' AND name='meta'").isEmpty
        guard hasMeta else { return (nil, nil) }
        func read(_ k: String) throws -> Int64? {
            try db.query("SELECT value FROM meta WHERE key=?", [.text(k)]).first?[0].text.flatMap { Int64($0) }
        }
        return (try read("schema"), try read("schema_compat"))
    }

    /// Refuses, before anything is written, a store whose compat marker is above `schema`.
    static func checkCompatible(_ db: SQLiteDB, schema: Int64) throws {
        let m = try markers(db)
        if let needs = m.compat, needs > schema { throw OpenError.newerStore(stored: m.schema ?? needs, needs: needs, current: schema) }
    }

    static func migrate(_ db: SQLiteDB, schema schemaVersion: Int64 = StateStore.schemaVersion, compat: Int64 = StateStore.compatVersion) throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS libraries(repo TEXT PRIMARY KEY, name TEXT NOT NULL, type TEXT NOT NULL,
            permission TEXT NOT NULL, encrypted INTEGER NOT NULL, version INTEGER NOT NULL, head TEXT);
        CREATE TABLE IF NOT EXISTS items(id TEXT PRIMARY KEY, repo TEXT NOT NULL, parent TEXT NOT NULL,
            path TEXT NOT NULL, fs_id TEXT NOT NULL, mode INTEGER NOT NULL, mtime INTEGER NOT NULL,
            size INTEGER NOT NULL, dirty INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS items_parent ON items(parent);
        CREATE TABLE IF NOT EXISTS anchors(repo TEXT PRIMARY KEY, commit_id TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS changelog(gen INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT NOT NULL,
            deleted INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS journal(op_id TEXT PRIMARY KEY, kind TEXT NOT NULL, item_id TEXT NOT NULL,
            repo TEXT NOT NULL, path TEXT NOT NULL, target_path TEXT, base_fs_id TEXT, staged_file TEXT,
            expected_fs_id TEXT, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
            created REAL NOT NULL, updated REAL NOT NULL, last_error TEXT, result_fs_id TEXT, result_name TEXT, target_repo TEXT);
        CREATE INDEX IF NOT EXISTS journal_state ON journal(state);
        CREATE TABLE IF NOT EXISTS pins(item_id TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS local_meta(item_id TEXT PRIMARY KEY, tag_data BLOB, last_used REAL, favorite_rank INTEGER);
        CREATE TABLE IF NOT EXISTS conflicts(id INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT NOT NULL,
            repo TEXT NOT NULL, path TEXT NOT NULL, copy_path TEXT, reason TEXT NOT NULL, created REAL NOT NULL,
            resolved INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS trashed(item_id TEXT PRIMARY KEY, repo TEXT NOT NULL, path TEXT NOT NULL,
            is_dir INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, fs_id TEXT, commit_id TEXT,
            trashed_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS server_ids(item_id TEXT PRIMARY KEY, repo TEXT NOT NULL, uuid TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS server_ids_uuid ON server_ids(uuid);
        """)
        // v7: server_ids, the fork's stable ids for items (finding 186; the table above, created if missing).
        // Kept apart from items so learning an id never puts an item in the change log.
        // v6: trashed, items moved to Finder's Trash (finding 151; the table above, created if missing)
        // v2: items.path_key (NFC of path) with UNIQUE(repo, path_key): one id per path, whatever the
        // normalization of the server's bytes (review finding 3; the identity map keeps the same invariant).
        let cols = try db.query("PRAGMA table_info(items)").compactMap { $0[1].text }
        if !cols.contains("path_key") {
            try db.transaction {
                try db.exec("ALTER TABLE items ADD COLUMN path_key TEXT")
                for r in try db.query("SELECT id, path FROM items") {
                    try db.query("UPDATE items SET path_key=? WHERE id=?", [.text(nfc(r[1].text ?? "")), .text(r[0].text ?? "")])
                }
                // keep one row per path if an older version left duplicates (the newest-looking wins)
                try db.exec("DELETE FROM items WHERE rowid NOT IN (SELECT MAX(rowid) FROM items GROUP BY repo, path_key)")
            }
        }
        try db.exec("CREATE UNIQUE INDEX IF NOT EXISTS items_path ON items(repo, path_key)")
        // v3: journal.target_repo, for moves into another library (review finding 63)
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("target_repo")) {
            try db.exec("ALTER TABLE journal ADD COLUMN target_repo TEXT")
        }
        // v4: libraries.mtime, the library's last change (review finding 77)
        if !(try db.query("PRAGMA table_info(libraries)").compactMap { $0[1].text }.contains("mtime")) {
            try db.exec("ALTER TABLE libraries ADD COLUMN mtime INTEGER")
        }
        // v5: journal.template_id, createItem's template identifier (review finding 81)
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("template_id")) {
            try db.exec("ALTER TABLE journal ADD COLUMN template_id TEXT")
        }
        // v8: journal.fail_reason, why a write keeps failing, as a public category (finding 201)
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("fail_reason")) {
            try db.exec("ALTER TABLE journal ADD COLUMN fail_reason TEXT")
        }
        // v9: journal.upload_session, the fork's upload session a write continues (finding 245)
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("upload_session")) {
            try db.exec("ALTER TABLE journal ADD COLUMN upload_session TEXT")
        }
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("session_sha256")) {
            try db.exec("ALTER TABLE journal ADD COLUMN session_sha256 TEXT")
        }
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("staged_binding")) {
            try db.exec("ALTER TABLE journal ADD COLUMN staged_binding TEXT")
        }
        // v10: journal.answered_early, a large write the system was told was done before its upload
        // finished ("Large uploads and cancellation", ARCHITECTURE.md); an older build reads it as 0
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("answered_early")) {
            try db.exec("ALTER TABLE journal ADD COLUMN answered_early INTEGER")
        }
        // v11: journal.sends, how often a write was sent across launches (a reaped upload's attempts are
        // given back, so they don't say); an older build reads it as 0
        if !(try db.query("PRAGMA table_info(journal)").compactMap { $0[1].text }.contains("sends")) {
            try db.exec("ALTER TABLE journal ADD COLUMN sends INTEGER")
        }
        // v12: upload_leases, which process uploads a write answered early (the app or the extension,
        // "Uploads run by the app", ARCHITECTURE.md). A table of its own: journal rows are written whole
        // (INSERT OR REPLACE), which would reset lease columns. An older build doesn't read it.
        try db.exec("CREATE TABLE IF NOT EXISTS upload_leases(op_id TEXT PRIMARY KEY, owner TEXT NOT NULL, until REAL NOT NULL, handoff TEXT)")
        // v13: abandoned_sessions, upload sessions a closed write left on the server, DELETEd until the
        // server has them no more (their data is a temporary file there until then)
        try db.exec("CREATE TABLE IF NOT EXISTS abandoned_sessions(session_id TEXT PRIMARY KEY, repo TEXT NOT NULL, dir TEXT NOT NULL, update_link INTEGER NOT NULL, since REAL NOT NULL, tries INTEGER NOT NULL DEFAULT 0)")
        // v14: older readers would mistake migrated owners for unowned folders. Publish
        // the compatibility floor in the same transaction that consumes both legacy maps.
        try db.transaction {
            try db.exec("""
                CREATE TABLE IF NOT EXISTS create_owners(item_id TEXT PRIMARY KEY NOT NULL,
                    template TEXT NOT NULL, kind TEXT NOT NULL, held_at REAL);
                CREATE INDEX IF NOT EXISTS owners_held ON create_owners(held_at) WHERE held_at IS NOT NULL;
                CREATE INDEX IF NOT EXISTS journal_create_item ON journal(item_id, state, kind, template_id);
                CREATE INDEX IF NOT EXISTS journal_create_result ON journal(result_name, state, kind, template_id)
                    WHERE result_name IS NOT NULL;
                """)
            for key in [SyncEngine.ownersKey, SyncEngine.heldDeletesKey] {
                if let value = try db.query("SELECT value FROM meta WHERE key=?", [.text(key)]).first?[0].text {
                    try importOwnership(db, key: key, value: value)
                    try db.query("DELETE FROM meta WHERE key=?", [.text(key)])
                }
            }
            // Preserve a newer writer's declared rollback policy and never lower either marker.
            let current = try markers(db)
            if (current.schema ?? 0) <= schemaVersion {
                try db.query("INSERT OR REPLACE INTO meta(key, value) VALUES('schema', ?)", [.text(String(schemaVersion))])
                try db.query("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_compat', ?)", [.text(String(max(compat, current.compat ?? 0)))])
            }
        }
    }

    // An orphaned legacy hold has no trustworthy template. Keep it visible and guarded
    // with an empty, unclaimable template until the person confirms it.
    private static func importOwnership(_ db: SQLiteDB, key: String, value: String?) throws {
        let decoder = JSONDecoder()
        if key == SyncEngine.ownersKey {
            let owners = try decoder.decode([String: String].self, from: Data((value ?? "{}").utf8))
            for (id, raw) in owners {
                let parts = raw.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                let kind = parts.count == 2 ? OwnerKind(rawValue: String(parts[1])) ?? .unknown : .unknown
                try db.query("""
                    INSERT INTO create_owners(item_id,template,kind) VALUES(?,?,?)
                    ON CONFLICT(item_id) DO UPDATE SET template=excluded.template, kind=excluded.kind
                    """, [.text(id), .text(String(parts[0])), .text(kind.rawValue)])
            }
        } else {
            decoder.dateDecodingStrategy = .iso8601
            let holds = try decoder.decode([String: Date].self, from: Data((value ?? "{}").utf8))
            for (id, date) in holds {
                try db.query("""
                    INSERT INTO create_owners(item_id,template,kind,held_at) VALUES(?,'','unknown',?)
                    ON CONFLICT(item_id) DO UPDATE SET held_at=excluded.held_at
                    """, [.text(id), .double(date.timeIntervalSince1970)])
            }
        }
    }

    // Two indexed probes instead of decoding every completed write on legacy stores.
    func journalTemplates(answeredWith id: ItemID) throws -> Set<String> {
        let rows = try db.query("""
            SELECT template_id FROM journal WHERE item_id=? AND state='done' AND kind IN ('createFile','createDirectory')
            UNION
            SELECT template_id FROM journal WHERE result_name=? AND state='done' AND kind IN ('createFile','createDirectory')
            """, [.text(id.raw), .text(id.raw)])
        return Set(rows.compactMap { $0[0].text })
    }

    func owner(_ raw: String) throws -> Owner? {
        guard let row = try db.query("SELECT template,kind FROM create_owners WHERE item_id=?", [.text(raw)]).first else { return nil }
        return Owner(template: row[0].text ?? "", kind: OwnerKind(rawValue: row[1].text ?? "") ?? .unknown)
    }

    func owners() throws -> [String: Owner] {
        var result = [String: Owner]()
        for row in try db.query("SELECT item_id,template,kind FROM create_owners") {
            result[row[0].text!] = Owner(template: row[1].text!, kind: OwnerKind(rawValue: row[2].text!) ?? .unknown)
        }
        return result
    }

    func recordOwner(_ raw: String, template: String, kind: OwnerKind) throws {
        // A hold belongs to this particular handoff. A replay preserves its first timestamp.
        try db.query("""
            INSERT INTO create_owners(item_id,template,kind) VALUES(?,?,?)
            ON CONFLICT(item_id) DO UPDATE SET template=excluded.template, kind=excluded.kind, held_at=NULL
            WHERE template<>excluded.template OR kind<>excluded.kind
            """, [.text(raw), .text(template), .text(kind.rawValue)])
    }

    func claimAdoption(_ raw: String, template: String) throws -> Bool {
        try db.transaction {
            if let existing = try owner(raw) { return existing.template == template }
            try recordOwner(raw, template: template, kind: .adopted)
            return true
        }
    }

    func holdDelete(_ raw: String, owner: Owner) throws -> Bool {
        try db.transaction {
            try db.query("""
                UPDATE create_owners SET held_at=? WHERE item_id=? AND template=? AND kind=? AND held_at IS NULL
                """, [.double(Date().timeIntervalSince1970), .text(raw), .text(owner.template), .text(owner.kind.rawValue)])
            return try db.query("SELECT changes()")[0][0].int == 1
        }
    }

    func heldDeletes() throws -> [String: Date] {
        var result = [String: Date]()
        for row in try db.query("SELECT item_id,held_at FROM create_owners WHERE held_at IS NOT NULL") {
            result[row[0].text!] = Date(timeIntervalSince1970: row[1].doubleValue)
        }
        return result
    }

    func confirmHeldDelete(_ raw: String) throws -> Bool {
        try db.transaction {
            try db.query("""
                UPDATE create_owners SET kind='confirmed', held_at=NULL WHERE item_id=? AND held_at IS NOT NULL
                """, [.text(raw)])
            return try db.query("SELECT changes()")[0][0].int == 1
        }
    }

    // MARK: meta

    public func meta(_ key: String) throws -> String? { try db.query("SELECT value FROM meta WHERE key=?", [.text(key)]).first?[0].text }
    public func setMeta(_ key: String, _ value: String?) throws {
        // Legacy snapshot restores must update the same source of truth as a migration.
        if key == SyncEngine.ownersKey || key == SyncEngine.heldDeletesKey {
            return try db.transaction {
                if key == SyncEngine.ownersKey {
                    try db.exec("DELETE FROM create_owners WHERE held_at IS NULL")
                    try db.exec("UPDATE create_owners SET template='', kind='unknown'")
                } else {
                    try db.exec("UPDATE create_owners SET held_at=NULL WHERE held_at IS NOT NULL")
                }
                try Self.importOwnership(db, key: key, value: value)
            }
        }
        if let value { try db.query("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)", [.text(key), .text(value)]) }
        else { try db.query("DELETE FROM meta WHERE key=?", [.text(key)]) }
    }

    // MARK: trash anchors (finding 212)

    /// How many earlier trash generations an anchor can name; older ones have expired.
    static let trashGenerationsKept: UInt64 = 16

    /// The generation for the trash holding `ids`: the latest one when it holds the same, else a new one
    /// (the oldest beyond the kept number pruned).
    public func trashGeneration(for ids: Set<String>) throws -> UInt64 {
        let joined = ids.sorted().joined(separator: "\n")
        let latest = try meta("trash.gen").flatMap(UInt64.init) ?? 0
        if latest > 0, try meta("trash.ids.\(latest)") == joined { return latest }
        let next = latest + 1
        try db.transaction {
            try setMeta("trash.ids.\(next)", joined)
            try setMeta("trash.gen", String(next))
            if next > Self.trashGenerationsKept { try setMeta("trash.ids.\(next - Self.trashGenerationsKept)", nil) }
        }
        return next
    }

    /// The ids a trash generation held; nil: not kept (expired).
    public func trashIDs(generation: UInt64) throws -> Set<String>? {
        guard let s = try meta("trash.ids.\(generation)") else { return nil }
        return Set(s.split(separator: "\n").map(String.init))
    }

    // MARK: libraries

    /// Rewrites the library list, only when it differs from what is stored (it is refreshed often, review
    /// finding 58).
    public func saveLibraries(_ libs: [Library]) throws {
        let byName: (Library, Library) -> Bool = { $0.id.value < $1.id.value }
        if try libraries().sorted(by: byName) == libs.sorted(by: byName) { return }
        try db.transaction {
            try db.exec("DELETE FROM libraries")
            for l in libs {
                try db.query("INSERT INTO libraries(repo,name,type,permission,encrypted,version,head,mtime) VALUES(?,?,?,?,?,?,?,?)", [.text(l.id.value), .text(l.name), .text(l.type),
                    .text(l.permission), .int(l.encrypted ? 1 : 0), .int(Int64(l.version)), l.headCommitID.map { .text($0.hex) } ?? .null,
                    l.mtime.map { .int($0) } ?? .null])
            }
        }
    }

    public func libraries() throws -> [Library] {
        try db.query("SELECT repo,name,type,permission,encrypted,version,head,mtime FROM libraries ORDER BY name").compactMap { r in
            guard let id = r[0].text.flatMap(RepoID.init) else { return nil }
            return Library(id: id, name: r[1].text ?? "", type: r[2].text ?? "repo", permission: r[3].text ?? "r",
                           encrypted: r[4].int == 1, headCommitID: r[6].text.flatMap(ObjectID.init), version: Int(r[5].int ?? 1), mtime: r[7].int)
        }
    }

    // MARK: identity

    public func loadIdentity() throws -> IdentityMap {
        let rows = try db.query("SELECT id,repo,parent,path,fs_id,mode,mtime,size,dirty FROM items")
        return IdentityMap(records: rows.compactMap { r in
            guard let repo = r[1].text.flatMap(RepoID.init) else { return nil }
            var e = DirentSnapshot(Dirent(id: .empty, mode: 0, mtime: 0, name: ""))
            e.id = r[4].text ?? ObjectID.empty.hex; e.mode = UInt32(r[5].int ?? 0); e.mtime = r[6].int ?? 0; e.size = r[7].int ?? 0
            return ItemRecord(id: ItemID(raw: r[0].text!), repo: repo, parent: ItemID(raw: r[2].text!), path: r[3].text!, entry: e, dirty: r[8].int == 1)
        })
    }

    /// Where one item is, for readers without an engine (the Finder UI extension's "Open in browser").
    public func locate(_ id: ItemID) throws -> (repo: RepoID, library: String, path: String, kind: ProviderItem.Kind)? {
        if let repo = id.libraryRepo {
            let name = try db.query("SELECT name FROM libraries WHERE repo=?", [.text(repo.value)]).first?[0].text ?? ""
            return (repo, name, "/", .library)
        }
        guard let r = try db.query("SELECT repo,path,mode FROM items WHERE id=?", [.text(id.raw)]).first,
              let repo = r[0].text.flatMap(RepoID.init), let path = r[1].text else { return nil }
        let name = try db.query("SELECT name FROM libraries WHERE repo=?", [.text(repo.value)]).first?[0].text ?? ""
        let isDir = ((r[2].int ?? 0) & 0o170000) == 0o040000
        return (repo, name, path, isDir ? .folder : .file)
    }

    /// Saves what the map changed and appends it to the change log, with the journal rows that go with it
    /// in the same transaction (review finding 32: a write is never "done" in the journal while its item
    /// still says otherwise, or the other way round). Returns the new generation.
    @discardableResult
    public func save(upserts ups: [ItemRecord], deletes dels: [ItemID], reportDeleted extra: [ItemID] = [],
                     journal: [JournalEntry] = []) throws -> Int64 {
        // Deletes first, so a path freed by a delete can be taken by an upsert in the same save. OR REPLACE
        // also settles UNIQUE(repo, path_key) when items swap paths (every touched row is rewritten).
        try db.transaction {
            for e in journal { try db.query("INSERT OR REPLACE INTO journal(\(JournalEntry.columns)) VALUES(\(JournalEntry.placeholders))", e.row) }
            try saveFault?()
            for d in Set(dels + extra) {
                try db.query("DELETE FROM items WHERE id=?", [.text(d.raw)])
                try db.query("INSERT INTO changelog(item_id, deleted) VALUES(?, 1)", [.text(d.raw)])
            }
            for r in ups {
                try db.query("INSERT OR REPLACE INTO items(id,repo,parent,path,fs_id,mode,mtime,size,dirty,path_key) VALUES(?,?,?,?,?,?,?,?,?,?)",
                    [.text(r.id.raw), .text(r.repo.value), .text(r.parent.raw), .text(r.path), .text(r.entry.id), .int(Int64(r.entry.mode)),
                     .int(r.entry.mtime), .int(r.entry.size), .int(r.dirty ? 1 : 0), .text(nfc(r.path))])
                try db.query("INSERT INTO changelog(item_id, deleted) VALUES(?, 0)", [.text(r.id.raw)])
            }
            return try currentGeneration()
        }
    }

    /// Test seam (fault injection): runs inside `save`'s transaction, after the journal rows are written.
    var saveFault: (@Sendable () throws -> Void)?
    func setSaveFault(_ f: (@Sendable () throws -> Void)?) { saveFault = f }

    /// Records that an item (e.g. a library root) changed without a row in `items`.
    public func logChange(_ id: ItemID, deleted: Bool = false) throws {
        try db.query("INSERT INTO changelog(item_id, deleted) VALUES(?, ?)", [.text(id.raw), .int(deleted ? 1 : 0)])
    }

    /// Several such changes in one transaction (a subtree that was pinned, hidden or shown).
    public func logChanges(_ ids: [ItemID], deleted: Bool = false) throws {
        try db.transaction {
            for id in ids { try db.query("INSERT INTO changelog(item_id, deleted) VALUES(?, ?)", [.text(id.raw), .int(deleted ? 1 : 0)]) }
        }
    }

    /// The newest generation ever handed out. From sqlite_sequence, so it never goes backwards when rows
    /// are pruned or the log is reset (review finding 31).
    public func currentGeneration() throws -> Int64 {
        let seq = try db.query("SELECT seq FROM sqlite_sequence WHERE name='changelog'").first?[0].int ?? 0
        let max = try db.query("SELECT COALESCE(MAX(gen), 0) FROM changelog")[0][0].int ?? 0
        return Swift.max(seq, max)
    }
    public func oldestGeneration() throws -> Int64 { try db.query("SELECT COALESCE(MIN(gen), 0) FROM changelog")[0][0].int ?? 0 }

    /// Which change log an anchor belongs to: a reset starts a new epoch, so every older anchor expires.
    public func changeLogEpoch() throws -> UInt64 {
        if let s = try meta("changelog_epoch"), let e = UInt64(s) { return e }
        let e = UInt64.random(in: 1...UInt64.max)
        try setMeta("changelog_epoch", String(e))
        return e
    }
    /// Generations at or below this were pruned: an anchor below it cannot be served.
    func changeLogFloor() throws -> Int64 { Int64(try meta("changelog_floor") ?? "0") ?? 0 }

    public func currentAnchor() throws -> ChangeAnchor { ChangeAnchor(epoch: try changeLogEpoch(), generation: try currentGeneration()) }

    public enum ChangesResult: Sendable, Equatable {
        case changes(updated: [ItemID], deleted: [ItemID], upTo: Int64, more: Bool)
        case expired // anchor older than the pruned log: the system must re-enumerate
    }

    /// Changes after `anchor` (exclusive), latest state per item, at most `limit` log rows per page. An
    /// anchor from another epoch (a reset, another database), below the pruned floor or ahead of the log
    /// has expired: the system re-enumerates.
    public func changes(after anchor: ChangeAnchor, limit: Int = 500) throws -> ChangesResult {
        guard anchor.epoch == (try changeLogEpoch()), anchor.generation >= (try changeLogFloor()),
              anchor.generation <= (try currentGeneration()) else { return .expired }
        let rows = try db.query("SELECT gen, item_id, deleted FROM changelog WHERE gen > ? ORDER BY gen LIMIT ?", [.int(anchor.generation), .int(Int64(limit))])
        var last: [String: Bool] = [:]
        for r in rows { last[r[1].text!] = r[2].int == 1 }
        let upTo = rows.last?[0].int ?? anchor.generation
        let more = rows.count == limit
        return .changes(updated: last.filter { !$0.value }.keys.sorted().map(ItemID.init(raw:)),
                        deleted: last.filter { $0.value }.keys.sorted().map(ItemID.init(raw:)), upTo: upTo, more: more)
    }

    /// The same for a bare generation in the current epoch.
    public func changes(after generation: Int64, limit: Int = 500) throws -> ChangesResult {
        try changes(after: ChangeAnchor(epoch: try changeLogEpoch(), generation: generation), limit: limit)
    }

    /// Drops change-log rows older than `keep` generations (enumerators behind that re-enumerate).
    public func pruneChangeLog(keep: Int64 = 100_000) throws {
        let cur = try currentGeneration()
        guard cur - keep > 0 else { return }
        try db.transaction {
            try db.query("DELETE FROM changelog WHERE gen <= ?", [.int(cur - keep)])
            try setMeta("changelog_floor", String(Swift.max(try changeLogFloor(), cur - keep)))
        }
    }

    /// After a restore: every anchor the system holds expires (new epoch), so it re-enumerates everything.
    public func resetChangeLog() throws {
        try db.transaction {
            try db.exec("DELETE FROM changelog")
            try setMeta("changelog_epoch", String(UInt64.random(in: 1...UInt64.max)))
            try setMeta("changelog_floor", String(try currentGeneration()))
        }
    }

    // MARK: anchors

    public func anchor(_ repo: RepoID) throws -> ObjectID? {
        try db.query("SELECT commit_id FROM anchors WHERE repo=?", [.text(repo.value)]).first?[0].text.flatMap(ObjectID.init)
    }
    public func setAnchor(_ repo: RepoID, _ commit: ObjectID?) throws {
        if let commit { try db.query("INSERT OR REPLACE INTO anchors(repo, commit_id) VALUES(?, ?)", [.text(repo.value), .text(commit.hex)]) }
        else {
            try db.query("DELETE FROM anchors WHERE repo=?", [.text(repo.value)])
            try setMeta(Self.fileIDCursorKey(repo), nil) // the id log's place goes with the tree's
        }
    }

    // MARK: server file ids (finding 186)

    static func fileIDCursorKey(_ repo: RepoID) -> String { "fileid.cursor." + repo.value }

    /// Where this library's id log was read up to, and the commit the server had processed then.
    public func fileIDCursor(_ repo: RepoID) throws -> (cursor: String, at: ObjectID?)? {
        guard let v = try meta(Self.fileIDCursorKey(repo)) else { return nil }
        let parts = v.split(separator: " ", maxSplits: 1).map(String.init)
        return (parts[0], parts.count > 1 ? ObjectID(parts[1]) : nil)
    }
    public func setFileIDCursor(_ repo: RepoID, _ cursor: String?, at: ObjectID?) throws {
        try setMeta(Self.fileIDCursorKey(repo), cursor.map { $0 + " " + (at?.hex ?? "-") })
    }

    public func serverID(_ id: ItemID) throws -> ServerFileID? {
        try db.query("SELECT uuid FROM server_ids WHERE item_id=?", [.text(id.raw)]).first?[0].text.flatMap(ServerFileID.init)
    }
    /// The items of a library whose server id is known.
    public func itemsWithServerIDs(_ repo: RepoID) throws -> Set<ItemID> {
        Set(try db.query("SELECT item_id FROM server_ids WHERE repo=?", [.text(repo.value)]).compactMap { $0[0].text.map { ItemID(raw: $0) } })
    }
    /// Records ids learned from the log or a listing. An id moves to the item that has it now.
    public func setServerIDs(_ ids: [(ItemID, RepoID, ServerFileID)]) throws {
        guard !ids.isEmpty else { return }
        try db.transaction {
            for (item, repo, u) in ids {
                try db.query("DELETE FROM server_ids WHERE uuid=? AND item_id<>?", [.text(u.raw), .text(item.raw)])
                try db.query("INSERT OR REPLACE INTO server_ids(item_id, repo, uuid) VALUES(?,?,?)", [.text(item.raw), .text(repo.value), .text(u.raw)])
            }
        }
    }
    /// Forgets ids the server replaced (superseded), and ids of items no longer recorded.
    public func dropServerIDs(_ ids: [ServerFileID]) throws {
        try db.transaction {
            for u in ids { try db.query("DELETE FROM server_ids WHERE uuid=?", [.text(u.raw)]) }
            try db.exec("DELETE FROM server_ids WHERE item_id NOT IN (SELECT id FROM items)")
        }
    }

    // MARK: journal

    public func journalInsert(_ op: JournalEntry) throws {
        try db.query("INSERT INTO journal(\(JournalEntry.columns)) VALUES(\(JournalEntry.placeholders))", op.row)
    }
    public func journalUpdate(_ op: JournalEntry) throws {
        try db.query("INSERT OR REPLACE INTO journal(\(JournalEntry.columns)) VALUES(\(JournalEntry.placeholders))", op.row)
    }
    public func journal(states: [JournalEntry.State]) throws -> [JournalEntry] {
        let q = "SELECT \(JournalEntry.columns) FROM journal WHERE state IN (\(states.map { _ in "?" }.joined(separator: ","))) ORDER BY created"
        return try db.query(q, states.map { .text($0.rawValue) }).compactMap(JournalEntry.init(row:))
    }
    /// The creates made from one createItem template, newest first (finding 81).
    public func journal(templateID: String) throws -> [JournalEntry] {
        try db.query("SELECT \(JournalEntry.columns) FROM journal WHERE template_id=? ORDER BY created DESC", [.text(templateID)]).compactMap(JournalEntry.init(row:))
    }
    /// One item's entries, newest first (finding 189: the versions our own writes sent).
    public func journal(itemID: ItemID, limit: Int = 50) throws -> [JournalEntry] {
        try db.query("SELECT \(JournalEntry.columns) FROM journal WHERE item_id=? ORDER BY created DESC LIMIT ?", [.text(itemID.raw), .int(Int64(limit))]).compactMap(JournalEntry.init(row:))
    }
    public func setUploadSession(_ opID: String, _ session: String?, sha256: String? = nil) throws {
        try db.query("UPDATE journal SET upload_session=?, session_sha256=? WHERE op_id=?",
                     [session.map { .text($0) } ?? .null, sha256.map { .text($0) } ?? .null, .text(opID)])
    }
    public func journalEntry(_ id: String) throws -> JournalEntry? {
        try db.query("SELECT \(JournalEntry.columns) FROM journal WHERE op_id=?", [.text(id)]).first.flatMap(JournalEntry.init(row:))
    }
    // MARK: abandoned upload sessions

    public struct AbandonedSession: Sendable, Equatable {
        public var sessionID: String, repo: RepoID, dir: String, update: Bool, since: Date, tries: Int
    }

    public func addAbandonedSession(_ id: String, repo: RepoID, dir: String, update: Bool, now: Date = Date()) throws {
        try db.query("INSERT OR IGNORE INTO abandoned_sessions(session_id, repo, dir, update_link, since, tries) VALUES(?, ?, ?, ?, ?, 0)",
                     [.text(id), .text(repo.value), .text(dir), .int(update ? 1 : 0), .double(now.timeIntervalSinceReferenceDate)])
    }

    public func abandonedSessions() throws -> [AbandonedSession] {
        try db.query("SELECT session_id, repo, dir, update_link, since, tries FROM abandoned_sessions ORDER BY since").compactMap { r in
            guard let id = r[0].text, let repo = r[1].text.flatMap(RepoID.init), let dir = r[2].text else { return nil }
            return AbandonedSession(sessionID: id, repo: repo, dir: dir, update: (r[3].int ?? 0) != 0,
                                    since: Date(timeIntervalSinceReferenceDate: r[4].doubleValue), tries: Int(r[5].int ?? 0))
        }
    }

    public func removeAbandonedSession(_ id: String) throws {
        try db.query("DELETE FROM abandoned_sessions WHERE session_id=?", [.text(id)])
    }

    public func abandonedSessionTried(_ id: String) throws {
        try db.query("UPDATE abandoned_sessions SET tries=tries+1 WHERE session_id=?", [.text(id)])
    }

    // MARK: upload leases (two processes: the app and the extension)

    /// One write's lease: who uploads it, until when, and what the other side asked or was told.
    public struct UploadLease: Sendable, Equatable {
        public var owner: String
        public var until: Date
        /// `cancel`: the extension wants the upload stopped (a delete, trash or rename); `landed`: the app
        /// committed it and the extension is to finish it.
        public var handoff: String?
        public func live(at now: Date) -> Bool { until > now }
    }

    public func uploadLease(_ opID: String) throws -> UploadLease? {
        guard let r = try db.query("SELECT owner, until, handoff FROM upload_leases WHERE op_id=?", [.text(opID)]).first,
              let owner = r[0].text else { return nil }
        return UploadLease(owner: owner, until: Date(timeIntervalSinceReferenceDate: r[1].doubleValue), handoff: r[2].text)
    }

    public func uploadLeases() throws -> [String: UploadLease] {
        var out: [String: UploadLease] = [:]
        for r in try db.query("SELECT op_id, owner, until, handoff FROM upload_leases") {
            guard let id = r[0].text, let owner = r[1].text else { continue }
            out[id] = UploadLease(owner: owner, until: Date(timeIntervalSinceReferenceDate: r[2].doubleValue), handoff: r[3].text)
        }
        return out
    }

    /// Takes or renews the lease in one statement (atomic across processes): only when no one holds it,
    /// its holder's time ran out, or `owner` holds it already; never over a `landed` or `cancel` handoff
    /// held by someone else. True: `owner` holds it until `until`.
    public func claimUpload(_ opID: String, owner: String, until: Date, now: Date = Date()) throws -> Bool {
        try db.query("""
            INSERT INTO upload_leases(op_id, owner, until, handoff) VALUES(?, ?, ?, NULL)
            ON CONFLICT(op_id) DO UPDATE SET owner=excluded.owner, until=excluded.until,
                handoff=CASE WHEN upload_leases.owner=excluded.owner THEN upload_leases.handoff ELSE NULL END
            WHERE upload_leases.owner=excluded.owner OR (upload_leases.until < ? AND upload_leases.handoff IS NULL)
            """, [.text(opID), .text(owner), .double(until.timeIntervalSinceReferenceDate), .double(now.timeIntervalSinceReferenceDate)])
        let now = try uploadLease(opID)
        return now?.owner == owner && now?.until == until
    }

    /// Lets go of a lease `owner` holds (a `landed` handoff stays: it is the message to the extension).
    /// Under a `cancel` handoff the row stays, held by no one (`yielded`, expired): neither process starts
    /// the write again until the extension has settled it and removed the row. The app deleted the row
    /// before, and its next tick started the deleted or renamed write again (a trial Mac, 3a1786e).
    public func releaseUpload(_ opID: String, owner: String) throws {
        try db.query("UPDATE upload_leases SET owner=?, until=0 WHERE op_id=? AND owner=? AND handoff='cancel'",
                     [.text(Self.yieldedOwner), .text(opID), .text(owner)])
        try db.query("DELETE FROM upload_leases WHERE op_id=? AND owner=? AND handoff IS NULL", [.text(opID), .text(owner)])
    }

    /// The owner of a lease let go under a cancel handoff.
    public static let yieldedOwner = "yielded"

    /// Holds the write back from every uploader (the extension, before a delete, trash or rename settles
    /// it): a `cancel` handoff on the row, made if there is none, so no tick of the app starts it in the
    /// meantime. The holder of a live lease sees it at its next check. Removed by `dropUploadLease`.
    public func holdUpload(_ opID: String) throws {
        try db.query("""
            INSERT INTO upload_leases(op_id, owner, until, handoff) VALUES(?, ?, 0, 'cancel')
            ON CONFLICT(op_id) DO UPDATE SET handoff='cancel' WHERE upload_leases.handoff IS NULL
            """, [.text(opID), .text(Self.yieldedOwner)])
    }

    /// The holder committed the upload: the lease ends, and says `landed` until the extension finishes it.
    public func markUploadLanded(_ opID: String, owner: String, now: Date = Date()) throws {
        try db.query("UPDATE upload_leases SET handoff='landed', until=? WHERE op_id=? AND owner=?",
                     [.double(now.timeIntervalSinceReferenceDate), .text(opID), .text(owner)])
    }

    /// Asks the holder to stop (it sees this at its next renewal).
    public func requestUploadCancel(_ opID: String) throws {
        try db.query("UPDATE upload_leases SET handoff='cancel' WHERE op_id=? AND (handoff IS NULL OR handoff='cancel')", [.text(opID)])
    }

    /// Removes a lease whoever holds it (the extension, once it has finished or closed the write).
    public func dropUploadLease(_ opID: String) throws {
        try db.query("DELETE FROM upload_leases WHERE op_id=?", [.text(opID)])
    }

    /// The fields an upload run changes, written only while the entry is still open: a row the extension
    /// closed meanwhile (a delete) is never brought back (the app writes only these, never whole rows).
    public func journalRunUpdate(_ e: JournalEntry) throws {
        try db.query("""
            UPDATE journal SET state=?, attempts=?, sends=?, last_error=?, fail_reason=?, updated=?
            WHERE op_id=? AND state IN ('pending','sent')
            """, [.text(e.state.rawValue), .int(Int64(e.attempts)), .int(Int64(e.sends)), e.lastError.map { .text($0) } ?? .null,
                  e.failReason.map { .text($0.rawValue) } ?? .null, .double(e.updated.timeIntervalSinceReferenceDate), .text(e.opID)])
    }

    public func pruneJournal(olderThan: Date) throws {
        try db.query("DELETE FROM journal WHERE state IN ('done','cancelled') AND updated < ?", [.double(olderThan.timeIntervalSinceReferenceDate)])
    }

    /// Item ids after `cursor` in id order, at most `limit` (keyset paging for the working set, finding 38).
    public func itemIDs(after cursor: String, limit: Int) throws -> [ItemID] {
        try db.query("SELECT id FROM items WHERE id > ? ORDER BY id LIMIT ?", [.text(cursor), .int(Int64(limit))]).map { ItemID(raw: $0[0].text!) }
    }

    public func commitCount() -> Int { db.commits }
    public func countCommits() { db.countCommits() }

    // MARK: local metadata (tags, last used, favourite rank: kept on this Mac, review finding 46)

    public struct LocalMetadata: Sendable, Equatable {
        public var tagData: Data?
        public var lastUsedDate: Date?
        public var favoriteRank: Int64?
        public init(tagData: Data? = nil, lastUsedDate: Date? = nil, favoriteRank: Int64? = nil) {
            self.tagData = tagData; self.lastUsedDate = lastUsedDate; self.favoriteRank = favoriteRank
        }
        public var isEmpty: Bool { tagData == nil && lastUsedDate == nil && favoriteRank == nil }
    }

    public func localMetadata() throws -> [ItemID: LocalMetadata] {
        var out: [ItemID: LocalMetadata] = [:]
        for r in try db.query("SELECT item_id, tag_data, last_used, favorite_rank FROM local_meta") {
            out[ItemID(raw: r[0].text!)] = LocalMetadata(tagData: r[1].blob, lastUsedDate: r[2] == .null ? nil : Date(timeIntervalSinceReferenceDate: r[2].doubleValue),
                                                         favoriteRank: r[3].int)
        }
        return out
    }

    public func setLocalMetadata(_ id: ItemID, _ m: LocalMetadata) throws {
        try db.transaction {
            if m.isEmpty { try db.query("DELETE FROM local_meta WHERE item_id=?", [.text(id.raw)]) }
            else {
                try db.query("INSERT OR REPLACE INTO local_meta(item_id, tag_data, last_used, favorite_rank) VALUES(?,?,?,?)", [.text(id.raw), m.tagData.map { .blob($0) } ?? .null,
                    m.lastUsedDate.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null, m.favoriteRank.map { .int($0) } ?? .null])
            }
            try logChange(id)
        }
    }

    // MARK: pins ("Keep on this Mac")

    public func pinned() throws -> Set<ItemID> { Set(try db.query("SELECT item_id FROM pins").map { ItemID(raw: $0[0].text!) }) }
    public func setPinned(_ id: ItemID, _ on: Bool) throws {
        if on { try db.query("INSERT OR IGNORE INTO pins(item_id) VALUES(?)", [.text(id.raw)]) }
        else { try db.query("DELETE FROM pins WHERE item_id=?", [.text(id.raw)]) }
        try logChange(id)
    }

    /// A pin and the subtree it covers, logged in one transaction (review finding 57).
    public func setPinned(_ id: ItemID, _ on: Bool, subtree: [ItemID]) throws {
        try db.transaction {
            try setPinned(id, on)
            for c in subtree { try db.query("INSERT INTO changelog(item_id, deleted) VALUES(?, 0)", [.text(c.raw)]) }
        }
    }

    // MARK: conflicts ("Needs a look")

    /// One record per conflict (finding 162a: the sync's record, with no copy yet, and the write's, with
    /// the copy, showed as two items). A record without a copy is skipped when one for the same item or
    /// path is open; a record with a copy replaces an open one without, and is skipped when its copy is
    /// already recorded.
    public func addConflict(_ c: ConflictRecord) throws {
        let open = try openConflicts().filter { $0.repo == c.repo }
        func same(_ o: ConflictRecord) -> Bool { o.itemID == c.itemID || nfc(o.path) == nfc(c.path) }
        if let cp = c.copyPath {
            if open.contains(where: { $0.copyPath.map(nfc) == nfc(cp) }) { return }
            for o in open where o.copyPath == nil && same(o) { if let r = o.rowID { try resolveConflict(rowID: r) } }
        } else if open.contains(where: same) {
            return
        }
        try db.query("INSERT INTO conflicts(item_id, repo, path, copy_path, reason, created, resolved) VALUES(?,?,?,?,?,?,0)",
                     [.text(c.itemID.raw), .text(c.repo.value), .text(c.path), c.copyPath.map { .text($0) } ?? .null,
                      .text(c.reason.rawValue), .double(c.created.timeIntervalSince1970)])
    }
    public func openConflicts() throws -> [ConflictRecord] {
        try db.query("SELECT id,item_id,repo,path,copy_path,reason,created FROM conflicts WHERE resolved=0 ORDER BY created DESC").compactMap { r in
            guard let repo = r[2].text.flatMap(RepoID.init), let reason = r[5].text.flatMap(ConflictRecord.Reason.init) else { return nil }
            return ConflictRecord(rowID: r[0].int, itemID: ItemID(raw: r[1].text!), repo: repo, path: r[3].text!, copyPath: r[4].text,
                                  reason: reason, created: Date(timeIntervalSince1970: r[6].doubleValue))
        }
    }
    /// The copy a record without one now has (finding 162b: the server made it).
    public func setConflictCopy(rowID: Int64, copyPath: String) throws {
        try db.query("UPDATE conflicts SET copy_path=? WHERE id=? AND copy_path IS NULL", [.text(copyPath), .int(rowID)])
    }
    public func resolveConflict(rowID: Int64) throws { try db.query("UPDATE conflicts SET resolved=1 WHERE id=?", [.int(rowID)]) }
}

extension SQLiteDB.Value {
    var doubleValue: Double { switch self { case .double(let d): d; case .int(let i): Double(i); default: 0 } }
}

/// Where an enumerator is in the change log: the log's epoch and a generation, as the system keeps it
/// (16 bytes, big-endian). Anything else (an anchor from an older version: 8 bytes) has expired.
public struct ChangeAnchor: Sendable, Equatable {
    public var epoch: UInt64
    public var generation: Int64
    public init(epoch: UInt64, generation: Int64) { self.epoch = epoch; self.generation = generation }
    public init?(data: Data) {
        guard data.count == 16 else { return nil }
        let b = [UInt8](data)
        epoch = b[0..<8].reduce(0) { $0 << 8 | UInt64($1) }
        generation = Int64(bitPattern: b[8..<16].reduce(0) { $0 << 8 | UInt64($1) })
    }
    public var data: Data {
        var d = Data()
        for v in [epoch, UInt64(bitPattern: generation)] { for i in (0..<8).reversed() { d.append(UInt8(truncatingIfNeeded: v >> (UInt64(i) * 8))) } }
        return d
    }
}

/// A conflict the person may want to look at (the menu's "Needs a look" list). Nothing is lost: both copies exist.
public struct ConflictRecord: Sendable, Equatable {
    public enum Reason: String, Sendable { case editedOnBoth, deletedOnServerWhileEdited, nameTaken, uploadRejected
        /// A server version our commit replaced, put back beside ours (finding 153): the copy is theirs.
        case savedElsewhere
        /// A rename or move of one of two names that differ only in case, not applied (finding 196b).
        case caseTwin
        /// A delete not done because the server copy changed since (finding 251: the row's kind existed,
        /// but nothing made one).
        case deleteRefused
    }
    public var rowID: Int64?
    public var itemID: ItemID
    public var repo: RepoID
    public var path: String
    public var copyPath: String?
    public var reason: Reason
    public var created: Date
    public init(rowID: Int64? = nil, itemID: ItemID, repo: RepoID, path: String, copyPath: String?, reason: Reason, created: Date = Date()) {
        self.rowID = rowID; self.itemID = itemID; self.repo = repo; self.path = path; self.copyPath = copyPath; self.reason = reason; self.created = created
    }
}