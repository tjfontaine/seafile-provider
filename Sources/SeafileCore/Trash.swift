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
        try db.query("INSERT OR REPLACE INTO trashed VALUES(?,?,?,?,?,?,?,?,?)", [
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

extension SyncEngine {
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
        let r = try record(id)
        var t = TrashRecord(id: id, repo: r.repo, path: r.path, isDirectory: r.entry.isDirectory, size: r.entry.size,
                            mtime: r.entry.mtime, fileID: r.entry.isDirectory ? nil : ObjectID(r.entry.id))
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
        try checkWritable(t.repo)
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
        map.adopt(id, repo: t.repo, path: t.path, entry: entry)
        try await store.trashRemove(id)
        trashed[id] = nil
        try await persist()
        // a folder's contents (and a parent folder the restore made again) come in with the sync; adopting
        // again afterwards hangs the item under a parent that was only now brought in
        if try await store.anchor(t.repo) != nil { _ = try? await sync(t.repo) }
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
        try await store.logChange(id, deleted: true)
        onChange?()
    }
}

/// Change enumeration for Finder's Trash (finding 160: the trash container reported no changes, and the
/// Trash window stayed empty). The anchor carries the trashed ids last reported, so what left the trash
/// since is reported deleted; everything in it now is reported updated.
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
        let now = Set(current.map(\.id.raw))
        let gone = (ids(anchor) ?? []).subtracting(now).sorted().map { ItemID(raw: $0) }
        return Result(updated: current, deleted: gone, anchor: Self.anchor(current))
    }
}
