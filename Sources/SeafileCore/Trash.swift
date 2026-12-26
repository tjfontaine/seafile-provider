import Foundation

// Finder's Trash backed by the library trash on the server (finding 151, replacing the always-empty trash
// of findings 74 and 75).
//
// - Move to Trash deletes on Seafile, which keeps the item in the library's trash for the server's
//   retention period, and keeps a record here: where it was, and the commit that still has it.
// - The trash container lists those records, so Finder's Trash shows the items, also after a restart.
// - Put Back restores through the server's trash (revert from that commit) at the original path, under the
//   same identifier, then moves it if Finder put it somewhere else.
// - Deleting from Finder's Trash (or emptying it) forgets the record only: the server keeps its own copy
//   until its retention ends, and the web UI can still restore it.
//
// - What a trashed folder held is listed from the commit the server's trash entry names, read-only, under
//   identifiers derived from the folder's and the path, so the same items keep them when the folder is
//   restored (finding 171).
// - An item restored on the server (the web UI's trash, or Put Back) comes back under the identifier the
//   trash showed, and leaves the trash: the trash enumerator reports it updated with its new parent, not
//   deleted (finding 170).
//
// Limits (Seafile's API): a folder's contents are not kept as separate trash items (the folder comes back
// whole); a trashed file can be read (Quick Look) through its file id while the server still has the
// blocks; a Put Back onto a name that is in use again is refused, because the server's revert would
// overwrite the newer item.

/// One item in Finder's Trash.
public struct TrashRecord: Sendable, Equatable {
    public var id: ItemID
    public var repo: RepoID
    /// Where it was (library-relative), exactly as the server spelled it.
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var mtime: Int64
    public var fileID: ObjectID?
    /// The server's trash entry's commit (the one that still has the item); nil until looked up.
    public var commitID: ObjectID?
    public var trashedAt: Date

    public var name: String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }
    public var parentDir: String { let d = String(path[..<path.lastIndex(of: "/")!]); return d.isEmpty ? "/" : d }

    public init(id: ItemID, repo: RepoID, path: String, isDirectory: Bool, size: Int64, mtime: Int64,
                fileID: ObjectID?, commitID: ObjectID? = nil, trashedAt: Date = Date()) {
        self.id = id; self.repo = repo; self.path = path; self.isDirectory = isDirectory; self.size = size
        self.mtime = mtime; self.fileID = fileID; self.commitID = commitID; self.trashedAt = trashedAt
    }

    /// The newest server trash entry for this item (the server lists what was deleted in one folder).
    public static func match(_ entries: [TrashEntry], name: String, isDirectory: Bool) -> TrashEntry? {
        entries.filter { nfc($0.name) == nfc(name) && $0.isDirectory == isDirectory && $0.commitID != nil }
            .max { $0.deletedTime < $1.deletedTime }
    }
}

extension StateStore {
    public func trashInsert(_ t: TrashRecord) throws {
        try db.query("INSERT OR REPLACE INTO trashed(item_id, repo, path, is_dir, size, mtime, fs_id, commit_id, trashed_at) VALUES(?,?,?,?,?,?,?,?,?)", [
            .text(t.id.raw), .text(t.repo.value), .text(t.path), .int(t.isDirectory ? 1 : 0), .int(t.size), .int(t.mtime),
            t.fileID.map { .text($0.hex) } ?? .null, t.commitID.map { .text($0.hex) } ?? .null,
            .double(t.trashedAt.timeIntervalSinceReferenceDate)])
    }

    public func trashRemove(_ id: ItemID) throws { try db.query("DELETE FROM trashed WHERE item_id=?", [.text(id.raw)]) }

    public func trashRecords() throws -> [TrashRecord] {
        try db.query("SELECT item_id, repo, path, is_dir, size, mtime, fs_id, commit_id, trashed_at FROM trashed").compactMap { r in
            guard let id = r[0].text, let repo = r[1].text.flatMap(RepoID.init), let path = r[2].text else { return nil }
            return TrashRecord(id: ItemID(raw: id), repo: repo, path: path, isDirectory: r[3].int == 1, size: r[4].int ?? 0,
                               mtime: r[5].int ?? 0, fileID: r[6].text.flatMap(ObjectID.init), commitID: r[7].text.flatMap(ObjectID.init),
                               trashedAt: Date(timeIntervalSinceReferenceDate: r[8].doubleValue))
        }
    }
}

