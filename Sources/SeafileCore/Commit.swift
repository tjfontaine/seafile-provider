import Foundation

/// A Seafile commit: a snapshot of a library, pointing at its root directory object.
public struct Commit: Hashable, Sendable {
    public var id: ObjectID
    public var repoID: RepoID
    public var rootID: ObjectID
    public var parentID: ObjectID?
    public var secondParentID: ObjectID?
    public var creatorName: String
    public var description: String
    public var ctime: Int64
    public var repoName: String
    public var version: Int
    public var encrypted: Bool
    public var deviceName: String?

    public static func parse(_ data: Data) throws -> Commit {
        // Commits are plain JSON on the wire; some stores keep them zlib-compressed.
        let json = (try? Zlib.inflate(data, limit: 1 << 20)) ?? data
        guard let o = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw FSObjectError.badJSON("commit is not a JSON object")
        }
        func oid(_ k: String) -> ObjectID? { (o[k] as? String).flatMap(ObjectID.init) }
        guard let id = oid("commit_id"), let root = oid("root_id"),
              let repo = (o["repo_id"] as? String).flatMap(RepoID.init) else {
            throw FSObjectError.badJSON("commit lacks commit_id, root_id or repo_id")
        }
        // "encrypted" is the string "true"/"false" from current servers, a bool or number from older ones.
        let enc: Bool
        switch o["encrypted"] {
        case let s as String: enc = s.lowercased() == "true" || s == "1"
        case let n as NSNumber: enc = n.boolValue
        default: enc = false
        }
        return Commit(id: id, repoID: repo, rootID: root, parentID: oid("parent_id"), secondParentID: oid("second_parent_id"),
                      creatorName: o["creator_name"] as? String ?? "", description: o["description"] as? String ?? "",
                      ctime: (o["ctime"] as? NSNumber)?.int64Value ?? 0, repoName: o["repo_name"] as? String ?? "",
                      version: (o["version"] as? NSNumber)?.intValue ?? 0, encrypted: enc,
                      deviceName: o["device_name"] as? String)
    }
}

/// The body of `POST /seafhttp/repo/<id>/pack-fs/`: repeated (40-byte id, 4-byte big-endian length, raw object).
/// The server stops after ~a few MB, so callers ask again for the ids not returned.
public enum PackFS {
    /// Walks the answer in place (no copy of the whole pack into an array first, review finding 59): each
    /// object is one slice copied out.
    public static func parse(_ data: Data) throws -> [(ObjectID, Data)] {
        var out: [(ObjectID, Data)] = []
        var i = data.startIndex
        while i < data.endIndex {
            guard data.endIndex - i >= 44 else { throw FSObjectError.badJSON("truncated pack") }
            guard let id = ObjectID(String(decoding: data[i ..< i + 40], as: UTF8.self)) else { throw FSObjectError.badJSON("bad id in pack") }
            let n = data[i + 40 ..< i + 44].reduce(0) { $0 << 8 | Int($1) }
            i += 44
            guard data.endIndex - i >= n else { throw FSObjectError.badJSON("truncated pack") }
            out.append((id, Data(data[i ..< i + n])))
            i += n
        }
        return out
    }
}
