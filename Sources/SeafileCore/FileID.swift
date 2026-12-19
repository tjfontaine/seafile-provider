import Foundation

// Stable server file ids (finding 186, ADR-001 "Server file ids"). A server that runs the house fork
// of Seahub and seafevents lists "file-id" in server-info and gives every file and folder an id that
// stays the same across renames, moves and edits, plus a per-library log of id-level changes. Stock
// servers have neither, and nothing here is called for them.

/// A server-side file or folder id: 32 lowercase hex characters (dashes are accepted and dropped).
/// Only meaningful together with its library. Never made up by the client.
public struct ServerFileID: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    public init?(_ s: String) {
        let t = s.replacingOccurrences(of: "-", with: "").lowercased()
        guard t.utf8.count == 32, t.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        raw = t
    }
    public var description: String { raw }
}

extension ServerInfo {
    /// The fork's stable ids, version 1 of the contract. Anything else (no feature, another version) is
    /// treated as a stock server.
    public var supportsFileID: Bool { features.contains("file-id") && fileIDVersion == 1 }
}

/// One folder entry from the web listing, with the server's id when it has one (nil: a stock server,
/// or the fork has not caught up yet; list again later, never invent one).
public struct ListedEntry: Sendable, Equatable {
    public var dirent: Dirent
    public var serverID: ServerFileID?
}

/// One entry of a library's id-level change log.
public struct FileIDChange: Sendable, Equatable {
    public enum Op: String, Sendable { case add, modify, move, delete, reset }
    public var seq: Int64
    public var commitID: ObjectID?
    public var op: Op
    public var uuid: ServerFileID?
    public var isDirectory: Bool
    /// add, modify, move: the path after the step. delete: the path before it.
    public var path: String?
    /// move: the path before the step.
    public var oldPath: String?
    /// delete: a stale id replaced by the item that arrived at the path (drop the id, not the item).
    public var superseded: Bool
    public var objectID: ObjectID?
    public var size: Int64?
    public var mtime: Int64?

    public init(seq: Int64, commitID: ObjectID?, op: Op, uuid: ServerFileID?, isDirectory: Bool, path: String?,
                oldPath: String? = nil, superseded: Bool = false, objectID: ObjectID? = nil, size: Int64? = nil, mtime: Int64? = nil) {
        self.seq = seq; self.commitID = commitID; self.op = op; self.uuid = uuid; self.isDirectory = isDirectory
        self.path = path; self.oldPath = oldPath; self.superseded = superseded; self.objectID = objectID; self.size = size; self.mtime = mtime
    }

    /// Parses one change. An op this client does not know (a newer server), or an entry it cannot read,
    /// becomes a reset: list again rather than guess.
    static func parse(_ d: [String: Any]) -> FileIDChange {
        let seq = (d["seq"] as? NSNumber)?.int64Value ?? 0
        let commit = (d["commit_id"] as? String).flatMap(ObjectID.init)
        guard let opText = d["op"] as? String, let op = Op(rawValue: opText) else {
            return FileIDChange(seq: seq, commitID: commit, op: .reset, uuid: nil, isDirectory: false, path: nil)
        }
        let path = d["path"] as? String, old = d["old_path"] as? String
        switch op {
        case .add, .modify, .delete: if path == nil { return FileIDChange(seq: seq, commitID: commit, op: .reset, uuid: nil, isDirectory: false, path: nil) }
        case .move: if path == nil || old == nil { return FileIDChange(seq: seq, commitID: commit, op: .reset, uuid: nil, isDirectory: false, path: nil) }
        case .reset: break
        }
        return FileIDChange(seq: seq, commitID: commit, op: op, uuid: (d["uuid"] as? String).flatMap(ServerFileID.init),
                            isDirectory: (d["is_dir"] as? Bool) ?? ((d["is_dir"] as? NSNumber)?.boolValue ?? false),
                            path: path, oldPath: old, superseded: (d["superseded"] as? Bool) ?? false,
                            objectID: (d["obj_id"] as? String).flatMap(ObjectID.init),
                            size: (d["size"] as? NSNumber)?.int64Value, mtime: (d["mtime"] as? NSNumber)?.int64Value)
    }
}

