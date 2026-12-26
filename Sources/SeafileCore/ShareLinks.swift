import Foundation

/// Permissions on a Seafile share link (`api/v2.1/share-links/`).
public struct ShareLinkPermissions: Codable, Sendable, Equatable {
    public var canEdit: Bool
    public var canDownload: Bool
    public var canUpload: Bool

    public init(canEdit: Bool = false, canDownload: Bool = true, canUpload: Bool = false) {
        self.canEdit = canEdit
        self.canDownload = canDownload
        self.canUpload = canUpload
    }

    enum CodingKeys: String, CodingKey {
        case canEdit = "can_edit"
        case canDownload = "can_download"
        case canUpload = "can_upload"
    }

    var dictionary: [String: Bool] {
        ["can_edit": canEdit, "can_download": canDownload, "can_upload": canUpload]
    }
}

/// A Seafile share link returned by `api/v2.1/share-links/`.
public struct ShareLinkInfo: Sendable, Equatable, Identifiable {
    public var id: String { token }
    public var token: String
    public var link: URL
    public var downloadLink: URL?
    public var repoID: RepoID
    public var path: String
    public var isDirectory: Bool
    public var expireDate: Date?
    public var password: String?
    public var permissions: ShareLinkPermissions

    public init(
        token: String,
        link: URL,
        downloadLink: URL? = nil,
        repoID: RepoID,
        path: String,
        isDirectory: Bool = false,
        expireDate: Date? = nil,
        password: String? = nil,
        permissions: ShareLinkPermissions = .init()
    ) {
        self.token = token
        self.link = link
        self.downloadLink = downloadLink
        self.repoID = repoID
        self.path = path
        self.isDirectory = isDirectory
        self.expireDate = expireDate
        self.password = password
        self.permissions = permissions
    }

    static func parse(_ o: [String: Any]) -> ShareLinkInfo? {
        guard let token = o["token"] as? String, !token.isEmpty,
              let linkStr = o["link"] as? String, let link = URL(string: linkStr),
              let repoStr = o["repo_id"] as? String, let repoID = RepoID(repoStr) else {
            return nil
        }
        let dl = (o["download_link"] as? String).flatMap(URL.init)
        let path = o["path"] as? String ?? "/"
        let isDir = (o["is_dir"] as? Bool) ?? false
        let expire: Date? = (o["expire_date"] as? String).flatMap { s in
            guard !s.isEmpty else { return nil }
            return ISO8601DateFormatter.seafileParse(s)
        }
        let rawPwd = o["password"] as? String
        let pwd = (rawPwd?.isEmpty == false) ? rawPwd : nil
        let permsDict = o["permissions"] as? [String: Any]
        let perms = ShareLinkPermissions(
            canEdit: (permsDict?["can_edit"] as? Bool) ?? false,
            canDownload: (permsDict?["can_download"] as? Bool) ?? true,
            canUpload: (permsDict?["can_upload"] as? Bool) ?? false
        )
        return ShareLinkInfo(
            token: token,
            link: link,
            downloadLink: dl,
            repoID: repoID,
            path: path,
            isDirectory: isDir,
            expireDate: expire,
            password: pwd,
            permissions: perms
        )
    }
}

/// Permission level when sharing a library or folder with another Seafile user.
public enum SharePermission: String, Sendable, Equatable, CaseIterable {
    case readOnly = "r"
    case readWrite = "rw"

    public var displayName: String {
        switch self {
        case .readOnly: "Read-Only"
        case .readWrite: "Read-Write"
        }
    }
}

/// Options for creating a share link (`POST api/v2.1/share-links/`).
public struct ShareLinkOptions: Sendable, Equatable {
    public var password: String?
    public var expireDays: Int?
    public var permissions: ShareLinkPermissions

    public init(password: String? = nil, expireDays: Int? = nil, permissions: ShareLinkPermissions = .init()) {
        self.password = password
        self.expireDays = expireDays
        self.permissions = permissions
    }
}