extension StateStore {
    static let trashKidsKey = "trash_kids"
    public func trashKids() throws -> [TrashChild] {
        guard let s = try meta(Self.trashKidsKey) else { return [] }
        return (try? JSONDecoder().decode([TrashChild].self, from: Data(s.utf8))) ?? []
    }
    public func setTrashKids(_ kids: [TrashChild]) throws {
        let d = try JSONEncoder().encode(kids.sorted { $0.id.raw < $1.id.raw })
        try setMeta(Self.trashKidsKey, kids.isEmpty ? nil : String(decoding: d, as: UTF8.self))
    }
}

extension SyncEngine {
    /// Keeps what is known about trashed folders' contents in the store (finding 177).
    func saveTrashKids() async {
        do { try await store.setTrashKids(Array(trashKids.values)) } catch {
            await diagnostics.log(.error, "trash", "saving trashed folders' contents: \(Redact.error(error))")
        }
    }

    /// A trashed item as Finder sees it: in the trash container, with what it had.
    func trashedItem(_ t: TrashRecord) -> ProviderItem {
        let version = Data((t.fileID?.hex ?? "dir").utf8)
        let meta = Data(SHA1.digest(Data("trash\u{0}\(t.path)\u{0}\(t.trashedAt.timeIntervalSinceReferenceDate)".utf8)))
        return ProviderItem(id: t.id, parent: .trash, filename: t.name, kind: t.isDirectory ? .folder : .file, size: t.size,
                            mtime: Date(timeIntervalSince1970: TimeInterval(t.mtime)), contentVersion: version, metadataVersion: meta,
                            readOnly: false, pinned: false, hasLocalChanges: false, repo: t.repo, path: t.path, fileID: t.fileID,
                            local: localMetadata(for: t.id))
    }

    /// What is in Finder's Trash: items trashed here whose library is still shown (and not back in place).
    public func trashedItems() -> [ProviderItem] {
        trashed.values.filter { map.record($0.id) == nil && isVisible($0.repo) }
            .sorted { $0.id.raw < $1.id.raw }.map(trashedItem)
    }

    func trashedRecord(_ id: ItemID) -> TrashRecord? {
        guard let t = trashed[id], map.record(id) == nil else { return nil }
        return t
    }

    public func isTrashed(_ id: ItemID) -> Bool { trashedRecord(id) != nil }

    /// Move to Trash: deletes on the server (into the library trash) and keeps a record. Returns the item
    /// as it now is, in the trash container. A delete the server refused (changed since) throws.
    public func trash(_ id: ItemID, baseContentVersion: Data? = nil) async throws -> ProviderItem {
        if id.libraryRepo != nil { throw EngineError.notAllowed("libraries are deleted in the web UI") }
        try await holdDeleteIfUnproven(id) // 269c
        let r = try record(id)
        var t = TrashRecord(id: id, repo: r.repo, path: r.path, isDirectory: r.entry.isDirectory, size: r.entry.size,
                            mtime: r.entry.mtime, fileID: r.entry.isDirectory ? nil : ObjectID(r.entry.id))
        // what the system has inside a folder stays with it, under the same identifiers (finding 177)
        let kids = r.entry.isDirectory ? map.subtree(of: id).map { TrashChild($0, trashID: id) } : []
        // recorded first: a crash after the server's delete still leaves it in Finder's Trash
        try await store.trashInsert(t)
        trashed[id] = t
        let deleted: Bool
        do { deleted = try await delete(id, baseContentVersion: baseContentVersion) } catch {
            try? await store.trashRemove(id); trashed[id] = nil
            throw error
        }
        guard deleted else {
            try? await store.trashRemove(id); trashed[id] = nil
            throw EngineError.versionMismatch
        }
        if !kids.isEmpty {
            for k in kids { trashKids[k.id] = k }
            await saveTrashKids()
        }
        if let e = try? await client.trash(r.repo, path: t.parentDir), let m = TrashRecord.match(e, name: t.name, isDirectory: t.isDirectory) {
            t.commitID = m.commitID
            try? await store.trashInsert(t)
            trashed[id] = t
        }
        await diagnostics.log(.info, "trash", "moved \(r.path) to the trash")
        return trashedItem(t)
    }

