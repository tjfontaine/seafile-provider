import Foundation

// Decisions the File Provider extension needs, kept here so they are tested on Linux. The extension maps
// these platform-neutral answers onto NSFileProviderError, NSFileProviderItemCapabilities,
// NSFileProviderContentPolicy and NSFileProviderItemFields; it makes no decisions of its own.

/// What kind of failure the system should be told about.
public enum ProviderErrorKind: Sendable, Equatable {
    case notAuthenticated          // sign in again (NSFileProviderError.notAuthenticated)
    case serverUnreachable         // offline or no endpoint answered; the system retries later
    case noSuchItem                // the item is gone on the server
    case filenameCollision         // only when we choose not to keep both
    case versionMismatch           // the system's base version is stale: it re-fetches and retries
    case versionNoLongerAvailable  // a strict fetch asked for content the server no longer has
    case serverVersionConflict     // failOnConflict: the server has another version (macOS 26 localVersionConflictingWithServer)
    case directoryNotEmpty         // a non-recursive folder delete found the server folder not empty
    case readOnly                  // library shared read-only (NSCocoaErrorDomain write-no-permission)
    case notAllowed(String)        // e.g. deleting a library from Finder
    case insufficientQuota
    case encryptedLibrary          // shown in Needs a look; never synced
    case cannotSynchronize(String) // anything else: the system keeps the item pending and retries
    case userCancelled             // the system (or the person) cancelled: no badge, no backoff (finding 30)
    case excludedFromSync          // junk (.DS_Store, ._*) and symbolic links: kept on this Mac only (finding 42)
    case paused                    // the person paused syncing: the system waits as for an unreachable server
    case outOfSpace                // a download would leave this Mac too little free space (NSFileWriteOutOfSpaceError)
    case pausedFetch               // paused: this download refused at once, the domain not held (081c225)
}

public enum ProviderErrors {
    public static func classify(_ error: any Error) -> ProviderErrorKind {
        switch error {
        case let e as EngineError:
            switch e {
            case .noSuchItem: return .noSuchItem
            case .notAllowed(let why): return why.contains("read-only") ? .readOnly : .notAllowed(why)
            case .versionMismatch: return .versionMismatch
            case .versionNoLongerAvailable: return .versionNoLongerAvailable
            case .encryptedLibrary: return .encryptedLibrary
            case .excludedFromSync: return .excludedFromSync
            case .nameTaken: return .filenameCollision
            case .keptLocal: return .cannotSynchronize("not on the server yet: kept on this Mac")
            case .paused: return .paused
            case .lowDiskSpace: return .outOfSpace
            case .pausedFetch: return .pausedFetch
            }
        case let e as SeafileError:
            switch e {
            case .transport, .unreachable, .hostNotFound, .connectionRefused, .localNetworkDenied: return .serverUnreachable
            case .unauthorized, .twoFactorRequired: return .notAuthenticated
            case .forbidden: return .readOnly
            case .notFound, .libraryDeleted: return .noSuchItem
            case .conflict: return .versionMismatch
            case .libraryEncrypted: return .encryptedLibrary
            case .server(let status, let body):
                if status == 443 || body.localizedCaseInsensitiveContains("quota") { return .insufficientQuota } // Seafile: 443 = quota
                if status == 401 { return .notAuthenticated }
                if status == 404 { return .noSuchItem }
                // the server is down or overloaded: the whole domain waits; any other 5xx is about this
                // request, so only this item retries (review finding 43)
                if [502, 503, 504].contains(status) { return .serverUnreachable }
                return .cannotSynchronize("HTTP \(status)")
            case .corrupt(let why): return .cannotSynchronize("server data failed verification: \(why)")
            case .insecureTransport(let host): return .notAllowed("refused to send over plain http to \(host)")
            case .preconditionFailed: return .versionMismatch
            case .nameCollision: return .filenameCollision // Finder offers another name
            }
        case let e as ExecutorError:
            switch e {
            case .serverVersionConflict: return .serverVersionConflict
            case .directoryNotEmpty: return .directoryNotEmpty
            case .resultMismatch(let why): return .cannotSynchronize("server stored something else: \(why)")
            case .targetExists: return .filenameCollision
            case .moved: return .cannotSynchronize("the item moved on the server; tried again") // run handles it
            }
        case is CancellationError: return .userCancelled
        default:
            if SeafileClient.isCancellation(error) { return .userCancelled }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain { return .serverUnreachable }
            return .cannotSynchronize(Redact.error(error))
        }
    }