extension SeafileClient {
    /// Lists share links for an item (`GET api/v2.1/share-links/?repo_id=...&path=...`).
    public func listShareLinks(repo: RepoID, path: String) async throws -> [ShareLinkInfo] {
        let r = try await send(
            "api/v2.1/share-links/",
            query: [.init(name: "repo_id", value: repo.value), .init(name: "path", value: path)]
        )
        let list = try json(r) as? [[String: Any]] ?? []
        return list.compactMap(ShareLinkInfo.parse)
    }

    /// Creates a share link (`POST api/v2.1/share-links/`).
    public func createShareLink(repo: RepoID, path: String, options: ShareLinkOptions = .init()) async throws -> ShareLinkInfo {
        var payload: [String: Any] = [
            "repo_id": repo.value,
            "path": path,
            "permissions": options.permissions.dictionary,
        ]
        if let pwd = options.password?.trimmingCharacters(in: .whitespacesAndNewlines), !pwd.isEmpty {
            payload["password"] = pwd
        }
        if let days = options.expireDays, days > 0 {
            payload["expire_days"] = days
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try await send(
            "api/v2.1/share-links/",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body,
            idempotent: false
        )
        guard let o = try json(r) as? [String: Any], let info = ShareLinkInfo.parse(o) else {
            throw SeafileError.corrupt("share link response missing token or link")
        }
        return info
    }

    /// Deletes a share link (`DELETE api/v2.1/share-links/<token>/`).
    public func deleteShareLink(token: String) async throws {
        guard !token.isEmpty, token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw SeafileError.corrupt("invalid share link token")
        }
        _ = try await send("api/v2.1/share-links/\(token)/", method: "DELETE")
    }

    /// Shares an owned library (`path == "/"`) or folder with another Seafile user via
    /// `PUT api2/repos/<id>/dir/shared_items/?p=<path>`.
    public func shareWithUser(
        repo: RepoID,
        path: String = "/",
        email: String,
        permission: SharePermission
    ) async throws {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("@") else {
            throw SeafileError.corrupt("invalid recipient email")
        }
        let normalizedPath = path.isEmpty ? "/" : (path.hasPrefix("/") ? path : "/" + path)
        _ = try await send(
            "api2/repos/\(repo.value)/dir/shared_items/",
            method: "PUT",
            query: [.init(name: "p", value: normalizedPath)],
            headers: Self.formHeaders,
            body: form([
                ("share_type", "user"),
                ("username", trimmed),
                ("permission", permission.rawValue),
            ]),
            idempotent: false
        )
    }

    /// Removes a user share on an owned library or folder via
    /// `DELETE api2/repos/<id>/dir/shared_items/?p=<path>&share_type=user&username=<email>`.
    public func unshareWithUser(
        repo: RepoID,
        path: String = "/",
        email: String
    ) async throws {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("@") else {
            throw SeafileError.corrupt("invalid recipient email")
        }
        let normalizedPath = path.isEmpty ? "/" : (path.hasPrefix("/") ? path : "/" + path)
        _ = try await send(
            "api2/repos/\(repo.value)/dir/shared_items/",
            method: "DELETE",
            query: [
                .init(name: "p", value: normalizedPath),
                .init(name: "share_type", value: "user"),
                .init(name: "username", value: trimmed),
            ]
        )
    }
}

extension ISO8601DateFormatter {
    private static let parseWithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let parsePlain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    /// Allocation-free, `Sendable` ISO-8601 parser accepting both fractional and whole seconds.
    static func seafileParse(_ string: String) -> Date? {
        (try? parseWithFractional.parse(string)) ?? (try? parsePlain.parse(string))
    }

    /// Allocation-free, `Sendable` ISO-8601 formatter matching `ISO8601DateFormatter().string(from:)`.
    static func seafileFormat(_ date: Date) -> String {
        parsePlain.format(date)
    }
}