    /// Put Back: restores from the library trash at the original path under the same identifier, then
    /// moves it to `toParent`/`newName` if that is somewhere else. Refused when the original name is in
    /// use again (the server's restore would overwrite it).
    public func putBack(_ id: ItemID, toParent: ItemID, newName: String) async throws -> ProviderItem {
        guard var t = trashedRecord(id) else { throw EngineError.noSuchItem(id) }
        try await checkWritable(t.repo)
        if try await client.dirent(t.repo, path: t.path) != nil { throw EngineError.nameTaken }
        if t.commitID == nil {
            let e = try await client.trash(t.repo, path: t.parentDir)
            t.commitID = TrashRecord.match(e, name: t.name, isDirectory: t.isDirectory)?.commitID
        }
        guard let commit = t.commitID else {
            throw EngineError.notAllowed("\(t.name) is no longer in the library's trash on the server")
        }
        // the library is brought past the delete first: a later sync then sees the restored item as added
        // at a path we already hold (keeping its identifier), not as deleted and added again
        if try await store.anchor(t.repo) != nil { _ = try? await sync(t.repo) }
        try await client.restoreFromTrash(t.repo, TrashEntry(parentDir: t.parentDir, name: t.name, isDirectory: t.isDirectory,
                                                              size: t.size, commitID: commit, objectID: t.fileID, deletedTime: ""))
        guard let entry = try await client.dirent(t.repo, path: t.path) else { throw EngineError.noSuchItem(id) }
        // the sync takes the restored item back under its identifier, and what is in a folder under the
        // identifiers Finder's Trash showed them with (finding 170); adopted here only when it couldn't
        if try await store.anchor(t.repo) != nil { _ = try? await sync(t.repo) }
        if map.record(id) == nil {
            map.adopt(id, repo: t.repo, path: t.path, entry: entry)
            try await store.trashRemove(id)
            trashed[id] = nil
            trashKids = trashKids.filter { $0.value.trashID != id }
            await saveTrashKids()
            try await persist()
        }
        // a parent folder the restore made again comes in with the sync: hang the item under it
        if let r = map.record(id), t.parentDir != "/", r.parent != (map.id(repo: t.repo, path: t.parentDir) ?? r.parent) {
            map.adopt(id, repo: t.repo, path: r.path, entry: entry)
            try await persist()
        }
        await diagnostics.log(.info, "trash", "put back \(t.path)")
        onChange?()
        // Finder may put it back somewhere else than where it was
        if let (repo, target) = try? path(in: toParent, name: newName), repo != t.repo || nfc(target) != nfc(t.path) {
            return try await move(id, toParent: toParent, newName: newName)
        }
        return try item(id).orThrow(EngineError.noSuchItem(id))
    }

    /// Deleting from Finder's Trash (or emptying it): the record goes; the server's trash keeps its copy
    /// until its own retention ends.
    public func removeFromTrash(_ id: ItemID) async throws {
        guard trashed[id] != nil else { return }
        try await store.trashRemove(id)
        trashed[id] = nil
        if trashKids.values.contains(where: { $0.trashID == id }) {
            trashKids = trashKids.filter { $0.value.trashID != id }
            await saveTrashKids()
        }
        try await store.logChange(id, deleted: true)
        onChange?()
    }
}

/// The trash container item (finding 175). Capabilities as Nextcloud's File Provider gives its trash
/// container (whose users see trashed items in Finder's Trash): enumerate, delete, rename, reparent,
/// write and trash. Each is harmless here: a rename or write of the container itself changes nothing
/// (the extension answers with the container as it is), nothing can be created in it, and deleting it
/// empties it (our records only; the server's trash keeps everything) while the container stays.
///
/// Finding 176: on 98e6631 Finder asked for Touch ID to move an item to the Trash; the domain's `.Trash`
/// was dr-x------ (not writable), which is what Finder protects. The container now also allows adding
/// items (moving into it) and says it is owner-writable, as Nextcloud's does ([.userReadable,
/// .userWritable]; ours keeps execute, which a folder needs to be traversed).
/// The domain root, whose children are the libraries: it can be read, listed, and new folders created
/// there become new Seafile libraries. Loose files at the top level are still refused.
public enum RootContainer {
    public static let capabilities: ItemCapabilities = [.read, .enumerate, .addSubItems]
    public static let addRefusal = "Only libraries can be at the top level. Put files in a library, or create a new library in the Seafile app."
}