    /// Whether the extension should report the failure to the system as retryable later (true) or final.
    public static func isTransient(_ k: ProviderErrorKind) -> Bool {
        switch k {
        case .serverUnreachable, .cannotSynchronize, .versionMismatch, .paused: return true
        default: return false
        }
    }
}

/// Platform-neutral item capabilities (mapped 1:1 onto NSFileProviderItemCapabilities).
public struct ItemCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let read = ItemCapabilities(rawValue: 1 << 0)
    public static let write = ItemCapabilities(rawValue: 1 << 1)
    public static let reparent = ItemCapabilities(rawValue: 1 << 2)
    public static let rename = ItemCapabilities(rawValue: 1 << 3)
    public static let trash = ItemCapabilities(rawValue: 1 << 4)
    public static let delete = ItemCapabilities(rawValue: 1 << 5)
    public static let addSubItems = ItemCapabilities(rawValue: 1 << 6)
    public static let enumerate = ItemCapabilities(rawValue: 1 << 7)
    public static let evict = ItemCapabilities(rawValue: 1 << 8)
}

/// Platform-neutral folder enumeration policy (NSFileProviderNamespacePolicy, macOS 27): whether the
/// system lists a folder's contents up front or when it is opened.
public enum NamespacePolicy: Sendable, Equatable {
    case inherited
    case materializeEagerly
    case materializeLazily
}

/// Platform-neutral content policy (NSFileProviderContentPolicy).
public enum ContentPolicy: Sendable, Equatable {
    case inherited
    case downloadLazily
    case downloadEagerlyAndKeepDownloaded
}

extension ProviderItem {
    public var capabilities: ItemCapabilities {
        // in Finder's Trash: Put Back (reparent), delete (forget), read a file (finding 151), and trash
        // (moving it to the Trash again changes nothing; Nextcloud's trashed items allow it too, 176)
        if parent == .trash { return kind == .file ? [.read, .reparent, .delete, .trash] : [.read, .enumerate, .reparent, .delete, .trash] }
        // eviction (Finder's Remove Download, NSFileProviderManager.evictItem) removes only this Mac's copy,
        // so read-only items allow it too; folders and libraries too, recursively (Apple: evictItem). A
        // pinned item (Keep Downloaded) does not: its policy keeps it downloaded. The incident on a trial
        // Mac: no item had allowsEvicting, so Finder offered no Remove Download and eviction failed.
        let evict: ItemCapabilities = pinned ? [] : [.evict]
        switch kind {
        case .library:
            // Owned writable libraries can be renamed, trashed, and deleted from Finder;
            // shared/group and read-only ones cannot.
            var base: ItemCapabilities = readOnly ? [.read, .enumerate] : [.read, .enumerate, .addSubItems]
            if !readOnly && isOwned { base.formUnion([.rename, .trash, .delete]) }
            return base.union(evict)
        case .folder:
            let base: ItemCapabilities = readOnly ? [.read, .enumerate] : [.read, .enumerate, .addSubItems, .rename, .reparent, .trash, .delete]
            return base.union(evict)
        case .file:
            let base = ItemCapabilities.read.union(evict)
            return readOnly ? base : base.union([.write, .rename, .reparent, .trash, .delete])
        }
    }

    /// Pinned items are downloaded and kept; libraries default to lazy; everything else inherits.
    public var contentPolicy: ContentPolicy {
        if pinned { return .downloadEagerlyAndKeepDownloaded }
        return kind == .library ? .downloadLazily : .inherited
    }

