import Foundation

/// One recent change event from the server's activity feed (`GET api/v2.1/activities/`).
public struct ServerActivityEvent: Sendable, Equatable, Identifiable {
    public var id: String { "\(commitID):\(opType):\(path)" }
    public var opType: String
    public var repoID: String
    public var repoName: String
    public var objType: String
    public var commitID: String
    public var path: String
    public var name: String
    public var authorName: String
    public var authorEmail: String
    public var time: Date?

    public init(
        opType: String,
        repoID: String,
        repoName: String,
        objType: String = "file",
        commitID: String,
        path: String,
        name: String,
        authorName: String = "",
        authorEmail: String = "",
        time: Date? = nil
    ) {
        self.opType = opType
        self.repoID = repoID
        self.repoName = repoName
        self.objType = objType
        self.commitID = commitID
        self.path = path
        self.name = name
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.time = time
    }

    public var displayTitle: String {
        if !name.isEmpty { return name }
        if !repoName.isEmpty { return repoName }
        return "Library change"
    }

    public var displayAction: String {
        switch opType {
        case "create": "Added"
        case "edit": "Edited"
        case "delete": "Deleted"
        case "rename": "Renamed"
        case "move": "Moved"
        case "restore": "Restored"
        case "clean-up-trash": "Cleared trash"
        default: opType.capitalized
        }
    }

    public var displayAuthor: String {
        let n = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let e = authorEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return e.isEmpty ? "Someone" : e
    }

    public var symbolName: String {
        switch opType {
        case "create": "plus.circle.fill"
        case "edit": "pencil.circle.fill"
        case "delete", "clean-up-trash": "trash.circle.fill"
        case "rename", "move": "arrow.right.circle.fill"
        case "restore": "arrow.uturn.backward.circle.fill"
        default: "clock.arrow.circlepath"
        }
    }

    static func parse(_ o: [String: Any]) -> ServerActivityEvent? {
        guard let opType = o["op_type"] as? String, !opType.isEmpty,
              let commitID = o["commit_id"] as? String else {
            return nil
        }
        let repoID = o["repo_id"] as? String ?? ""
        let repoName = o["repo_name"] as? String ?? ""
        let objType = o["obj_type"] as? String ?? "file"
        let path = o["path"] as? String ?? "/"
        let name = o["name"] as? String ?? (path == "/" ? "" : (path as NSString).lastPathComponent)
        let authorName = o["author_name"] as? String ?? ""
        let authorEmail = o["author_email"] as? String ?? ""
        let time = (o["time"] as? String).flatMap(ISO8601DateFormatter.seafileParse)
        return ServerActivityEvent(
            opType: opType,
            repoID: repoID,
            repoName: repoName,
            objType: objType,
            commitID: commitID,
            path: path,
            name: name,
            authorName: authorName,
            authorEmail: authorEmail,
            time: time
        )
    }
}

extension SeafileClient {
    /// Recent user activity events (`GET api/v2.1/activities/`).
    /// Returns an empty list if the server has events disabled (HTTP 404).
    public func serverActivities(page: Int = 1, perPage: Int = 25) async throws -> [ServerActivityEvent] {
        do {
            let r = try await send(
                "api/v2.1/activities/",
                query: [.init(name: "page", value: String(max(1, page))), .init(name: "per_page", value: String(max(1, perPage)))]
            )
            let o = try json(r) as? [String: Any]
            return (o?["events"] as? [[String: Any]] ?? []).compactMap(ServerActivityEvent.parse)
        } catch SeafileError.notFound {
            return []
        }
    }
}