public enum TrashContainer {
    public static let capabilities: ItemCapabilities = [.enumerate, .delete, .rename, .reparent, .write, .trash, .addSubItems]
    public static let fileSystemFlags: FileSystemFlags = [.userReadable, .userWritable, .userExecutable]
    public static let filename = "Trash"
}

extension SyncEngine {
    /// Deleting the trash container: forgets every trashed record, as deleting each one from Finder's
    /// Trash does. Returns how many there were.
    @discardableResult
    public func emptyTrash() async throws -> Int {
        let ids = Array(trashed.keys)
        for id in ids { try await removeFromTrash(id) }
        await diagnostics.log(.info, "trash", "emptied: \(ids.count) item(s) forgotten; the server's trash keeps them")
        return ids.count
    }
}

/// A file or folder inside a trashed folder (finding 171), as read from the trash entry's commit.
///
/// Finding 177: the system never enumerated a trashed folder, so lazily listed children never reached
/// the domain's `.Trash`. What the system already has inside a folder is kept at the moment of the trash,
/// under the identifiers it knows, with the trashed folder as their root: it is reported updated, not
/// deleted, and is kept in the store across restarts.
public struct TrashChild: Sendable, Equatable, Codable {
    public var id: ItemID
    public var parent: ItemID
    /// The trashed folder it is in (at any depth).
    public var trashID: ItemID
    public var repo: RepoID
    /// Where it was (library-relative).
    public var path: String
    public var entry: Dirent

    public init(id: ItemID, parent: ItemID, trashID: ItemID, repo: RepoID, path: String, entry: Dirent) {
        self.id = id; self.parent = parent; self.trashID = trashID; self.repo = repo; self.path = path; self.entry = entry
    }

    /// A known item inside a folder being trashed, kept as it was.
    public init(_ r: ItemRecord, trashID: ItemID) {
        self.init(id: r.id, parent: r.parent, trashID: trashID, repo: r.repo, path: r.path,
                  entry: Dirent(id: ObjectID(r.entry.id) ?? .empty, mode: r.entry.mode, mtime: r.entry.mtime, name: r.name, size: r.entry.size))
    }

    enum CodingKeys: String, CodingKey { case id, parent, trashID, repo, path, fsID, mode, mtime, size }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let path = try c.decode(String.self, forKey: .path)
        let name = String(path[path.index(after: path.lastIndex(of: "/") ?? path.startIndex)...])
        self.init(id: try c.decode(ItemID.self, forKey: .id), parent: try c.decode(ItemID.self, forKey: .parent),
                  trashID: try c.decode(ItemID.self, forKey: .trashID), repo: try c.decode(RepoID.self, forKey: .repo), path: path,
                  entry: Dirent(id: try c.decode(ObjectID.self, forKey: .fsID), mode: try c.decode(UInt32.self, forKey: .mode),
                                mtime: try c.decode(Int64.self, forKey: .mtime), name: name, size: try c.decodeIfPresent(Int64.self, forKey: .size)))
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(parent, forKey: .parent); try c.encode(trashID, forKey: .trashID)
        try c.encode(repo, forKey: .repo); try c.encode(path, forKey: .path); try c.encode(entry.id, forKey: .fsID)
        try c.encode(entry.mode, forKey: .mode); try c.encode(entry.mtime, forKey: .mtime); try c.encodeIfPresent(entry.size, forKey: .size)
    }

    static let readOnlyReason = "items in a trashed folder come back with the folder (Put Back the folder, or Restore Deleted Files)"

    /// Derived, not minted: the same item gets the same identifier after a restart, and when its folder
    /// is restored (the sync reuses it).
    public static func id(in trashID: ItemID, path: String) -> ItemID {
        ItemID(raw: "i:t" + SHA1.hexDigest(Data("\(trashID.raw)\u{0}\(nfc(path))".utf8)))
    }
}

extension SyncEngine {
    /// Whether an item is inside a trashed folder (finding 177).
    public func isInTrashedFolder(_ id: ItemID) -> Bool { trashKid(id) != nil }