    /// Libraries are listed lazily (a big library must not enumerate up front); pinned folders eagerly,
    /// so everything under them is known and downloaded; files and other folders inherit.
    public var namespacePolicy: NamespacePolicy {
        if isDirectory && pinned { return .materializeEagerly }
        return kind == .library ? .materializeLazily : .inherited
    }

    /// The uniform type identifier to fall back on when the extension can't derive one from the name.
    public var fallbackTypeIdentifier: String { isDirectory ? "public.folder" : "public.data" }
}

/// Platform-neutral changed-field set (NSFileProviderItemFields).
public struct ItemFields: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let contents = ItemFields(rawValue: 1 << 0)
    public static let filename = ItemFields(rawValue: 1 << 1)
    public static let parent = ItemFields(rawValue: 1 << 2)
    public static let contentModificationDate = ItemFields(rawValue: 1 << 3)
    public static let creationDate = ItemFields(rawValue: 1 << 4)
    public static let lastUsedDate = ItemFields(rawValue: 1 << 5)
    public static let tagData = ItemFields(rawValue: 1 << 6)
    public static let favoriteRank = ItemFields(rawValue: 1 << 7)
    public static let extendedAttributes = ItemFields(rawValue: 1 << 8)
    public static let fileSystemFlags = ItemFields(rawValue: 1 << 9)
    public static let typeAndCreator = ItemFields(rawValue: 1 << 10)
}

/// What a modifyItem call should do on the server.
public struct ModifyPlan: Sendable, Equatable {
    public var move: (parent: ItemID, name: String)?
    public var uploadContents: Bool
    /// Fields the server can't store; the extension reports them as handled (not pending), so the system
    /// keeps them locally and does not retry forever.
    public var ignored: ItemFields

    public static func == (a: ModifyPlan, b: ModifyPlan) -> Bool {
        a.move?.parent == b.move?.parent && a.move?.name == b.move?.name && a.uploadContents == b.uploadContents && a.ignored == b.ignored
    }

    public static let serverFields: ItemFields = [.contents, .filename, .parent, .contentModificationDate]
    /// Fields kept on this Mac in the state store (review finding 46). favoriteRank is not among them:
    /// macOS has no item property to return it (Mac Catalyst only).
    public static let localFields: ItemFields = [.tagData, .lastUsedDate]
    /// Whether this change sets any of the locally kept fields.
    public var setsLocalMetadata: Bool { !ignored.intersection(Self.localFields).isEmpty }

    public static func make(current: ProviderItem, changed: ItemFields, newName: String, newParent: ItemID, hasContents: Bool) -> ModifyPlan {
        var p = ModifyPlan(move: nil, uploadContents: false, ignored: changed.subtracting(serverFields))
        if changed.contains(.filename) || changed.contains(.parent) {
            let name = newName, parent = changed.contains(.parent) ? newParent : current.parent
            if name != current.filename || parent != current.parent { p.move = (parent, name) }
        }
        // mtime alone can't be set without new contents (Seafile stores mtime per commit): treat it as handled.
        if changed.contains(.contents) && hasContents { p.uploadContents = true }
        else if changed.contains(.contentModificationDate) { p.ignored.insert(.contentModificationDate) }
        return p
    }
}

/// Runs a modify's steps in order: the move, then the upload. When the move went through and the upload
/// did not, the item has a new place on the server and in our map, but the system still has the old one:
/// `movedButFailed` is called with the moved item (the extension signals the working set, so the system
/// learns the new location) before the error is returned (review finding 64).
///
/// `staged` is the copy the upload takes: ModifySteps owns it from the call, and removes it when the upload
/// never starts (the move failed, or there is no upload); once the upload starts the engine owns it
/// (review finding 70).
public enum ModifySteps {
    public static func run(current: ProviderItem,
                           move: (() async throws -> ProviderItem)?,
                           upload: (() async throws -> ProviderItem)?,
                           staged: String? = nil,
                           movedButFailed: (ProviderItem) async -> Void) async throws -> ProviderItem {
        var uploadStarted = false
        defer { if !uploadStarted, let staged { try? FileManager.default.removeItem(atPath: staged) } }
        var item = current
        var moved = false
        if let move { item = try await move(); moved = true }
        if let upload {
            uploadStarted = true
            do { item = try await upload() } catch {
                if moved { await movedButFailed(item) }
                throw error
            }
        }
        return item
    }
}

