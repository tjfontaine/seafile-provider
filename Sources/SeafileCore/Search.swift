import Foundation

/// A file or folder hit from `GET api/v2.1/repos/<repo>/search/` (`seahub/api2/endpoints/search_file.py`).
public struct LibrarySearchResult: Sendable, Equatable, Identifiable {
    public var id: String { "\(repoID.value):\(path)" }
    public var repoID: RepoID
    public var repoName: String
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date?

    public init(
        repoID: RepoID,
        repoName: String,
        path: String,
        isDirectory: Bool,
        size: Int64 = 0,
        modified: Date? = nil
    ) {
        self.repoID = repoID
        self.repoName = repoName
        self.path = path
        self.isDirectory = isDirectory
        self.size = max(0, size)
        self.modified = modified
    }

    public var name: String {
        let trimmed = path == "/" ? repoName : (path as NSString).lastPathComponent
        return trimmed.isEmpty ? path : trimmed
    }

    public var parentDisplayPath: String {
        let dir = (path as NSString).deletingLastPathComponent
        if dir.isEmpty || dir == "/" { return repoName }
        return "\(repoName) · \(dir)"
    }

    static func parse(_ o: [String: Any], repoID: RepoID, repoName: String) -> LibrarySearchResult? {
        guard let path = o["path"] as? String, !path.isEmpty else { return nil }
        let isDir = (o["type"] as? String) == "folder" || (o["is_dir"] as? Bool) == true
        let size = (o["size"] as? NSNumber)?.int64Value ?? 0
        let mod = (o["mtime"] as? String).flatMap(ISO8601DateFormatter.seafileParse)
        return LibrarySearchResult(repoID: repoID, repoName: repoName, path: path, isDirectory: isDir, size: size, modified: mod)
    }
}

extension SeafileClient {
    /// Searches files and folders inside a library (`GET api/v2.1/search-file/?repo_id=...&q=...`).
    /// Returns an empty list if search isn't enabled on this server (HTTP 404).
    public func searchFiles(in library: Library, query: String) async throws -> [LibrarySearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        do {
            let r = try await send(
                "api/v2.1/search-file/",
                query: [.init(name: "repo_id", value: library.id.value), .init(name: "q", value: trimmed)]
            )
            let o = try json(r) as? [String: Any]
            return (o?["data"] as? [[String: Any]] ?? []).compactMap {
                LibrarySearchResult.parse($0, repoID: library.id, repoName: library.name)
            }
        } catch SeafileError.notFound {
            return []
        }
    }
}
