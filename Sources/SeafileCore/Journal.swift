import Foundation

/// One write, recorded before it is sent (ARCHITECTURE.md, D3). After a crash, a dropped connection or a killed
/// extension, `OperationExecutor.recover` asks the server what actually happened; nothing is retried blind.
public struct JournalEntry: Sendable, Equatable {
    public enum Kind: String, Sendable { case createFile, createDirectory, modify, move, delete }
    public enum State: String, Sendable, CaseIterable { case pending, sent, done, conflict, failed, cancelled }

    public var opID: String
    public var kind: Kind
    public var itemID: ItemID
    public var repo: RepoID
    public var path: String
    public var targetPath: String?       // move/rename destination
    public var baseFileID: ObjectID?     // the version the person edited (modify, delete)
    public var stagedFile: String?       // our own copy of the content, kept until done
    public var expectedFileID: ObjectID? // what the server will call our content (ContentHasher)
    public var state: State
    public var attempts: Int
    public var created: Date
    public var updated: Date
    public var lastError: String?
    public var resultFileID: ObjectID?
    public var resultName: String?
    public var isDirectory: Bool { kind == .createDirectory || (kind != .createFile && kind != .modify && stagedFile == nil && baseFileID == nil) }

    public init(kind: Kind, itemID: ItemID, repo: RepoID, path: String, targetPath: String? = nil, baseFileID: ObjectID? = nil,
                stagedFile: String? = nil, expectedFileID: ObjectID? = nil, now: Date = Date()) {
        opID = UUID().uuidString.lowercased(); self.kind = kind; self.itemID = itemID; self.repo = repo; self.path = nfc(path)
        self.targetPath = targetPath.map(nfc); self.baseFileID = baseFileID; self.stagedFile = stagedFile
        self.expectedFileID = expectedFileID; state = .pending; attempts = 0; created = now; updated = now
    }

    var row: [SQLiteDB.Value] {
        func t(_ s: String?) -> SQLiteDB.Value { s.map { .text($0) } ?? .null }
        return [.text(opID), .text(kind.rawValue), .text(itemID.raw), .text(repo.value), .text(path), t(targetPath), t(baseFileID?.hex),
                t(stagedFile), t(expectedFileID?.hex), .text(state.rawValue), .int(Int64(attempts)), .double(created.timeIntervalSinceReferenceDate),
                .double(updated.timeIntervalSinceReferenceDate), t(lastError), t(resultFileID?.hex), t(resultName)]
    }

    init?(row r: SQLiteDB.Row) {
        guard r.count >= 16, let kind = r[1].text.flatMap(Kind.init), let repo = r[3].text.flatMap(RepoID.init),
              let state = r[9].text.flatMap(State.init) else { return nil }
        opID = r[0].text!; self.kind = kind; itemID = ItemID(raw: r[2].text!); self.repo = repo; path = r[4].text!
        targetPath = r[5].text; baseFileID = r[6].text.flatMap(ObjectID.init); stagedFile = r[7].text
        expectedFileID = r[8].text.flatMap(ObjectID.init); self.state = state; attempts = Int(r[10].int ?? 0)
        created = Date(timeIntervalSinceReferenceDate: r[11].doubleValue); updated = Date(timeIntervalSinceReferenceDate: r[12].doubleValue)
        lastError = r[13].text; resultFileID = r[14].text.flatMap(ObjectID.init); resultName = r[15].text
    }
}

/// What a write ended as.
public enum WriteOutcome: Sendable, Equatable {
    /// Done; `path` is where the item is now (differs from the request when the server kept both).
    case done(path: String, entry: Dirent?)
    /// The server's copy moved on: ours was kept as `copyPath`, the original name holds the server's version.
    case keptBoth(serverEntry: Dirent?, copyPath: String, copyEntry: Dirent?)
    /// A delete was refused because the server's copy changed since the person last saw it (nothing deleted).
    case deleteRefused(serverEntry: Dirent?)
}