/// Seafile web URLs for "Open in browser" and the Needs-a-look list.
public enum WebLinks {
    public static func url(server: URL, item: ProviderItem, libraryName: String) -> URL? {
        guard let repo = item.repo else { return nil }
        return url(server: server, repo: repo, libraryName: libraryName, path: item.path, kind: item.kind)
    }

    public static func url(server: URL, repo: RepoID, libraryName: String, path itemPath: String, kind: ProviderItem.Kind) -> URL? {
        var base = server.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        let path = itemPath.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#"])) ?? String($0) }
        let lib = libraryName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#"])) ?? libraryName
        switch kind {
        case .library: return URL(string: "\(base)/library/\(repo.value)/\(lib)/")
        case .folder: return URL(string: "\(base)/library/\(repo.value)/\(lib)/\(path.joined(separator: "/"))")
        case .file: return URL(string: "\(base)/lib/\(repo.value)/file/\(path.joined(separator: "/"))")
        }
    }
}

/// "Open in Seafile (Browser)" from the Finder actions extension (finding 88): the web link for an item,
/// from the extension's database opened read-only (the actions process never creates, migrates or writes
/// it). Each way it can fail has a name that is safe to log publicly.
public enum ActionLink {
    /// `dbError`: the database opened but a query failed (finding 94: `try?` read that as notFound);
    /// `systemID`: the sheet was handed the system's id and could not map it to ours.
    public enum Failure: String, Error, Sendable { case noItem, noAccount, noState, notFound, noURL, dbError, systemID }

    /// The SQLite result code of the last `dbError`, for the public log (`code`).
    public static func webURL(server: URL?, stateDB: String, id: ItemID?, dbCode: inout Int32?) -> Result<URL, Failure> {
        guard let id else { return .failure(.noItem) }
        if case .system = ActionIdentifier.classify(id.raw) { return .failure(.systemID) }
        return webURL(server: server, stateDB: stateDB, id: id, code: &dbCode)
    }

    public static func webURL(server: URL?, stateDB: String, id: ItemID?) -> Result<URL, Failure> {
        var code: Int32?
        return webURL(server: server, stateDB: stateDB, id: id, dbCode: &code)
    }

    /// Resolves a File Provider item id to its Seafile `(repo, path, name, isDirectory)` from `state.db`.
    public static func resolveTarget(stateDB: String, id: ItemID?) -> Result<(repo: RepoID, path: String, name: String, isDirectory: Bool), Failure> {
        guard let id else { return .failure(.noItem) }
        if case .system = ActionIdentifier.classify(id.raw) { return .failure(.systemID) }
        if let repo = id.libraryRepo {
            let db = try? SQLiteDB(path: stateDB, readOnly: true)
            let libName = (try? db?.query("SELECT name FROM libraries WHERE repo=?", [.text(repo.value)]).first?[0].text) ?? nil ?? repo.value
            return .success((repo, "/", libName, true))
        }
        let db: SQLiteDB
        do { db = try SQLiteDB(path: stateDB, readOnly: true) } catch { return .failure(.noState) }
        let rows: [SQLiteDB.Row]
        do { rows = try db.query("SELECT repo,path,mode FROM items WHERE id=?", [.text(id.raw)]) } catch { return .failure(.dbError) }
        guard let r = rows.first, let repo = r[0].text.flatMap(RepoID.init), let path = r[1].text else {
            return .failure(.notFound)
        }
        let mode = r[2].int ?? 0
        let isDir = (mode & 0o170000) == 0o040000
        let name = path == "/" ? repo.value : (path as NSString).lastPathComponent
        return .success((repo, path, name, isDir))
    }

