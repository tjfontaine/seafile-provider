import Foundation

/// One historical version of a file (`GET api/v2.1/repos/<repo>/file/history/`).
public struct FileRevision: Sendable, Equatable, Identifiable {
    public var id: String { commitID }
    public var commitID: String
    public var revFileID: ObjectID
    public var date: Date?
    public var size: Int64
    public var creatorName: String
    public var creatorEmail: String
    public var summary: String

    public init(
        commitID: String,
        revFileID: ObjectID,
        date: Date? = nil,
        size: Int64 = 0,
        creatorName: String = "",
        creatorEmail: String = "",
        summary: String = ""
    ) {
        self.commitID = commitID
        self.revFileID = revFileID
        self.date = date
        self.size = max(0, size)
        self.creatorName = creatorName
        self.creatorEmail = creatorEmail
        self.summary = summary
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    public var displayAuthor: String {
        let name = creatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let email = creatorEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return email.isEmpty ? "Unknown" : email
    }

    static func parse(_ o: [String: Any]) -> FileRevision? {
        guard let commitID = o["commit_id"] as? String, !commitID.isEmpty,
              let revStr = o["rev_file_id"] as? String, let revID = ObjectID(revStr) else {
            return nil
        }
        let date = (o["ctime"] as? String).flatMap(ISO8601DateFormatter.seafileParse)
        let size = (o["size"] as? NSNumber)?.int64Value ?? 0
        let creatorName = o["creator_name"] as? String ?? ""
        let creatorEmail = o["creator_email"] as? String ?? ""
        let desc = (o["description"] as? String) ?? (o["op_type"] as? String) ?? ""
        return FileRevision(
            commitID: commitID,
            revFileID: revID,
            date: date,
            size: size,
            creatorName: creatorName,
            creatorEmail: creatorEmail,
            summary: desc
        )
    }
}

extension SeafileClient {
    /// Rich revision history for a file, newest first (`GET api/v2.1/repos/<repo>/file/history/`).
    public func fileRevisions(_ repo: RepoID, path: String, limit: Int = 20) async throws -> [FileRevision] {
        let r = try await send(
            "api/v2.1/repos/\(repo.value)/file/history/",
            query: [.init(name: "path", value: path), .init(name: "limit", value: String(limit))]
        )
        let o = try json(r) as? [String: Any]
        return (o?["data"] as? [[String: Any]] ?? []).compactMap(FileRevision.parse)
    }

    /// Reverts a file on the server to an earlier commit (`POST api/v2.1/repos/<repo>/file/?p=...`).
    public func revertFile(_ repo: RepoID, path: String, commitID: String) async throws {
        guard !commitID.isEmpty else { throw SeafileError.corrupt("empty commit_id") }
        let body = FormEncoding.body([("operation", "revert"), ("commit_id", commitID)])
        _ = try await send(
            "api/v2.1/repos/\(repo.value)/file/",
            method: "POST",
            query: [.init(name: "p", value: path)],
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: body,
            idempotent: false
        )
    }
}
