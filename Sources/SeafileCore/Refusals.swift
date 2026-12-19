import Foundation

/// Writes the extension refuses before anything is journaled (finding 252, Mac VERIFY 139 and 153): a new
/// item at the top level, a folder or a rename to a name this server can't store (emoji before the
/// utf8mb4 migration). The system keeps such an item on this Mac and holds it in its pending set. Before
/// this nothing said so: no badge, no row, the menu "Up to date" or "Syncing" for good. Each refusal is
/// recorded under the system's name for the item (the create's template identifier, or the item's id
/// for a rename), shown as a Needs a look row, and cleared when that item is created or renamed after
/// all, dropped or deleted, or marked resolved.
public struct Refusal: Codable, Sendable, Equatable {
    public enum Why: String, Codable, Sendable { case topLevel, nameRefused, fileNameRefused } // nameRefused: a folder's name
    public var key: String
    public var why: Why
    public var library: String       // its name; "" at the top level
    public var path: String          // in the library, or "/<name>" at the top level
    public var itemID: String?       // a rename: the item it is about
    public var date: Date

    public init(key: String, why: Why, library: String, path: String, itemID: String? = nil, date: Date = Date()) {
        self.key = key; self.why = why; self.library = library; self.path = path; self.itemID = itemID; self.date = date
    }

    /// The key of a create the system names `template` (nil in tests and some callers: parent and name).
    public static func createKey(template: String?, parent: ItemID, name: String) -> String {
        template ?? "\(parent.raw)/\(name)"
    }
}

extension SyncEngine {
    static let refusalsKey = "refusals"
    static let refusalsKept = 200

    public func refusals() async -> [Refusal] {
        guard let s = try? await store.meta(Self.refusalsKey) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Refusal].self, from: Data(s.utf8))) ?? []
    }

    func saveRefusals(_ list: [Refusal]) async {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let kept = Array(list.sorted { $0.date > $1.date }.prefix(Self.refusalsKept))
        let s = kept.isEmpty ? nil : (try? enc.encode(kept)).map { String(decoding: $0, as: UTF8.self) }
        try? await store.setMeta(Self.refusalsKey, s)
    }

    /// Records a refusal (replacing an earlier one under the same key), logged publicly by its reason.
    func noteRefusal(_ r: Refusal) async {
        var list = await refusals().filter { $0.key != r.key }
        list.append(r)
        await saveRefusals(list)
        await diagnostics.log(.info, "write", "refused here (\(r.why.rawValue)): \(r.path)",
                              public: "write refused here (\(r.why.rawValue)); shown in Needs a look")
    }

    func clearRefusals(_ keys: [String]) async {
        let list = await refusals()
        let left = list.filter { !keys.contains($0.key) }
        if left.count != list.count { await saveRefusals(left) }
    }
}

/// Refused-here rows whose item the person removed (finding 260, Mac VERIFY 165: `rm -r` of refused
/// top-level items left their rows for good). The system never had those items, so it tells the
/// extension nothing when they go. The app looks for each under the domain's folder in Finder
/// (`getUserVisibleURL(for: .rootContainer)`, which does not materialize what it touches) and dismisses
/// a row whose item is gone while the folder that held it is there. If that folder can't be seen, the row
/// stays.
public enum RefusalSweep {
    /// Where the row's item is under the domain's folder: the top level for a library-less row, else
    /// the library's folder (named by the library) and the row's path.
    public static func url(_ row: NeedsALookItem, root: URL) -> URL {
        var u = row.library.isEmpty ? root : root.appendingPathComponent(row.library)
        for part in row.path.split(separator: "/") { u.appendPathComponent(String(part)) }
        return u
    }

    /// The ids of refused-here rows to dismiss.
    public static func gone(_ rows: [NeedsALookItem], root: URL, exists: (URL) -> Bool) -> [String] {
        rows.filter { $0.kind == .refusedHere }.compactMap { r in
            let u = url(r, root: root)
            return !exists(u) && exists(u.deletingLastPathComponent()) ? r.id : nil
        }
    }
}