    static func webURL(server: URL?, stateDB: String, id: ItemID, code: inout Int32?) -> Result<URL, Failure> {
        guard let server else { return .failure(.noAccount) }
        let db: SQLiteDB
        do { db = try SQLiteDB(path: stateDB, readOnly: true) } catch {
            // a library needs no database: its id holds the library (the name is cosmetic in the link)
            if let repo = id.libraryRepo, let u = WebLinks.url(server: server, repo: repo, libraryName: "", path: "/", kind: .library) { return .success(u) }
            return .failure(.noState)
        }
        func libraryName(_ repo: RepoID) -> String {
            (try? db.query("SELECT name FROM libraries WHERE repo=?", [.text(repo.value)]).first?[0].text) ?? nil ?? ""
        }
        let repo: RepoID, path: String, kind: ProviderItem.Kind
        if let r = id.libraryRepo {
            repo = r; path = "/"; kind = .library
        } else {
            let rows: [SQLiteDB.Row]
            do { rows = try db.query("SELECT repo,path,mode FROM items WHERE id=?", [.text(id.raw)]) } catch {
                code = db.lastErrorCode
                return .failure(.dbError)
            }
            guard let row = rows.first, let r = row[0].text.flatMap(RepoID.init), let p = row[1].text else { return .failure(.notFound) }
            repo = r; path = p
            kind = ((row[2].int ?? 0) & 0o170000) == 0o040000 ? .folder : .file
        }
        guard let u = WebLinks.url(server: server, repo: repo, libraryName: libraryName(repo), path: path, kind: kind) else { return .failure(.noURL) }
        return .success(u)
    }
}

/// Which files the server can make thumbnails for (Seafile: images; video and PDF need server extras).
public enum ThumbnailPolicy {
    /// Thumbnail requests in flight at once per domain (review findings 35, 44).
    public static let maxInFlight = 6
    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif"]
    /// Seafile makes video thumbnails when its video thumbnail option is on; a server without it answers
    /// with an error once per file, which the engine remembers (review finding 44).
    public static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    public static func worthAsking(_ item: ProviderItem, maxBytes: Int64 = 200 << 20) -> Bool {
        guard item.kind == .file, item.size > 0 else { return false }
        let ext = (item.filename as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return true } // the server reads only the start of a video
        return item.size <= maxBytes && imageExtensions.contains(ext)
    }
    /// The system's requested size read as points on a 2x display (review finding 44): asking for exactly
    /// the requested number gave half-resolution thumbnails on Retina screens. VERIFY-ON-MAC (handoff
    /// VERIFY 22): if Finder already asks in pixels, set this to 1.
    public static let requestScale: Double = 2
    /// Seafile serves square thumbnails in a few sizes; ask for the next one up.
    public static func serverSize(for points: Double, scale: Double = requestScale) -> Int {
        let want = Int((points * scale).rounded(.up))
        return [48, 96, 128, 192, 256, 512, 1024].first { $0 >= want } ?? 1024
    }
}

/// Names Seafile or macOS won't accept, and files nobody wants uploaded.
public enum NameRules {
    public static let junk: Set<String> = [".DS_Store", ".localized", "Icon\r", ".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100"]
    public static func isJunk(_ name: String) -> Bool { junk.contains(name) || name.hasPrefix("._") || name.hasPrefix(".~lock.") }
    public static let junkRenameRefusal = "Names like .DS_Store stay on this Mac, so an item on the server can't be given one."
    /// nil if fine, otherwise why not.
    public static func problem(_ name: String) -> String? {
        if name.isEmpty || name == "." || name == ".." { return "empty or reserved name" }
        if name.contains("/") { return "contains /" }
        if name.utf8.count > 255 { return "longer than 255 bytes" }
        if name.contains("\0") { return "contains a NUL" }
        return nil
    }

