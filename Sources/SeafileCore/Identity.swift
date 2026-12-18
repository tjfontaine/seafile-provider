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
    /// Library-relative path, NFC, starting with "/".
    public var path: String
    public var entry: DirentSnapshot
    /// The item has local changes not yet on the server: never report it deleted (ADR-001, rule 4).
    public var dirty = false

    public var name: String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }

    /// Changes when the content changes: the fs object id (content-addressed, so equal bytes = equal version).
    public var contentVersion: Data { Data(entry.id.utf8) }
    /// Changes when name, parent, mode or mtime change.
    public var metadataVersion: Data {
        Data(SHA1.digest(Data("\(name)\u{0}\(parent.raw)\u{0}\(entry.mode)\u{0}\(entry.mtime)".utf8)))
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

    /// Rebuilds a map from stored rows (no change tracking).
    public init(records: [ItemRecord]) {
        for r in records { put(r) }
        touched.removeAll()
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

    /// Removes an item (and its subtree) after our own successful delete.
    public mutating func removeLocal(_ id: ItemID) {
        guard let r = byID[id] else { return }
        for k in descendants(r.repo, r.path) { remove(k) }
        remove(id)
    }

    private func descendants(_ repo: RepoID, _ path: String) -> [ItemID] {
        let prefix = Self.key(repo, path) + "/"
        return byPath.filter { $0.key.hasPrefix(prefix) }.map(\.value)
    }

    private mutating func remove(_ id: ItemID) {
        guard let r = byID.removeValue(forKey: id) else { return }
        if byPath[Self.key(r.repo, r.path)] == id { byPath[Self.key(r.repo, r.path)] = nil }
        childIndex[r.parent]?.remove(id)
        touched.remove(id)
        removed.insert(id)
    }

    private mutating func put(_ r: ItemRecord) {
        if let old = byID[r.id], old.parent != r.parent { childIndex[old.parent]?.remove(r.id) }
        byID[r.id] = r
        byPath[Self.key(r.repo, r.path)] = r.id
        childIndex[r.parent, default: []].insert(r.id)
        touched.insert(r.id)
        removed.remove(r.id)
    }

    /// Applies TreeDiff output for one library (in the order TreeDiff returns: renames, adds, modifies,
    /// deletes) and returns what changed for the File Provider.
    public mutating func apply(_ changes: [TreeChange], repo: RepoID) -> IdentityUpdate {
        var u = IdentityUpdate()
        func parentID(_ path: String) -> ItemID {
            let pp = Self.parentPath(path)
            return id(repo: repo, path: pp) ?? .library(repo)
        }
        for c in changes {
            switch c {
            case .renamed(let from, let to, _, let new):
                guard let iid = id(repo: repo, path: from), var r = byID[iid] else {
                    if let existing = id(repo: repo, path: to), var r = byID[existing] {
                        // we already moved it ourselves (moveLocal): just refresh the snapshot
                        r.entry = DirentSnapshot(new); put(r); u.updated.append(r)
                    } else {
                        u.updated.append(add(repo: repo, path: to, entry: new, parent: parentID(to)))
                    }
                    continue
                }
                let kids = descendants(repo, from)
                remove(iid)
                r.path = nfc(to); r.parent = parentID(to); r.entry = DirentSnapshot(new)
                put(r)
                u.updated.append(r)
                for k in kids {
                    guard var kr = byID[k] else { continue }
                    remove(k)
                    kr.path = nfc(to) + kr.path.dropFirst(nfc(from).count)
                    put(kr) // parent ids are unchanged: they point at the moved items, which kept their ids
                }
            case .added(let path, let entry):
                if let existing = id(repo: repo, path: path), var r = byID[existing] {
                    // already known (e.g. our own upload echoed back): update in place, keep the id
                    r.entry = DirentSnapshot(entry); put(r); u.updated.append(r)
                } else {
                    u.updated.append(add(repo: repo, path: path, entry: entry, parent: parentID(path)))
                }
            case .modified(let path, _, let new):
                guard let iid = id(repo: repo, path: path), var r = byID[iid] else {
                    u.updated.append(add(repo: repo, path: path, entry: new, parent: parentID(path)))
                    continue
                }
                if r.dirty && !r.entry.isDirectory { u.conflicts.append(r) } // server changed what we are editing
                r.entry = DirentSnapshot(new)
                put(r)
                u.updated.append(r)
            case .deleted(let path, _):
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
        return u
    }

    private mutating func add(repo: RepoID, path: String, entry: Dirent, parent: ItemID) -> ItemRecord {
        let r = ItemRecord(id: .mint(), repo: repo, parent: parent, path: nfc(path), entry: DirentSnapshot(entry))
        put(r)
        return r
    }

    /// Records a rename or move we made ourselves (the server call succeeded): the id stays.
    public mutating func moveLocal(_ id: ItemID, toPath: String) {
        guard var r = byID[id] else { return }
        let from = r.path
        let kids = descendants(r.repo, from)
        remove(id)
        r.path = nfc(toPath)
        r.parent = self.id(repo: r.repo, path: Self.parentPath(toPath)) ?? .library(r.repo)
        put(r)
        for k in kids {
            guard var kr = byID[k] else { continue }
            remove(k)
            kr.path = r.path + kr.path.dropFirst(from.count)
            put(kr)
        }
    }

    /// Registers an item we created ourselves under the identifier the system already gave it.
    public mutating func adopt(_ id: ItemID, repo: RepoID, path: String, entry: Dirent) {
        let parent = self.id(repo: repo, path: Self.parentPath(path)) ?? .library(repo)
        put(ItemRecord(id: id, repo: repo, parent: parent, path: nfc(path), entry: DirentSnapshot(entry)))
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