/// One page of the change log.
public struct FileIDChangePage: Sendable, Equatable {
    /// Pass back as `since` for the next page (the server sends a number; kept as text).
    public var cursor: String
    public var hasMore: Bool
    public var caughtUp: Bool
    /// The cursor is older than what the server keeps: list again and restart from `cursor`.
    public var resetRequired: Bool
    public var processedCommitID: ObjectID?
    public var headCommitID: ObjectID?
    public var changes: [FileIDChange]

    static func parse(_ o: [String: Any], since: String?) -> FileIDChangePage {
        var cursor: String
        if let n = o["cursor"] as? NSNumber { cursor = n.stringValue }
        else if let s = o["cursor"] as? String { cursor = s }
        else { cursor = since ?? "0" } // an empty log (no change yet) has no largest id
        if cursor.isEmpty { cursor = "0" }
        return FileIDChangePage(cursor: cursor, hasMore: (o["has_more"] as? Bool) ?? false, caughtUp: (o["caught_up"] as? Bool) ?? false,
                                resetRequired: (o["reset_required"] as? Bool) ?? false,
                                processedCommitID: (o["processed_commit_id"] as? String).flatMap(ObjectID.init),
                                headCommitID: (o["head_commit_id"] as? String).flatMap(ObjectID.init),
                                changes: (o["changes"] as? [[String: Any]] ?? []).map(FileIDChange.parse))
    }
}

/// Where an id is now (`GET api/v2.1/file-ids/<uuid>/`).
public enum FileIDLocation: Sendable, Equatable {
    case live(repo: RepoID, path: String, isDirectory: Bool)
    /// Deleted (it may come back with the same id if restored).
    case deleted
    /// Unknown to the server, or not visible to this account.
    case unknown
}

extension SeafileClient {
    /// One folder's entries with their server ids (nil on a stock server, or while the fork lags).
    public func listEntries(_ repo: RepoID, path: String) async throws -> [ListedEntry] {
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/dir/", query: [.init(name: "p", value: path)])) as? [String: Any]
        return (o?["dirent_list"] as? [[String: Any]] ?? []).compactMap { d in
            Self.webDirent(d).map { ListedEntry(dirent: $0, serverID: Self.serverID(d)) }
        }
    }

    static func serverID(_ d: [String: Any]) -> ServerFileID? {
        ((d["file_uuid"] as? String) ?? (d["dir_uuid"] as? String)).flatMap(ServerFileID.init)
    }

    /// One page of a library's id-level change log after `since`; without `since`, only the current
    /// cursor. Throws notFound when the library is gone or the server has the feature off.
    public func fileIDChanges(_ repo: RepoID, since: String?, limit: Int = 500) async throws -> FileIDChangePage {
        var q: [URLQueryItem] = [.init(name: "limit", value: String(min(max(limit, 1), 1000)))]
        if let since { q.insert(.init(name: "since", value: since), at: 0) }
        let o = try json(try await send("api/v2.1/repos/\(repo.value)/file-ids/changes/", query: q)) as? [String: Any] ?? [:]
        return FileIDChangePage.parse(o, since: since)
    }

    /// Where a server id is now. `repo` is the library the client knows the item in (a hint for
    /// libraries shared as a sub-folder).
    public func resolveFileID(_ id: ServerFileID, repo: RepoID?) async throws -> FileIDLocation {
        let q = repo.map { [URLQueryItem(name: "repo_id", value: $0.value)] } ?? []
        let r: HTTPResponse
        do { r = try await send("api/v2.1/file-ids/\(id.raw)/", query: q) }
        catch SeafileError.notFound { return .unknown }
        catch SeafileError.server(status: 410, _) { return .deleted }
        let o = try json(r) as? [String: Any] ?? [:]
        if (o["deleted"] as? Bool) == true { return .deleted }
        guard let rid = (o["repo_id"] as? String).flatMap(RepoID.init), let p = o["path"] as? String else {
            throw SeafileError.corrupt("file id answer without a library or path")
        }
        return .live(repo: rid, path: p, isDirectory: (o["is_dir"] as? Bool) ?? false)
    }
}
