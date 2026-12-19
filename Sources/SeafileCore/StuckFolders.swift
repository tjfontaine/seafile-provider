import Foundation

/// Folders an earlier build answered as packages (finding 268, Mac results on 286f1da). Builds 3ac571f
/// and 37989e7 typed a folder named like a package (a .photoslibrary the system made as public.folder) as
/// a package. The system then kept that item as a document. It asks for its contents, which a folder
/// does not have (we refuse: 259), and it holds the item in its pending set ("Syncing N items" for good).
/// Its local files went into a "<name> 2" copy that the system never offers us.
///
/// Apple: the pending set "only contains items that are already known to the File Provider extension",
/// and an item stays there when "pending changes to the item have raised an error". So the pending items
/// are these originals, not the " 2" copies, which the system does not count as ours. Nothing is moved,
/// merged or deleted here. Each such folder gets a Needs a look row. Its Try Again asks the system to
/// re-import the folder's parent (`reimportItems(below:)`): the system re-offers what is on disk there
/// through createItem with mayAlreadyExist, so the " 2" copy is uploaded as a folder of its own. The
/// person then moves its files into the original.
extension SyncEngine {
    static let stuckFoldersKey = "stuck_folders"

    func stuckFolders() async -> [String: Date] {
        guard let s = try? await store.meta(Self.stuckFoldersKey) else { return [:] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: Date].self, from: Data(s.utf8))) ?? [:]
    }

    func saveStuckFolders(_ m: [String: Date]) async {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let s = m.isEmpty ? nil : (try? enc.encode(m)).map { String(decoding: $0, as: UTF8.self) }
        try? await store.setMeta(Self.stuckFoldersKey, s)
    }

    /// The system asked for the contents of a folder, which only a package has: it still holds the item
    /// as a document from an earlier build. Noted once and shown in Needs a look. Returns whether it was new.
    @discardableResult
    public func noteStuckFolder(_ id: ItemID) async -> Bool {
        var m = await stuckFolders()
        guard m[id.raw] == nil, (try? record(id)) != nil else { return false }
        m[id.raw] = Date()
        await saveStuckFolders(m)
        await diagnostics.log(.warning, "write", "folder \(id.raw) is held by the system as a document (an earlier build)",
                              public: "stuck folder \(id.raw): the system holds it as a document; shown in Needs a look")
        onChange?()
        return true
    }

    func clearStuckFolder(_ raw: String) async {
        var m = await stuckFolders()
        guard m.removeValue(forKey: raw) != nil else { return }
        await saveStuckFolders(m)
    }

    /// The Needs a look rows, one per stuck folder the engine still has.
    func stuckFolderRows() async -> [NeedsALookItem] {
        var out: [NeedsALookItem] = []
        for (raw, date) in await stuckFolders() {
            let id = ItemID(raw: raw)
            guard let r = try? record(id) else { continue }
            // over once the system hands it over as a package again, or its server folder has files (269)
            let filled = map.records(inLibrary: r.repo).contains { !$0.entry.isDirectory && $0.path.hasPrefix(r.path + "/") }
            if !plainFolders.contains(id) || filled {
                await clearStuckFolder(raw)
                await diagnostics.log(.info, "write", "stuck folder \(raw): complete on the server; row cleared",
                                      public: "stuck folder \(raw): \(filled ? "its server folder has files" : "a package again"); row cleared")
                continue
            }
            out.append(NeedsALookItem(id: "s\(raw)", kind: .stuckFolder, library: libraries[r.repo]?.name ?? r.repo.value, path: r.path,
                                      itemID: raw, detail: nil, date: date))
        }
        return out
    }

    /// Try Again on a stuck folder's row: the system is asked to re-import the folder's parent, which
    /// re-offers the "<name> 2" copy beside it. Nothing local is changed by us.
    func retryStuckFolder(_ raw: String) async throws {
        let r = try record(ItemID(raw: raw))
        guard let reimport = reimportBelow else { throw EngineError.notAllowed("re-import is not available here") }
        await diagnostics.log(.info, "write", "stuck folder \(raw): re-import of its parent requested",
                              public: "stuck folder \(raw): re-import below \(r.parent.raw) requested")
        try await reimport(r.parent)
    }
}