    /// A child of a trashed folder whose folder is still in Finder's Trash.
    func trashKid(_ id: ItemID) -> TrashChild? {
        guard let k = trashKids[id], trashedRecord(k.trashID) != nil else { return nil }
        return k
    }

    /// What trashed folders hold, as known (the working set's last page carries it too, finding 177).
    public func trashedFolderContents() -> [ProviderItem] {
        trashKids.values.filter { trashedRecord($0.trashID) != nil && isVisible($0.repo) }
            .sorted { $0.id.raw < $1.id.raw }.map(trashChildItem)
    }

    func trashChildItem(_ k: TrashChild) -> ProviderItem {
        let dir = k.entry.isDirectory
        let meta = Data(SHA1.digest(Data("trashkid\u{0}\(k.path)\u{0}\(k.parent.raw)\u{0}\(k.entry.mtime)".utf8)))
        return ProviderItem(id: k.id, parent: k.parent, filename: k.entry.name, kind: dir ? .folder : .file, size: k.entry.size ?? 0,
                            mtime: Date(timeIntervalSince1970: TimeInterval(k.entry.mtime)), contentVersion: Data((dir ? "dir" : k.entry.id.hex).utf8),
                            metadataVersion: meta, readOnly: true, pinned: false, hasLocalChanges: false, repo: k.repo, path: k.path,
                            fileID: dir ? nil : k.entry.id, local: localMetadata(for: k.id))
    }

    /// What a trashed folder (or a folder inside one) held: read from the commit the server's trash entry
    /// names, which still has it (finding 171). Empty when the server no longer has that commit.
    func trashedChildren(of id: ItemID) async throws -> [ProviderItem] {
        let trashID: ItemID, repo: RepoID, base: String, dirID: ObjectID
        if var t = trashedRecord(id) {
            guard t.isDirectory else { return [] }
            if t.commitID == nil, let e = try? await client.trash(t.repo, path: t.parentDir),
               let m = TrashRecord.match(e, name: t.name, isDirectory: true) {
                t.commitID = m.commitID
                try? await store.trashInsert(t)
                trashed[id] = t
            }
            guard let c = t.commitID else { return [] }
            let commit = try await client.commit(t.repo, c)
            guard let d = try await Self.entry(atPath: t.path, root: commit.rootID, in: source(t.repo)), d.isDirectory else { return [] }
            (trashID, repo, base, dirID) = (id, t.repo, t.path, d.id)
        } else if let k = trashKid(id), k.entry.isDirectory {
            (trashID, repo, base, dirID) = (k.trashID, k.repo, k.path, k.entry.id)
        } else { return [] }
        let dir = try await source(repo).directory(dirID)
        // an item kept at the trash (177) keeps its identifier; one never seen gets a derived one (171)
        let known = Dictionary(trashKids.values.filter { $0.trashID == trashID }.map { (nfc($0.path), $0.id) }, uniquingKeysWith: { a, _ in a })
        // unsafe names never reach Finder, here as in the library (finding 211)
        return dir.entries.filter { NameRules.serverProblem($0.name) == nil }.sorted { $0.name < $1.name }.map { e in
            let p = base + "/" + e.name
            let k = TrashChild(id: known[nfc(p)] ?? TrashChild.id(in: trashID, path: p), parent: id, trashID: trashID, repo: repo, path: p, entry: e)
            trashKids[k.id] = k
            return trashChildItem(k)
        }
    }

    /// The dirent at a library-relative path under a root folder object; nil when it isn't there.
    static func entry(atPath path: String, root: ObjectID, in source: RemoteDirectorySource) async throws -> Dirent? {
        var dir = try await source.directory(root)
        let parts = path.split(separator: "/").map(String.init)
        for (i, p) in parts.enumerated() {
            guard let d = dir.entries.first(where: { nfc($0.name) == nfc(p) }) else { return nil }
            if i == parts.count - 1 { return d }
            guard d.isDirectory else { return nil }
            dir = try await source.directory(d.id)
        }
        return nil
    }

