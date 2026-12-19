import Foundation

/// Stable item identifiers for the File Provider (ADR-001 in docs/ARCHITECTURE.md).
///
/// Seafile has no file ids: an fs object id names *content*, a path names a *location*, and both change.
/// The File Provider needs an identifier that survives renames, moves and edits. So we mint our own:
/// - the domain root is the system's root container (it lists libraries);
/// - a library root is `lib:<repo-id>` (repo ids never change, even when a library is renamed);
/// - every other item is `i:<UUID>`, minted the first time we see its path and kept in this map.
/// Remote renames found by TreeDiff move the map entry, so the identifier follows the item.
public struct ItemID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public init(raw: String) { self.raw = raw }
    public static func library(_ repo: RepoID) -> ItemID { ItemID(raw: "lib:" + repo.value) }
    public static func mint() -> ItemID { ItemID(raw: "i:" + UUID().uuidString.lowercased()) }
    public var libraryRepo: RepoID? { raw.hasPrefix("lib:") ? RepoID(String(raw.dropFirst(4))) : nil }
    public var description: String { raw }
}

/// What the File Provider needs to know about one item.
public struct ItemRecord: Hashable, Sendable, Codable {
    public var id: ItemID
    public var repo: RepoID
    public var parent: ItemID
    /// Library-relative path, starting with "/", exactly as the server spells it (its bytes are what API
    /// calls must send: the server matches names byte for byte). Lookups compare NFC forms.
    public var path: String
    public var entry: DirentSnapshot
    /// The item has local changes not yet on the server: never report it deleted (ADR-001, rule 4).
    public var dirty = false

    public var name: String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }

    /// Changes when the content changes: the fs object id (content-addressed, so equal bytes = equal version).
    public var contentVersion: Data { Data(entry.id.utf8) }
    /// Changes when name, parent, kind or mtime change. The kind, not the raw mode: the web listing (first
    /// look at a folder) and the fs objects (full sync) spell folder modes differently (0o40644 / 0o40000),
    /// and a version that moved with no visible change made the system re-apply the item, which on a
    /// partly downloaded file fails (review finding 78). The mode is not shown on the Mac.
    public var metadataVersion: Data {
        Data(SHA1.digest(Data("\(name)\u{0}\(parent.raw)\u{0}\(entry.isDirectory ? "d" : "f")\u{0}\(entry.mtime)".utf8)))
    }

    /// Whether the system would see no difference between the two (same place, versions, size, state).
    public func looksSame(_ o: ItemRecord) -> Bool {
        path == o.path && parent == o.parent && contentVersion == o.contentVersion && metadataVersion == o.metadataVersion
            && entry.size == o.entry.size && dirty == o.dirty
    }
}

/// A Codable copy of a dirent's fields (ids as strings) for persistence.
public struct DirentSnapshot: Hashable, Sendable, Codable {
    public var id: String, mode: UInt32, mtime: Int64, size: Int64
    public var isDirectory: Bool { mode & 0o170000 == 0o040000 }
    public init(_ d: Dirent) { id = d.id.hex; mode = d.mode; mtime = d.mtime; size = d.size ?? 0 }
}

/// The result of applying one library's remote changes: what to tell the File Provider.
public struct IdentityUpdate: Sendable, Equatable {
    public var updated: [ItemRecord] = []   // added, renamed/moved or modified: report via didUpdate
    public var deleted: [ItemID] = []       // report via didDeleteItems (subtrees implied)
    /// Dirty items the server deleted or replaced under us. Not deleted locally: the caller keeps the
    /// local copy and uploads it as a conflict copy ("keep both").
    public var conflicts: [ItemRecord] = []
}

