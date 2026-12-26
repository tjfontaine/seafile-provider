import Foundation
import Testing
@testable import SeafileCore

private struct StubTransport: HTTPTransport {
    let handler: @Sendable (HTTPRequest) throws -> HTTPResponse
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try handler(request)
    }
}

private func makeClient(handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse) -> SeafileClient {
    let t = StubTransport { req in
        if req.url.path.contains("api2/ping") {
            return HTTPResponse(status: 200, body: Data(#""pong""#.utf8))
        }
        return try handler(req)
    }
    let home = URL(string: "https://files.example.org")!
    return SeafileClient(
        endpoints: EndpointSelector(candidates: [home], transport: t),
        transport: t,
        accountToken: "test-token",
        retry: .none
    )
}

@Suite("Productivity APIs")
struct ProductivityAPITests {
    static let repoID = RepoID("6f1c2d3e-0000-4000-8000-000000000001")!

    @Test func createListAndDeleteShareLink() async throws {
        let client = makeClient { req in
            if req.method == "POST", req.url.path.contains("api/v2.1/share-links") {
                let json = """
                {
                  "token": "abc123_XYZ",
                  "link": "https://files.example.org/f/abc123_XYZ/",
                  "download_link": "https://files.example.org/f/abc123_XYZ/?dl=1",
                  "repo_id": "\(Self.repoID.value)",
                  "path": "/Docs/Spec.pdf",
                  "is_dir": false,
                  "expire_date": "2027-01-01T00:00:00+00:00",
                  "password": "secret",
                  "permissions": {"can_edit": false, "can_download": true, "can_upload": false}
                }
                """
                return HTTPResponse(status: 200, body: Data(json.utf8))
            }
            if req.method == "GET", req.url.path.contains("api/v2.1/share-links") {
                let json = """
                [{
                  "token": "abc123_XYZ",
                  "link": "https://files.example.org/f/abc123_XYZ/",
                  "repo_id": "\(Self.repoID.value)",
                  "path": "/Docs/Spec.pdf",
                  "is_dir": false,
                  "permissions": {"can_edit": false, "can_download": true, "can_upload": false}
                }]
                """
                return HTTPResponse(status: 200, body: Data(json.utf8))
            }
            if req.method == "DELETE", req.url.path.contains("api/v2.1/share-links/abc123_XYZ") {
                return HTTPResponse(status: 200, body: Data(#"{"success":true}"#.utf8))
            }
            return HTTPResponse(status: 404)
        }

        let created = try await client.createShareLink(
            repo: Self.repoID,
            path: "/Docs/Spec.pdf",
            options: ShareLinkOptions(password: "secret", expireDays: 7)
        )
        #expect(created.token == "abc123_XYZ")
        #expect(created.password == "secret")
        #expect(created.expireDate != nil)
        #expect(created.permissions.canDownload)

        let listed = try await client.listShareLinks(repo: Self.repoID, path: "/Docs/Spec.pdf")
        #expect(listed.count == 1)
        #expect(listed[0].token == "abc123_XYZ")

        try await client.deleteShareLink(token: created.token)
    }

    @Test func shareAndUnshareWithUser() async throws {
        let client = makeClient { req in
            if req.method == "PUT", req.url.path.contains("api2/repos/\(Self.repoID.value)/dir/shared_items") {
                let query = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(query.first(where: { $0.name == "p" })?.value == "/Docs")
                let body = String(decoding: req.body ?? Data(), as: UTF8.self)
                #expect(body.contains("share_type=user"))
                #expect(body.contains("username=alice%40example.org"))
                #expect(body.contains("permission=rw"))
                return HTTPResponse(status: 200, body: Data(#"{"success":true}"#.utf8))
            }
            if req.method == "DELETE", req.url.path.contains("api2/repos/\(Self.repoID.value)/dir/shared_items") {
                let query = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(query.first(where: { $0.name == "p" })?.value == "/")
                #expect(query.first(where: { $0.name == "share_type" })?.value == "user")
                #expect(query.first(where: { $0.name == "username" })?.value == "alice@example.org")
                return HTTPResponse(status: 200, body: Data(#"{"success":true}"#.utf8))
            }
            return HTTPResponse(status: 404)
        }

        try await client.shareWithUser(repo: Self.repoID, path: "Docs", email: " alice@example.org ", permission: .readWrite)
        try await client.unshareWithUser(repo: Self.repoID, path: "/", email: "alice@example.org")
        #expect(SharePermission.readOnly.rawValue == "r")
        #expect(SharePermission.readWrite.rawValue == "rw")
        #expect(SharePermission.readOnly.displayName == "Read-Only")
        #expect(SharePermission.readWrite.displayName == "Read-Write")

        await #expect(throws: SeafileError.self) {
            try await client.shareWithUser(repo: Self.repoID, path: "/", email: "not-an-email", permission: .readOnly)
        }
    }

    @Test func fileRevisionsAndRevert() async throws {
        let revHex = String(repeating: "a", count: 40)
        let client = makeClient { req in
            if req.method == "GET", req.url.path.contains("/file/history") {
                let json = """
                {
                  "data": [{
                    "commit_id": "commit-42",
                    "rev_file_id": "\(revHex)",
                    "ctime": "2026-12-20T12:00:00+00:00",
                    "size": 2048,
                    "creator_name": "Pat",
                    "creator_email": "pat@example.org",
                    "description": "Modified"
                  }]
                }
                """
                return HTTPResponse(status: 200, body: Data(json.utf8))
            }
            if req.method == "POST", req.url.path.contains("/api/v2.1/repos/") {
                let body = String(decoding: req.body ?? Data(), as: UTF8.self)
                #expect(body.contains("operation=revert"))
                #expect(body.contains("commit_id=commit-42"))
                return HTTPResponse(status: 200, body: Data(#"{"success":true}"#.utf8))
            }
            return HTTPResponse(status: 404)
        }

        let revs = try await client.fileRevisions(Self.repoID, path: "/Notes.md")
        #expect(revs.count == 1)
        #expect(revs[0].commitID == "commit-42")
        #expect(revs[0].displayAuthor == "Pat")
        #expect(revs[0].size == 2048)

        try await client.revertFile(Self.repoID, path: "/Notes.md", commitID: "commit-42")
    }

    @Test func serverActivitiesHandlesEventsAnd404() async throws {
        let client = makeClient { req in
            let json = """
            {
              "events": [{
                "op_type": "edit",
                "repo_id": "\(Self.repoID.value)",
                "repo_name": "My Library",
                "obj_type": "file",
                "commit_id": "c1",
                "path": "/Docs/Plan.md",
                "name": "Plan.md",
                "author_name": "Alex",
                "author_email": "alex@example.org",
                "time": "2026-12-20T18:00:00+00:00"
              }]
            }
            """
            return HTTPResponse(status: 200, body: Data(json.utf8))
        }
        let events = try await client.serverActivities()
        #expect(events.count == 1)
        #expect(events[0].displayAction == "Edited")
        #expect(events[0].displayTitle == "Plan.md")
        #expect(events[0].displayAuthor == "Alex")

        let disabled = makeClient { _ in HTTPResponse(status: 404) }
        #expect(try await disabled.serverActivities().isEmpty)
    }

    @Test func twoFactorRequiredAndOTPCompletion() async throws {
        let client = makeClient { req in
            if req.headers["X-Seafile-OTP"] == "123456" {
                #expect(req.headers["X-SEAFILE-2FA-TRUST-DEVICE"] == "1")
                return HTTPResponse(
                    status: 200,
                    headers: ["X-SEAFILE-S2FA": "remember-key"],
                    body: Data(#"{"token":"tok-after-otp"}"#.utf8)
                )
            }
            return HTTPResponse(status: 400, headers: ["X-Seafile-OTP": "required"])
        }

        await #expect(throws: SeafileError.twoFactorRequired) {
            _ = try await client.signIn(username: "pat@example.org", password: "pw")
        }
        let res = try await client.signInWithOTP(
            username: "pat@example.org",
            password: "pw",
            otpCode: "123456",
            trustDevice: true
        )
        #expect(res.token == "tok-after-otp")
        #expect(res.s2faToken == "remember-key")
    }

    @Test func searchFilesParsesFoldersAndFiles() async throws {
        let lib = Library(id: Self.repoID, name: "Docs", type: "repo", permission: "rw")
        let client = makeClient { _ in
            let json = """
            {
              "data": [
                {"path": "/Archive", "size": 0, "mtime": "2026-12-19T10:00:00+00:00", "type": "folder"},
                {"path": "/Archive/Budget.numbers", "size": 4096, "mtime": "2026-12-20T10:00:00+00:00", "type": "file"}
              ]
            }
            """
            return HTTPResponse(status: 200, body: Data(json.utf8))
        }
        let hits = try await client.searchFiles(in: lib, query: "Budget")
        #expect(hits.count == 2)
        #expect(hits[0].isDirectory)
        #expect(hits[1].name == "Budget.numbers")
        #expect(hits[1].parentDisplayPath == "Docs · /Archive")
    }
}