    /// Upstream Seahub refuses folder names and renames with characters in U+1F300...U+1FAD6 (most emoji:
    /// its tables are utf8mb3; uploads are not checked); the fork accepts them once server-info lists
    /// non-bmp-names (finding 245).
    public static func emojiRefusedUpstream(_ name: String) -> Bool {
        name.unicodeScalars.contains { (0x1F300...0x1FAD6).contains($0.value) }
    }
    /// Names a case-insensitive library holds as one: NFC of the case-folded name, as the fork compares
    /// them (full Unicode folding, no Turkish tailoring; the server stays the judge). Cherokee letters
    /// are left as they are: the fork's three folds (glib, x/text, Seahub) keep U+13A0... and U+AB70...
    /// apart, where Foundation would fold them together (the fork's case_fold_vectors.json).
    public static func caseKey(_ name: String) -> String {
        let s = nfc(name)
        guard s.unicodeScalars.contains(where: isCherokee) else { return nfc(s.folding(options: [.caseInsensitive], locale: nil)) }
        var out = "", run = "", runIsCherokee = false
        func flush() { out += runIsCherokee ? run : run.folding(options: [.caseInsensitive], locale: nil); run = "" }
        for u in s.unicodeScalars {
            if isCherokee(u) != runIsCherokee, !run.isEmpty { flush() }
            runIsCherokee = isCherokee(u); run.unicodeScalars.append(u)
        }
        flush()
        return nfc(out)
    }
    static func isCherokee(_ u: Unicode.Scalar) -> Bool { (0x13A0...0x13FD).contains(u.value) || (0xAB70...0xABBF).contains(u.value) }
    public static let emojiRefusal = "This server doesn't accept emoji in names yet. Rename it without them."

    /// Checks for a name the server sent (a dirent or library name), stricter than for our own names:
    /// control characters and bidirectional overrides are refused too, so a name cannot break paths,
    /// truncate keys or pass itself off as another name in Finder ("invoice\u{202E}fdp.app").
    /// nil if fine, otherwise why not (review finding 20).
    public static func serverProblem(_ name: String) -> String? {
        if let p = problem(name) { return p }
        for u in name.unicodeScalars {
            if u.value < 0x20 || (0x7F...0x9F).contains(u.value) { return "contains a control character" }
            if (0x202A...0x202E).contains(u.value) || (0x2066...0x2069).contains(u.value) { return "contains a bidirectional override" }
        }
        return nil
    }

    /// A library's name as a top-level folder name: never empty, "." or "..", no "/", no control
    /// characters or bidirectional overrides (they become U+FFFD).
    public static func libraryFilename(_ name: String, id: String) -> String {
        var out = String.UnicodeScalarView()
        for u in name.unicodeScalars {
            if u == "/" { out.append(":") }
            else if u.value < 0x20 || (0x7F...0x9F).contains(u.value) || (0x202A...0x202E).contains(u.value)
                        || (0x2066...0x2069).contains(u.value) { out.append("\u{FFFD}") }
            else { out.append(u) }
        }
        var s = String(out)
        if s.isEmpty || s == "." || s == ".." { s = "Library " + String(id.prefix(8)) }
        while s.utf8.count > 255 { s.removeLast() }
        return s
    }

    /// Top-level folder names for the libraries shown, unique the way Finder compares names (case and
    /// Unicode form ignored). Two libraries with the same name (two of one name on a trial Mac,
    /// 2026-12-20) made the system fail to create the second (EEXIST), so it never appeared. Libraries
    /// sharing a name are ordered by id: the first keeps the name, the others get " (<first 4 of the id>)",
    /// so each name stays the same from one listing to the next.
    public static func libraryFilenames(_ libs: [(name: String, id: String)]) -> [String: String] {
        func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        var out: [String: String] = [:]
        let groups = Dictionary(grouping: libs) { key(libraryFilename($0.name, id: $0.id)) }
        for (_, group) in groups {
            for (i, l) in group.sorted(by: { $0.id < $1.id }).enumerated() {
                let base = libraryFilename(l.name, id: l.id)
                out[l.id] = i == 0 ? base : base + " (" + String(l.id.prefix(4)) + ")"
            }
        }
        return out
    }
}