public func nfc(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

/// The identity map for one domain. In-memory with a Codable snapshot for now; the Mac build stores the
/// same rows in SQLite in the extension's state directory (StateStore).
public struct IdentityMap: Sendable, Codable {
    private(set) var byID: [ItemID: ItemRecord] = [:]
    private var byPath: [String: ItemID] = [:]       // "<repo>:<path>"
    private var childIndex: [ItemID: Set<ItemID>] = [:]
    /// The paths below each path ("<repo>:<nfc path>" keys, every ancestor present), so a subtree is a walk
    /// over its own entries instead of a scan of every path (review finding 56).
    private var pathKids: [String: Set<String>] = [:]
    /// Paths of creates in flight ("<repo>:<nfc path>" -> the id the system gave the new item). A sync
    /// running meanwhile must not mint a second id for the same path (review finding 3): server items
    /// found there are held in `deferred` until the create finishes.
    private var reserved: [String: ItemID] = [:]
    private var deferred: [String: (repo: RepoID, path: String, entry: Dirent)] = [:]
    /// File ids our own writes in flight will produce, per item: a sync that sees one of them is
    /// seeing our own save, not an edit made elsewhere (review finding 16).
    private var expecting: [ItemID: Set<String>] = [:]
    /// Ids written or removed since the last `drainChanges()` (what a persistent store must save).
    private var touched: Set<ItemID> = []
    private var removed: Set<ItemID> = []

    public init() {}

    private static func key(_ repo: RepoID, _ path: String) -> String { repo.value + ":" + nfc(path) }
    private static func parentPath(_ p: String) -> String { String(p[..<p.lastIndex(of: "/")!]) }

    public var count: Int { byID.count }
    public func record(_ id: ItemID) -> ItemRecord? { byID[id] }
    public func id(repo: RepoID, path: String) -> ItemID? {
        path.isEmpty || path == "/" ? .library(repo) : byPath[Self.key(repo, path)]
    }

    public func children(of parent: ItemID) -> [ItemRecord] {
        (childIndex[parent] ?? []).compactMap { byID[$0] }.sorted { $0.path < $1.path }
    }

    public var allRecords: [ItemRecord] { Array(byID.values) }

    /// What changed since the last call: records to upsert and ids to delete.
    public mutating func drainChanges() -> (upserts: [ItemRecord], deletes: [ItemID]) {
        defer { touched.removeAll(); removed.removeAll() }
        return (touched.compactMap { byID[$0] }, Array(removed.subtracting(touched.filter { byID[$0] != nil })))
    }

    /// Marks ids as changed again after their save failed (review finding 62): the next drain saves
    /// whatever they are by then (a record, or a delete if they are gone).
    public mutating func requeue(_ ids: some Sequence<ItemID>) {
        for id in ids { if byID[id] != nil { touched.insert(id) } else { removed.insert(id) } }
    }

    /// Rebuilds a map from stored rows (no change tracking).
    public init(records: [ItemRecord]) {
        for r in records { put(r) }
        touched.removeAll()
    }

    /// A create is in flight at `path` for `id` (see `reserved`).
    public mutating func reserve(_ id: ItemID, repo: RepoID, path: String) { reserved[Self.key(repo, path)] = id }

    /// The create at `path` finished (or gave up). A server item a sync found there meanwhile is added
    /// now, unless the path is already taken (by our own item, when the create succeeded).
    @discardableResult
    public mutating func release(repo: RepoID, path: String) -> ItemRecord? {
        let k = Self.key(repo, path)
        reserved[k] = nil
        // the held folder (unless our create took the path), then what was held under it, parents first,
        // each under its own parent (finding 257: they had gone to the library's top level)
        let prefix = k + "/"
        var root: ItemRecord?
        for (dk, d) in deferred.filter({ $0.key == k || $0.key.hasPrefix(prefix) }).sorted(by: { $0.key.count < $1.key.count }) {
            if heldBy(dk) != nil { continue } // still under another create in flight
            deferred[dk] = nil
            guard byPath[dk] == nil else { continue }
            let pp = Self.parentPath(d.path)
            guard let parent = (pp.isEmpty || pp == "/") ? .library(repo) : id(repo: repo, path: pp) else { continue } // its folder is gone
            let r = add(repo: repo, path: d.path, entry: d.entry, parent: parent)
            if dk == k { root = r }
        }
        return root
    }

    /// The reserved, not yet recorded path that holds `key`: itself or a folder above it.
    func heldBy(_ key: String) -> String? {
        var k = key
        while true {
            if reserved[k] != nil, byPath[k] == nil { return k }
            guard let slash = k.lastIndex(of: "/"), let colon = k.firstIndex(of: ":"), slash > k.index(after: colon) else { return nil }
            k = String(k[..<slash])
        }
    }

    public mutating func expect(_ id: ItemID, fileID: ObjectID?) {
        guard let f = fileID else { return }
        expecting[id, default: []].insert(f.hex)
    }

    public mutating func unexpect(_ id: ItemID, fileID: ObjectID?) {
        guard let f = fileID else { return }
        expecting[id]?.remove(f.hex)
        if expecting[id]?.isEmpty == true { expecting[id] = nil }
    }

    public mutating func markDirty(_ id: ItemID, _ dirty: Bool = true) {
        guard byID[id] != nil else { return }
        byID[id]?.dirty = dirty
        touched.insert(id)
    }

    /// Updates the server snapshot of an item after our own successful write.
    public mutating func setEntry(_ id: ItemID, _ entry: Dirent) {
        guard var r = byID[id] else { return }
        r.entry = DirentSnapshot(entry)
        put(r)
    }

    /// Every record below a folder.
    public func subtree(of id: ItemID) -> [ItemRecord] {
        guard let r = byID[id] else { return [] }
        return descendants(r.repo, r.path).compactMap { byID[$0] }
    }

    /// Removes an item (and its subtree) after our own successful delete.
    public mutating func removeLocal(_ id: ItemID) {
        guard let r = byID[id] else { return }
        for k in descendants(r.repo, r.path) { remove(k) }
        remove(id)
    }

    /// Every record of one library.
    public func records(inLibrary repo: RepoID) -> [ItemRecord] { descendants(repo, "").compactMap { byID[$0] } }

    /// Forgets a whole library (it was removed from the account): one walk, not one per record.
    @discardableResult
    public mutating func removeLibrary(_ repo: RepoID) -> [ItemID] {
        let ids = descendants(repo, "")
        for id in ids { remove(id) }
        return ids
    }

    private func descendants(_ repo: RepoID, _ path: String) -> [ItemID] {
        var out: [ItemID] = []
        var stack = [Self.key(repo, path == "/" ? "" : path)]
        while let k = stack.popLast() {
            for c in pathKids[k] ?? [] {
                if let id = byPath[c] { out.append(id) }
                stack.append(c)
            }
        }
        return out
    }

    private static func parentKey(_ k: String) -> String? { k.lastIndex(of: "/").map { String(k[..<$0]) } }

    private mutating func indexPath(_ k: String) {
        var child = k
        while let p = Self.parentKey(child) {
            guard pathKids[p, default: []].insert(child).inserted else { break }
            child = p
        }
    }

    private mutating func unindexPath(_ k: String) {
        var child = k
        while byPath[child] == nil, pathKids[child]?.isEmpty ?? true, let p = Self.parentKey(child) {
            pathKids[child] = nil
            pathKids[p]?.remove(child)
            child = p
        }
    }

    private mutating func setPath(_ k: String, _ id: ItemID?) {
        byPath[k] = id
        if id != nil { indexPath(k) } else { unindexPath(k) }
    }

    private mutating func remove(_ id: ItemID) {
        guard let r = byID.removeValue(forKey: id) else { return }
        if byPath[Self.key(r.repo, r.path)] == id { setPath(Self.key(r.repo, r.path), nil) }
        childIndex[r.parent]?.remove(id)
        touched.remove(id)
        removed.insert(id)
    }

    /// The one place records are written. Invariant: one id per (library, NFC path). Another id already
    /// at the path is a stale record of something the server no longer has there: it is dropped (and
    /// reported deleted), never left as a duplicate (review finding 3).
    private mutating func put(_ r: ItemRecord) {
        let k = Self.key(r.repo, r.path)
        if let other = byPath[k], other != r.id, let o = byID[other], Self.key(o.repo, o.path) == k {
            for kid in descendants(o.repo, o.path) where kid != r.id { remove(kid) }
            remove(other)
        }
        if let old = byID[r.id] {
            if old.parent != r.parent { childIndex[old.parent]?.remove(r.id) }
            let ok = Self.key(old.repo, old.path)
            if ok != k, byPath[ok] == r.id { setPath(ok, nil) }
        }
        byID[r.id] = r
        setPath(k, r.id)
        childIndex[r.parent, default: []].insert(r.id)
        touched.insert(r.id)
        removed.remove(r.id)
    }

    /// Applies TreeDiff output for one library (in the order TreeDiff returns: renames, adds, modifies,
    /// deletes) and returns what changed for the File Provider. A delete of a path that is also added
    /// (a file replaced by a folder or the reverse) is applied first, so the new item gets a new id
    /// instead of being deleted right after it was added (review finding 13).
    ///
    /// `reuse` names an identifier an added item should get instead of a new one (finding 170: an item
    /// Finder's Trash shows, restored on the server, comes back under the identifier the system knows).
    public mutating func apply(_ changes: [TreeChange], repo: RepoID,
                               reuse: (_ path: String, _ entry: Dirent) -> ItemID? = { _, _ in nil }) -> IdentityUpdate {
        // A name the server sent that is unsafe to show (control characters, bidirectional overrides,
        // ".", "..", "/", over 255 bytes) is never recorded, whoever listed it: the tree diff filters too,
        // but a quick listing and other callers did not (finding 211). A rename to such a name is the
        // item leaving.
        let changes = changes.compactMap { c -> TreeChange? in
            switch c {
            case .added(_, let e), .modified(_, _, let e): return NameRules.serverProblem(e.name) == nil ? c : nil
            case .renamed(let f, _, let o, let n): return NameRules.serverProblem(n.name) == nil ? c : .deleted(path: f, entry: o)
            case .deleted: return c
            }
        }
        var u = IdentityUpdate()
        func add(repo: RepoID, path: String, entry: Dirent, parent: ItemID) -> ItemRecord {
            let id = reuse(path, entry).flatMap { byID[$0] == nil ? $0 : nil }
            return self.add(repo: repo, path: path, entry: entry, parent: parent, id: id)
        }
        func parentID(_ path: String) -> ItemID {
            let pp = Self.parentPath(path)
            return id(repo: repo, path: pp) ?? .library(repo)
        }
        var addedKeys = Set<String>()
        for c in changes { if case .added(let p, _) = c { addedKeys.insert(Self.key(repo, p)) } }
        var ordered: [TreeChange] = []
        for c in changes { if case .deleted(let p, _) = c, addedKeys.contains(Self.key(repo, p)) { ordered.append(c) } }
        for c in changes {
            if case .deleted(let p, _) = c, addedKeys.contains(Self.key(repo, p)) { continue }
            ordered.append(c)
        }
        /// A create of ours is in flight at this path and nothing is recorded there yet: hold the server's
        /// item until the create finishes (release), so the path never gets two ids.
        func held(_ path: String, _ entry: Dirent) -> Bool {
            let k = Self.key(repo, path)
            // at a path a create holds, or under one: never given a parent it doesn't have (257)
            guard heldBy(k) != nil else { return false }
            deferred[k] = (repo, path, entry)
            return true
        }
        for c in ordered {
            switch c {
            case .renamed(let from, let to, _, let new):
                guard let iid = id(repo: repo, path: from), var r = byID[iid] else {
                    if let existing = id(repo: repo, path: to), var r = byID[existing], r.entry.isDirectory == new.isDirectory {
                        // we already moved it ourselves (moveLocal): just refresh the snapshot
                        r.path = to; r.entry = DirentSnapshot(new); put(r); u.updated.append(r)
                    } else if !held(to, new) {
                        u.updated.append(add(repo: repo, path: to, entry: new, parent: parentID(to)))
                    }
                    continue
                }
                let kids = descendants(repo, from)
                let fromPath = r.path
                remove(iid)
                r.path = to; r.parent = parentID(to); r.entry = DirentSnapshot(new)
                put(r)
                u.updated.append(r)
                for k in kids {
                    guard var kr = byID[k] else { continue }
                    remove(k)
                    kr.path = to + kr.path.dropFirst(fromPath.count)
                    put(kr) // parent ids are unchanged: they point at the moved items, which kept their ids
                }
            case .added(let path, let entry):
                if let existing = id(repo: repo, path: path), var r = byID[existing], r.entry.isDirectory == entry.isDirectory {
                    // already known (e.g. our own upload echoed back): update in place, keep the id; nothing
                    // is reported (or logged) when the system would see no difference (review finding 78)
                    let before = r
                    r.path = path; r.entry = DirentSnapshot(entry)
                    if r.looksSame(before) { continue }
                    put(r); u.updated.append(r)
                } else if !held(path, entry) {
                    u.updated.append(add(repo: repo, path: path, entry: entry, parent: parentID(path)))
                }
            case .modified(let path, _, let new):
                guard let iid = id(repo: repo, path: path), var r = byID[iid] else {
                    if !held(path, new) { u.updated.append(add(repo: repo, path: path, entry: new, parent: parentID(path))) }
                    continue
                }
                let ours = expecting[iid]?.contains(new.id.hex) == true || r.entry.id == new.id.hex
                if r.dirty && !r.entry.isDirectory && !ours { u.conflicts.append(r) } // server changed what we are editing
                let before = r
                r.entry = DirentSnapshot(new)
                if r.looksSame(before) { continue } // review finding 78
                put(r)
                u.updated.append(r)
            case .deleted(let path, _):
                deferred[Self.key(repo, path)] = nil
                guard let iid = id(repo: repo, path: path), let r = byID[iid] else { continue }
                let kids = descendants(repo, path)
                let dirtyKids = kids.compactMap { byID[$0] }.filter(\.dirty)
                if r.dirty || !dirtyKids.isEmpty {
                    // Rule 4: never report a dirty item deleted. Keep the dirty ones (and their folders)
                    // as conflicts; the caller re-uploads them. Clean siblings are deleted.
                    u.conflicts += ([r].filter(\.dirty) + dirtyKids)
                    for k in kids where byID[k]?.dirty == false && !dirtyKids.contains(where: { $0.path.hasPrefix(byID[k]!.path + "/") }) {
                        remove(k); u.deleted.append(k)
                    }
                    continue
                }
                for k in kids { remove(k) }
                remove(iid)
                u.deleted.append(iid)
            }
        }
        // A rename can land in a folder that is added later in the same change list: settle parents last.
        for i in u.updated.indices {
            guard var r = byID[u.updated[i].id] else { continue }
            r.parent = parentID(r.path)
            put(r)
            u.updated[i] = r
        }
        // an item displaced later in the list (one id per path) is reported deleted, not updated
        let gone = u.updated.filter { byID[$0.id] == nil }.map(\.id)
        u.updated.removeAll { byID[$0.id] == nil }
        u.deleted += gone.filter { !u.deleted.contains($0) }
        return u
    }

    private mutating func add(repo: RepoID, path: String, entry: Dirent, parent: ItemID, id: ItemID? = nil) -> ItemRecord {
        let r = ItemRecord(id: id ?? .mint(), repo: repo, parent: parent, path: path, entry: DirentSnapshot(entry))
        put(r)
        return r
    }

    /// Records a rename or move we made ourselves (the server call succeeded): the id stays.
    public mutating func moveLocal(_ id: ItemID, toPath: String) {
        guard var r = byID[id] else { return }
        let from = r.path
        let kids = descendants(r.repo, from)
        remove(id)
        r.path = toPath
        r.parent = self.id(repo: r.repo, path: Self.parentPath(toPath)) ?? .library(r.repo)
        put(r)
        for k in kids {
            guard var kr = byID[k] else { continue }
            remove(k)
            kr.path = r.path + kr.path.dropFirst(from.count)
            put(kr)
        }
    }

    /// Records a move into another library we made ourselves: the item and its subtree keep their ids.
    public mutating func moveAcross(_ id: ItemID, toRepo: RepoID, toPath: String) {
        guard var r = byID[id] else { return }
        let from = r.path
        let kids = descendants(r.repo, from).compactMap { byID[$0] }
        for k in kids { remove(k.id) }
        remove(id)
        r.repo = toRepo; r.path = toPath
        r.parent = self.id(repo: toRepo, path: Self.parentPath(toPath)) ?? .library(toRepo)
        put(r)
        for var k in kids.sorted(by: { $0.path.count < $1.path.count }) {
            k.repo = toRepo
            k.path = toPath + k.path.dropFirst(from.count)
            put(k)
        }
    }

    /// Registers an item we created ourselves under the identifier the system already gave it. Any other
    /// id recorded at the path (a sync that ran while the create was in flight) is merged away: `put`
    /// keeps one id per path.
    public mutating func adopt(_ id: ItemID, repo: RepoID, path: String, entry: Dirent) {
        let parent = self.id(repo: repo, path: Self.parentPath(path)) ?? .library(repo)
        put(ItemRecord(id: id, repo: repo, parent: parent, path: path, entry: DirentSnapshot(entry)))
    }

    /// Every (library, NFC path) has at most one id (the invariant the property tests check).
    public var pathsAreUnique: Bool {
        var seen = Set<String>()
        for r in byID.values { if !seen.insert(Self.key(r.repo, r.path)).inserted { return false } }
        return seen.count == byPath.count && byPath.allSatisfy { byID[$0.value].map { Self.key($0.repo, $0.path) } == $0.key }
    }

    enum CodingKeys: String, CodingKey { case records }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        for r in try c.decode([ItemRecord].self, forKey: .records) { put(r) }
        touched.removeAll()
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(byID.values.sorted { $0.id.raw < $1.id.raw }, forKey: .records)
    }
}
