import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Second-round review findings (187+, docs: seafile-provider-review2).
@Suite struct Review2Tests {
    func client(_ t: FakeTransport) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "acct", retry: fast)
    }

    /// How Django reads a query string or form body (application/x-www-form-urlencoded).
    static func djangoDecode(_ q: String) -> [(String, String)] {
        q.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "<bad>"
            }
            return (kv[0], kv.count > 1 ? kv[1] : "")
        }
    }

    static let nasty = ["/a+b&c=d#e%f;g.txt", "/C++/x y.txt", "/Caf\u{e9} \u{1F600}?.txt", "/50%+off/", "/plain/path-1_2.~"]

    // 187: "+" (and the rest) reach the server as the path we meant, in queries and in form bodies.
    @Test func f187_queriesAndFormsDecodeToTheSamePath() async throws {
        for p in Self.nasty {
            var c = URLComponents(string: "https://seafile.example.org/x")!
            c.percentEncodedQueryItems = FormEncoding.items([URLQueryItem(name: "p", value: p)])
            #expect(Self.djangoDecode(c.percentEncodedQuery!).first?.1 == p, "query \(p)")
            let body = String(decoding: FormEncoding.body([("p", p), ("operation", "rename")]), as: UTF8.self)
            #expect(Self.djangoDecode(body).map(\.1) == [p, "rename"], "form \(p)")
        }
        // through the client: every request a delete, rename, listing or mkdir sends
        let t = FakeTransport { r in
            pong(r) ?? HTTPResponse(status: 200, body: Data(#"{"dirent_list":[],"success":true}"#.utf8))
        }
        let c = client(t)
        for p in Self.nasty {
            try await c.delete(repo, path: p, isDirectory: false)
            try await c.rename(repo, path: p, to: "n+1.txt", isDirectory: false)
            _ = try await c.listDirectory(repo, path: p)
            try await c.makeDirectory(repo, path: p)
        }
        let sent = t.requests.filter { !$0.url.rawPath.hasSuffix("/api2/ping/") }
        #expect(!sent.isEmpty)
        var seen = Set<String>()
        for r in sent {
            let q = URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
            for (k, v) in Self.djangoDecode(q) where k == "p" { seen.insert(v) }
            #expect(!q.contains("+"), "a bare + in \(q)")
            if let b = r.body, r.headers["Content-Type"] == "application/x-www-form-urlencoded" {
                for (k, v) in Self.djangoDecode(String(decoding: b, as: UTF8.self)) where k == "newname" { #expect(v == "n+1.txt") }
            }
        }
        #expect(seen == Set(Self.nasty))
        // the web link to a folder's trash, too
        let u = try #require(WebLinks.trashURL(server: home, repo: repo, path: "/C++/x"))
        #expect(Self.djangoDecode(URLComponents(url: u, resolvingAgainstBaseURL: false)!.percentEncodedQuery!).first?.1 == "/C++/x")
    }

    // 188: a create never asks the server where an earlier partial upload stopped, and never sends a
    // chunk that continues one.
    @Test func f188_createNeverResumesTheServersPartialUpload() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            let path = r.url.rawPath
            if path.hasSuffix("/file/") { return HTTPResponse(status: 404) }
            if path.hasSuffix("/upload-link/") { return HTTPResponse(status: 200, body: Data(#""https://seafile.example.org/seafhttp/upload-api/u1""#.utf8)) }
            if path.hasSuffix("/file-uploaded-bytes/") { return HTTPResponse(status: 200, body: Data(#"{"uploadedBytes":6291456}"#.utf8)) }
            throw Down() // the block path is not scripted here; the scratch test runs it for real
        }
        var opts = UploadOptions(); opts.chunkSize = 4 << 20
        _ = try? await client(t).upload(repo, parentDir: "/", name: "big.bin", source: DataSource(Data(count: 20 << 20)), precondition: .mustNotExist, options: opts)
        #expect(!t.requests.contains { $0.url.rawPath.hasSuffix("/file-uploaded-bytes/") })
        #expect(!t.requests.contains { ($0.headers["Content-Range"] ?? "bytes 0-").hasPrefix("bytes 0-") == false })
    }
}

/// 188 against the scratch server: someone else's interrupted upload of the same name is left alone.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Review2ScratchTests {
    @Test func f188_anotherClientsPartialUploadIsNotSpliced() async throws {
        let c = try await Scratch.client()
        let repo = try await c.createLibrary(name: "r2-188-\(UInt32.random(in: 0...UInt32.max))")
        do {
            // another client sends the first 6 MiB of a different file under the same name, then stops
            let theirs = pseudoRandom(6 << 20, seed: 11)
            let url = try await c.link("upload", repo, "/")
            let (body, ct) = Multipart.encode(fields: [("parent_dir", "/"), ("replace", "0")], fileName: "clip.mov", content: theirs)
            let r = try await c.transport.send(HTTPRequest(method: "POST", url: url, headers: ["Content-Type": ct, "Content-Range": "bytes 0-\((6 << 20) - 1)/\(20 << 20)",
                                                                                         "Content-Disposition": "attachment; filename=\"clip.mov\""], body: body, timeout: 120))
            #expect((200..<300).contains(r.status))
            #expect(try await c.uploadedBytes(repo, parentDir: "/", name: "clip.mov") == 6 << 20)
            // our create of a 20 MiB file under that name
            let ours = pseudoRandom(20 << 20, seed: 12)
            var opts = UploadOptions(); opts.chunkSize = 6 << 20
            let up = try await c.upload(repo, parentDir: "/", name: "clip.mov", source: DataSource(ours), precondition: .mustNotExist, options: opts)
            let want = try ContentHasher().hash(DataSource(ours)).fileID
            #expect(up.size == Int64(ours.count) && up.fileID == want)
            let (_, files, _) = try await c.tree(repo)
            let f = try #require(files["/" + up.name])
            let reader = BlockReader(client: c, repo: repo, maxInFlight: 4)
            let layout = try await reader.layout(file: f.id)
            let got = try await reader.read(layout, range: 0..<Int64(ours.count))
            #expect(got == ours)
        } catch {
            try? await c.deleteLibrary(repo)
            throw error
        }
        try await c.deleteLibrary(repo)
    }

    // 243 (found during 186): a file whose name is outside the Basic Multilingual Plane can be edited.
    @Test func f243_emojiNamedFileCanBeEdited() async throws {
        try await EngineScratchTests.withEngine("r2-243") { env in
            let name = "\u{1F600} notes.txt"
            let made = try await env.engine.create(in: env.lib, name: name, isDirectory: false,
                                                   stagedFile: try EngineScratchTests.stage(env, Data("one\n".utf8)), mtime: nil)
            let v2 = Data("two, longer\n".utf8)
            let edited = try await env.engine.modifyContents(made.id, baseContentVersion: made.contentVersion,
                                                             stagedFile: try EngineScratchTests.stage(env, v2), mtime: nil)
            #expect(edited.id == made.id && edited.contentVersion != made.contentVersion)
            let back = try await EngineScratchTests.fetch(env, made.id)
            #expect(back == v2)
            let id = try await env.client.fileID(env.repo, path: "/" + name)
            #expect(id != nil)
        }
    }
}
