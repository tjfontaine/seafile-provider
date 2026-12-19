import Foundation

/// Which of the system's items holds each of our identifiers (finding 269, Mac step 51 on 9867d28).
///
/// createItem's answer gives the system our identifier for its item (Apple: "If you reuse an existing
/// identifier, the system replaces the local copy of the old item with the new one"). After the 268
/// re-import, two of the system's creates were answered with the same folder's id:
/// - one without contents, docID(222334);
/// - one with the package's contents, docID(235992), whose files went into that folder.
/// The system gave the id to the filled one. It moved the old empty one aside ("Lib133 3"), and that one
/// came back again and again as its own create, always answered with the id it no longer held. A delete
/// of it by its template would then have reached the real folder (dropCreate: "landed").
///
/// So each answer is recorded as the template that holds the id now (`create_owners`). An earlier build's
/// state is seeded from the journal (the latest create answered with the id). A create from a template
/// that no longer holds the id is answered once and for all:
/// - with no contents, kept on this Mac only (excludedFromSync) and shown in Needs a look;
/// - a delete of it by its template is local only.
public struct Leftover: Codable, Sendable, Equatable {
    public var template: String
    public var library: String
    public var path: String
    public var heldBy: String        // the item that holds the server folder
    public var date: Date
}

extension SyncEngine {
    static let ownersKey = "create_owners"
    static let leftoversKey = "leftovers"

    func owners() async -> [String: String] {
        guard let s = try? await store.meta(Self.ownersKey), let d = s.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: d)) ?? [:]
    }

    /// Records that `template`'s item now holds `id`.
    func noteOwner(_ id: ItemID, template: String?) async {
        guard let template, id.libraryRepo == nil else { return }
        var m = await owners()
        guard m[id.raw] != template else { return }
        m[id.raw] = template
        if let d = try? JSONEncoder().encode(m) { try? await store.setMeta(Self.ownersKey, String(decoding: d, as: UTF8.self)) }
    }

    /// The template whose item holds `id`: the recorded one, else (state from before 269) the latest
    /// finished create answered with it. nil: unknown.
    func owner(of id: ItemID) async -> String? {
        if let o = await owners()[id.raw] { return o }
        let done = (try? await store.journal(states: [.done])) ?? []
        return done.filter { ($0.kind == .createDirectory || $0.kind == .createFile) && $0.templateID != nil
            && ($0.itemID == id || $0.resultName == id.raw) }
            .max { $0.updated < $1.updated }?.templateID
    }

    func leftovers() async -> [Leftover] {
        guard let s = try? await store.meta(Self.leftoversKey) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Leftover].self, from: Data(s.utf8))) ?? []
    }

    func saveLeftovers(_ list: [Leftover]) async {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let s = list.isEmpty ? nil : (try? enc.encode(list)).map { String(decoding: $0, as: UTF8.self) }
        try? await store.setMeta(Self.leftoversKey, s)
    }

    func noteLeftover(_ l: Leftover) async {
        var list = await leftovers()
        let new = !list.contains { $0.template == l.template }
        list.removeAll { $0.template == l.template }
        list.append(l)
        await saveLeftovers(list)
        if new { onChange?() }
    }

    func clearLeftover(_ template: String) async {
        let list = await leftovers()
        let left = list.filter { $0.template != template }
        if left.count != list.count { await saveLeftovers(left) }
    }

    func leftoverRows() async -> [NeedsALookItem] {
        await leftovers().map {
            NeedsALookItem(id: "l\($0.template)", kind: .leftover, library: $0.library, path: $0.path, itemID: $0.template,
                           detail: nil, date: $0.date)
        }
    }
}