/// Executes journal entries against the server and decides recovery. Stateless; the SyncEngine owns the
/// journal rows and the identity map.
public struct OperationExecutor: Sendable {
    public let client: SeafileClient
    public var namer: ConflictNamer
    /// Files above this go block by block (dedup, resumable without re-sending); smaller ones in one POST.
    public var blockUploadThreshold: Int64 = 32 << 20
    /// Set once the server runs the expected_file_id fileserver extension.
    public var serverEnforcesPrecondition = false

    public init(client: SeafileClient, namer: ConflictNamer) { self.client = client; self.namer = namer }

    static func split(_ path: String) -> (dir: String, name: String) {
        let i = path.lastIndex(of: "/")!
        let d = String(path[..<i])
        return (d.isEmpty ? "/" : d, String(path[path.index(after: i)...]))
    }

    func source(_ e: JournalEntry) throws -> any UploadSource {
        guard let f = e.stagedFile else { throw SeafileError.corrupt("no staged content for \(e.opID)") }
        return try FileSource(url: URL(fileURLWithPath: f))
    }

    public func execute(_ e: JournalEntry, mtime: Date? = nil) async throws -> WriteOutcome {
        let (dir, name) = Self.split(e.path)
        switch e.kind {
        case .createFile:
            let src = try source(e)
            var opts = UploadOptions(); opts.mtime = mtime
            let r = src.size > blockUploadThreshold
                ? try await client.uploadByBlocks(e.repo, parentDir: dir, name: name, source: src, mtime: mtime)
                : try await client.upload(e.repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist, options: opts)
            let finalPath = (dir == "/" ? "" : dir) + "/" + r.name
            let entry = try await client.dirent(e.repo, path: finalPath)
            if r.keptBoth { return .keptBoth(serverEntry: try await client.dirent(e.repo, path: e.path), copyPath: finalPath, copyEntry: entry) }
            return .done(path: finalPath, entry: entry)

        case .createDirectory:
            if let d = try await client.dirent(e.repo, path: e.path) {
                if d.isDirectory { return .done(path: e.path, entry: d) } // already there: merge into it
                // a file holds the name: make ours alongside with a keep-both name
                let copy = (dir == "/" ? "" : dir) + "/" + namer.copyName(for: name)
                try await client.makeDirectory(e.repo, path: copy)
                return .keptBoth(serverEntry: d, copyPath: copy, copyEntry: try await client.dirent(e.repo, path: copy))
            }
            try await client.makeDirectory(e.repo, path: e.path)
            return .done(path: e.path, entry: try await client.dirent(e.repo, path: e.path))

        case .modify:
            guard let base = e.baseFileID else { throw SeafileError.corrupt("modify without a base version") }
            let src = try source(e)
            var opts = UploadOptions(); opts.mtime = mtime; opts.serverEnforcesPrecondition = serverEnforcesPrecondition
            do {
                _ = try await client.upload(e.repo, parentDir: dir, name: name, source: src, precondition: .expectFileID(base), options: opts)
                return .done(path: e.path, entry: try await client.dirent(e.repo, path: e.path))
            } catch SeafileError.conflict {
                // Someone else saved first (web, another Mac). Keep both: theirs keeps the name, ours is a copy.
                let server = try await client.dirent(e.repo, path: e.path)
                let copyName = try await freeName(e.repo, dir: dir, for: name)
                let r = try await client.upload(e.repo, parentDir: dir, name: copyName, source: src, precondition: .mustNotExist, options: opts)
                let copyPath = (dir == "/" ? "" : dir) + "/" + r.name
                return .keptBoth(serverEntry: server, copyPath: copyPath, copyEntry: try await client.dirent(e.repo, path: copyPath))
            }

        case .move:
            guard let target = e.targetPath else { throw SeafileError.corrupt("move without a target") }
            let (tdir, tname) = Self.split(target)
            let current = try await client.dirent(e.repo, path: e.path)
            guard let current else { throw SeafileError.notFound }
            if try await client.dirent(e.repo, path: target) != nil { throw SeafileError.conflict(serverFileID: nil) } // never replace
            var at = e.path
            if tdir != dir {
                if tname != name {
                    // rename first under a temporary unique name if the target name is taken in the source folder
                    try await client.move(e.repo, path: e.path, toRepo: e.repo, toDir: tdir)
                    at = (tdir == "/" ? "" : tdir) + "/" + name
                } else {
                    try await client.move(e.repo, path: e.path, toRepo: e.repo, toDir: tdir)
                    at = target
                }
            }
            if tname != name { try await client.rename(e.repo, path: at, to: tname, isDirectory: current.isDirectory) }
            return .done(path: target, entry: try await client.dirent(e.repo, path: target))

        case .delete:
            guard let current = try await client.dirent(e.repo, path: e.path) else { return .done(path: e.path, entry: nil) }
            if !current.isDirectory, let base = e.baseFileID, current.id != base {
                return .deleteRefused(serverEntry: current) // changed elsewhere since the person last saw it
            }
            try await client.delete(e.repo, path: e.path, isDirectory: current.isDirectory)
            return .done(path: e.path, entry: nil)
        }
    }