/// What identifier the Finder action sheet was handed (finding 94). In a replicated domain the
/// FileProviderUI extension receives the system's own ids ("__fp/fs/docID(<n>)", Apple Developer Forums
/// thread 798024: the only id Finder has), not the ones our enumeration produced ("i:…", "lib:…"). The
/// sheet maps those back through the system (getUserVisibleURL, then identifierForUserVisibleFile).
public enum ActionIdentifier {
    public enum Form: Equatable, Sendable {
        case ours(ItemID)            // "i:…", "lib:…"
        case root                    // the domain's root
        case system(docID: String?)  // "__fp/…" (the document id when it has one)
        case unknown
    }

    public static func classify(_ raw: String) -> Form {
        if raw == ItemID.root.raw || raw == "NSFileProviderRootContainerItemIdentifier" { return .root }
        if raw.hasPrefix("i:") || raw.hasPrefix("lib:") { return .ours(ItemID(raw: raw)) }
        if raw.hasPrefix("__fp/") {
            // "__fp/fs/docID(6595461)"
            if let open = raw.range(of: "docID("), let close = raw[open.upperBound...].firstIndex(of: ")") {
                let n = String(raw[open.upperBound..<close])
                return .system(docID: n.allSatisfy(\.isNumber) && !n.isEmpty ? n : nil)
            }
            return .system(docID: nil)
        }
        return .unknown
    }

    /// Public in logs: the length, the first 4 characters, whether it has a "x:" prefix, and the form.
    /// Never the whole value (ours carry no names, but the system's may change).
    public static func shape(_ raw: String) -> String {
        let form: String
        switch classify(raw) {
        case .ours: form = "ours"
        case .root: form = "root"
        case .system(let d): form = d == nil ? "system" : "system-docID"
        case .unknown: form = "unknown"
        }
        let colon = raw.prefix(5).contains(":")
        return "len \(raw.count), starts '\(raw.prefix(4))', prefix \(colon ? "yes" : "no"), \(form)"
    }
}

/// Why a write keeps failing, as a category that can be shown and logged in the clear (finding 201).
/// Never the file name or the server's message.
public enum WriteFailure: String, Sendable, Codable, CaseIterable {
    case quota, readOnly, badName, tooLarge, unreachable, serverError, refused, nameCollision, other

    public static func of(_ error: any Error) -> WriteFailure {
        if case SeafileError.nameCollision = error { return .nameCollision }
        if case SeafileError.server(let status, let body) = error {
            if status == 443 || body.localizedCaseInsensitiveContains("quota") { return .quota }
            if status == 413 || body.localizedCaseInsensitiveContains("too large") { return .tooLarge }
            if status == 400, body.localizedCaseInsensitiveContains("name") { return .badName }
            if (500..<600).contains(status) { return .serverError }
            if (400..<500).contains(status) { return .refused }
        }
        switch ProviderErrors.classify(error) {
        case .insufficientQuota: return .quota
        case .readOnly: return .readOnly
        case .serverUnreachable, .paused: return .unreachable
        case .notAllowed, .filenameCollision, .serverVersionConflict, .directoryNotEmpty: return .refused
        default: return .other
        }
    }

    /// The Needs a look row's sentence for a write Seafile stopped trying: why, and what to do.
    public var failedSentence: String {
        switch self {
        case .quota: "Your storage on the server is full. Free up space there, then choose Try Again."
        case .readOnly: "This library is shared with you read-only, so the change can't be uploaded."
        case .badName: "The server doesn't accept this name. Rename the file, then choose Try Again."
        case .tooLarge: "The file is larger than the server accepts."
        case .unreachable: "The server couldn't be reached. Choose Try Again when it's back."
        case .serverError: "The server had a problem saving it. Choose Try Again."
        case .nameCollision: "This library treats capital and small letters as the same, and another item here has this name. Rename it, then choose Try Again."
        case .refused: "The server refused the change. Choose Try Again, or Don't Upload to keep it only on this Mac."
        case .other: "Seafile stopped trying after several attempts. Choose Try Again."
        }
    }

    /// Whether trying again by itself can help: false for ones the person has to act on first.
    public var retryHelps: Bool { ![.quota, .readOnly, .badName, .tooLarge, .nameCollision].contains(self) }
}
