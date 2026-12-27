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

/// How an id was last handed to a template (finding 269b). `adopted`: a create with no contents was
/// answered with a folder that already had files. If that answer bound the id to an empty local copy, a
/// delete of the copy would reach the filled folder, so such a delete is held until the person confirms.
public enum OwnerKind: String, Codable, Sendable {
    case made        // the create made the item (a new folder or file)
    case contents    // the create brought contents (a file, or a package's tree)
    case adopted     // contents none, answered with an existing folder that has files
    case confirmed   // the person confirmed a held delete (Mark as Resolved on its row)
    case unknown     // recorded by the first 269 build, which kept no kind: treated as adopted
}

public struct Owner: Equatable, Sendable {
    public var template: String
    public var kind: OwnerKind
}

extension SyncEngine {
    static let ownersKey = "create_owners"
    static let leftoversKey = "leftovers"

    func owners() async -> [String: Owner] { (try? await store.owners()) ?? [:] }

    func claimAdoption(_ id: ItemID, template: String) async throws -> Bool {
        guard id.libraryRepo == nil, !template.isEmpty else { return false }
        return try await store.claimAdoption(id.raw, template: template)
    }

    func noteOwner(_ id: ItemID, template: String?, kind: OwnerKind) async {
        guard let template, id.libraryRepo == nil else { return }
        do { try await store.recordOwner(id.raw, template: template, kind: kind) }
        catch { await diagnostics.log(.error, "write", "record owner: \(Redact.error(error))") }
    }

    func recordedOwner(of id: ItemID) async -> Owner? {
        do { return try await store.owner(id.raw) }
        catch {
            // A failed read is not permission to adopt the item or fall back to the journal.
            await diagnostics.log(.error, "write", "read owner: \(Redact.error(error))")
            return Owner(template: "", kind: .unknown)
        }
    }

    /// Whether the folder at `r` holds a file on the server: the map first, else the server, folder by
    /// folder until the first file (a package's tree is not in the map). Unreadable counts as filled:
    /// the answer only ever holds something back.
    func hasFiles(_ r: ItemRecord) async -> Bool {
        if map.subtree(of: r.id).contains(where: { !$0.entry.isDirectory }) { return true }
        var queue = [r.path]
        while let dir = queue.popLast() {
            guard let list = try? await client.listDirectory(r.repo, path: dir) else { return true }
            if list.contains(where: { !$0.isDirectory }) { return true }
            queue += list.map { (dir == "/" ? "" : dir) + "/" + $0.name }
        }
        return false
    }

    /// A directory create with no contents that would be answered with `id` (by template and path, or
    /// as the folder already at that path): whether `id` must not be given to it (269b). Only a folder
    /// with files is at stake. Not given when another template is the recorded holder; and, for a
    /// package without contents (a package comes with its directory as contents, finding 250, so one
    /// without is the system's second item for the path), unless this template is the recorded holder
    /// with a known kind. The journal is no witness: a replay that sends a package's tree into the
    /// folder leaves no create entry, so the only create it shows can be the empty one (the Mac's state).
    /// A plain folder with no record (from before 269) is answered as before, so a re-import of the
    /// person's folders still finds them.
    func mustNotAnswer(_ id: ItemID, template: String, packageWithoutContents: Bool) async -> Bool {
        guard let r = map.record(id), r.entry.isDirectory, template != id.raw, await hasFiles(r) else { return false }
        if let o = await recordedOwner(of: id) {
            if o.template != template { return true }
            return packageWithoutContents && (o.kind == .unknown || o.kind == .adopted)
        }
        return packageWithoutContents
    }

    /// The holder's template for a delete by template (dropCreate): the recorded one, else the journal's
    /// only one; nil when unknown or ambiguous. A delete it lets through still meets the 269c hold.
    func owner(of id: ItemID) async -> String? {
        if let o = await recordedOwner(of: id) { return o.template }
        do {
            let templates = try await store.journalTemplates(answeredWith: id)
            return templates.count == 1 ? templates.first : nil
        } catch {
            await diagnostics.log(.error, "write", "read owner journal: \(Redact.error(error))")
            return "" // Do not let a template delete through on a failed lookup.
        }
    }

    /// A delete or Move to Trash of a folder with files, through an id last handed to a create that
    /// brought no contents (adopted, or recorded without a kind): held, with a row, until the person
    /// confirms (269c). The item deleted on this Mac may be an empty leftover bound to the filled folder.
    func holdDeleteIfUnproven(_ id: ItemID) async throws {
        guard let r = map.record(id), r.entry.isDirectory,
              let o = try await store.owner(id.raw), o.kind == .adopted || o.kind == .unknown, await hasFiles(r) else { return }
        if try await store.holdDelete(id.raw, owner: o) { onChange?() }
        await diagnostics.log(.warning, "write", "delete of \(id.raw) held: its server folder has files and its last create brought none",
                              public: "delete of \(id.raw) held: the server folder has files and the item's last create brought none; shown in Needs a look")
        throw EngineError.notAllowed(Self.heldPrefix + " the folder on the server has files")
    }

    static let heldDeletesKey = "held_deletes"
    static let heldPrefix = "held:"

    func heldDeletes() async -> [String: Date] {
        do { return try await store.heldDeletes() }
        catch {
            await diagnostics.log(.error, "write", "read held deletes: \(Redact.error(error))")
            return [:]
        }
    }

    /// Mark as Resolved: only a still-held item can become confirmed.
    func confirmHeldDelete(_ raw: String) async {
        do { guard try await store.confirmHeldDelete(raw) else { return } }
        catch {
            await diagnostics.log(.error, "write", "confirm held delete: \(Redact.error(error))")
            return
        }
        await diagnostics.log(.info, "write", "held delete of \(raw) confirmed", public: "held delete of \(raw) confirmed by the person")
    }

    func heldDeleteRows() async -> [NeedsALookItem] {
        var out: [NeedsALookItem] = []
        for (raw, date) in await heldDeletes() {
            guard let r = map.record(ItemID(raw: raw)) else { continue }
            out.append(NeedsALookItem(id: "h\(raw)", kind: .deleteHeld, library: libraries[r.repo]?.name ?? r.repo.value, path: r.path,
                                      itemID: raw, detail: nil, date: date))
        }
        return out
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