    func freeName(_ repo: RepoID, dir: String, for name: String) async throws -> String {
        var taken = Set<String>()
        for _ in 0..<3 {
            let n = namer.copyName(for: name, taken: { taken.contains($0) })
            if try await client.dirent(repo, path: (dir == "/" ? "" : dir) + "/" + n) == nil { return n }
            taken.insert(n)
        }
        return namer.copyName(for: name, taken: { taken.contains($0) })
    }

    public enum Recovery: Sendable, Equatable {
        case alreadyDone(WriteOutcome)
        case retry
        case abandon(String) // the world moved on (e.g. source gone): record and let the change feed report it
    }

    /// Decides, by asking the server, whether an interrupted write happened.
    public func recover(_ e: JournalEntry) async throws -> Recovery {
        switch e.kind {
        case .createFile:
            let (dir, name) = Self.split(e.path)
            if let d = try await client.dirent(e.repo, path: e.path), let exp = e.expectedFileID, d.id == exp {
                return .alreadyDone(.done(path: e.path, entry: d))
            }
            if let exp = e.expectedFileID, let n = try await client.findName(e.repo, dir: dir, fileID: exp, like: name) {
                let p = (dir == "/" ? "" : dir) + "/" + n
                return .alreadyDone(.keptBoth(serverEntry: try await client.dirent(e.repo, path: e.path), copyPath: p,
                                              copyEntry: try await client.dirent(e.repo, path: p)))
            }
            return .retry
        case .createDirectory:
            if let d = try await client.dirent(e.repo, path: e.path), d.isDirectory { return .alreadyDone(.done(path: e.path, entry: d)) }
            return .retry
        case .modify:
            let d = try await client.dirent(e.repo, path: e.path)
            if let d, let exp = e.expectedFileID, d.id == exp { return .alreadyDone(.done(path: e.path, entry: d)) }
            if d == nil { return .retry } // deleted on the server meanwhile: re-run creates nothing; execute() treats as conflict
            return .retry                 // base or someone else's version: execute() checks and keeps both if needed
        case .move:
            guard let t = e.targetPath else { return .abandon("no target") }
            let src = try await client.dirent(e.repo, path: e.path), dst = try await client.dirent(e.repo, path: t)
            if src == nil, let dst { return .alreadyDone(.done(path: t, entry: dst)) }
            if src != nil { return .retry }
            return .abandon("neither source nor target exists")
        case .delete:
            return try await client.dirent(e.repo, path: e.path) == nil ? .alreadyDone(.done(path: e.path, entry: nil)) : .retry
        }
    }
}