    /// The identifier an item a sync adds should keep (finding 170): a trashed item restored at its path
    /// gets its own (a file only when it is the same content); what is inside a restored folder gets the
    /// one the trash listed it under.
    static func reusedID(_ path: String, _ entry: Dirent, _ restoring: [String: TrashRecord],
                         kids: [String: ItemID] = [:]) -> ItemID? {
        let p = nfc(path)
        // a file restored is the same object; a new file someone else saved at the name is not this one
        if let t = restoring[p] {
            guard t.isDirectory == entry.isDirectory, t.isDirectory || t.fileID == nil || t.fileID == entry.id else { return nil }
            return t.id
        }
        var a = Substring(p)
        while let i = a.lastIndex(of: "/"), i != a.startIndex {
            a = a[..<i]
            if let t = restoring[String(a)] { return t.isDirectory ? (kids[p] ?? TrashChild.id(in: t.id, path: p)) : nil }
        }
        return nil
    }

    /// Finder's Trash changes since an anchor (finding 160). What left the trash and is in the library
    /// again (Put Back, or restored on the server) is reported updated with its new parent: a delete
    /// would make the system drop the item it just moved back (finding 170).
    /// What changed in Finder's Trash since `anchor`. nil: the anchor names a generation no longer kept
    /// (the system then enumerates the trash again: syncAnchorExpired).
    public func trashChanges(since anchor: Data) async -> TrashChanges.Result? {
        let current = trashedItems()
        let before: Set<String>
        if let g = TrashChanges.generation(anchor) {
            guard let ids = try? await store.trashIDs(generation: g) else { return nil }
            before = ids
        } else {
            before = TrashChanges.ids(anchor) ?? [] // an anchor from before generations (or none): everything
        }
        var r = TrashChanges.since(before, current: current)
        if let a = await trashAnchor(current) { r.anchor = a }
        let back = r.deleted.compactMap { item($0) }.filter { $0.parent != .trash }
        let ids = Set(back.map(\.id))
        r.updated += back
        r.deleted.removeAll { ids.contains($0) }
        return r
    }

    /// The trash's anchor now: a small generation number, whatever the trash holds (finding 212: the
    /// anchor carried every trashed id and grew with the trash). nil: the store could not record it.
    public func trashAnchor(_ items: [ProviderItem]? = nil) async -> Data? {
        let ids = Set((items ?? trashedItems()).map(\.id.raw))
        guard let g = try? await store.trashGeneration(for: ids) else { return nil }
        return TrashChanges.anchor(generation: g)
    }
}

/// Change enumeration for Finder's Trash (finding 160: the trash container reported no changes, and the
/// Trash window stayed empty). The anchor names a generation whose ids the store keeps (finding 212;
/// the first form carried the ids themselves), so what left the trash since is reported deleted;
/// everything in it now is reported updated.
public enum TrashChanges {
    public struct Result: Sendable, Equatable {
        public var updated: [ProviderItem]
        public var deleted: [ItemID]
        public var anchor: Data
    }

    static let magic = Data("trash1\n".utf8)

    public static func anchor(_ items: [ProviderItem]) -> Data {
        magic + Data(items.map(\.id.raw).sorted().joined(separator: "\n").utf8)
    }

    /// The ids an anchor names; nil when it isn't one of ours (an older anchor: report everything).
    public static func ids(_ anchor: Data) -> Set<String>? {
        guard anchor.starts(with: magic) else { return nil }
        let body = String(decoding: anchor.dropFirst(magic.count), as: UTF8.self)
        return Set(body.split(separator: "\n").map(String.init))
    }

    public static func since(_ anchor: Data, current: [ProviderItem]) -> Result {
        since(ids(anchor) ?? [], current: current)
    }

    /// Against the ids reported before. The anchor in the result is the id form; the engine replaces it
    /// with a generation.
    public static func since(_ before: Set<String>, current: [ProviderItem]) -> Result {
        let now = Set(current.map(\.id.raw))
        let gone = before.subtracting(now).sorted().map { ItemID(raw: $0) }
        return Result(updated: current, deleted: gone, anchor: Self.anchor(current))
    }

    static let magic2 = Data("trash2\n".utf8)

    /// A generation anchor: "trash2\n" and 8 bytes, big-endian (finding 212).
    public static func anchor(generation: UInt64) -> Data {
        var g = generation.bigEndian
        return magic2 + Data(bytes: &g, count: 8)
    }

    /// The generation an anchor names; nil for any other anchor.
    public static func generation(_ anchor: Data) -> UInt64? {
        guard anchor.count == magic2.count + 8, anchor.starts(with: magic2) else { return nil }
        return anchor.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}
