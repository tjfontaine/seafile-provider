import Foundation
import Synchronization
import Testing
@testable import SeafileCore

@Suite(.enabled(if: Scratch.enabled && Scratch.env["SEAFILE_TEST_PROVIDER"] == "1"))
struct ProviderStackTests {
    @Test func lostSessionReplies() async throws {
        try await ReviewScratchTests.withEngine("lost-replies") { env in
            let c = env.client, id = env.repo
            let info = try await c.serverInfo()
            try #require(info.supportsUploadSessions && info.supportsFileSHA256)
            let chunk = 1 << 20
            let data = Data(repeating: 19, count: chunk + 37)
            let offsets = Mutex<[String]>([]), commits = Mutex(0)
            let base = try await c.headCommitID(id)
            env.hooks.set(after: { r, response in
                guard r.url.path.contains("/upload-session/"), (200..<300).contains(response.status) else { return }
                if r.method == "PUT" {
                    let first = offsets.withLock { a in a.append(r.headers["Upload-Offset"] ?? ""); return a.count == 1 }
                    if first { throw URLError(.networkConnectionLost) }
                } else if r.url.lastPathComponent == "commit" {
                    let first = commits.withLock { n in n += 1; return n == 1 }
                    if first { throw URLError(.timedOut) }
                }
            })
            var options = UploadOptions(); options.chunkSize = chunk
            options.session = SessionResume(sessionID: nil) { _ in }
            _ = try await c.upload(id, parentDir: "/", name: "resume.bin", source: DataSource(data),
                                   precondition: .mustNotExist, options: options)
            env.hooks.clear()
            #expect(offsets.withLock { $0 } == ["0", String(chunk)])
            #expect(commits.withLock { $0 } == 2)
            #expect(try await ReviewScratchTests.content(env, "/resume.bin") == data)
            let head = try await c.headCommitID(id)
            let reply = try await c.send("seafhttp/repo/\(id.value)/provider-journal/", query: [
                .init(name: "known", value: base.hex), .init(name: "head", value: head.hex)], auth: .sync(id))
            #expect(try ChangeFeed.parseHistory(reply.body, repo: id, head: head, known: base, limit: 64)?.count == 2)
        }
    }

    @Test func integrityAndJournal() async throws {
        try await ReviewScratchTests.withEngine("provider") { env in
            let c = env.client, id = env.repo
            let info = try await c.serverInfo()
            try #require(info.supportsFileSHA256 && info.features.contains("provider-journal-v1"))
            let base = try await c.headCommitID(id)
            let link = try await c.link("upload", id, "/")
            let (badBody, type) = Multipart.encode(fields: [("parent_dir", "/")], fileName: "bad", content: Data("wrong".utf8))
            let refusal = try await env.hooks.send(HTTPRequest(method: "POST", url: link,
                headers: ["Content-Type": type, "X-Seafile-Content-SHA256": FileChecksumTests.abc], body: badBody))
            #expect(refusal.status == 422)
            #expect(try await c.headCommitID(id) == base)
            let file = try await c.upload(id, parentDir: "/", name: "probe", source: DataSource(Data("abc".utf8)), precondition: .mustNotExist)
            let hashes = try await c.fileSHA256(id, expected: ["/probe": file.fileID, "/absent": file.fileID])
            #expect(hashes.count == 1)
            #expect(hashes["/probe"]?.sha256 == FileChecksumTests.abc)
            _ = try await c.upload(id, parentDir: "/", name: "probe", source: DataSource(Data("xyz".utf8)), precondition: .expectFileID(file.fileID))
            #expect(try await c.fileSHA256(id, expected: ["/probe": file.fileID]).isEmpty)
            let head = try await c.headCommitID(id)
            let r = try await c.send("seafhttp/repo/\(id.value)/provider-journal/", query: [
                .init(name: "known", value: base.hex), .init(name: "head", value: head.hex)], auth: .sync(id))
            let chain = try ChangeFeed.parseHistory(r.body, repo: id, head: head, known: base, limit: 64)
            #expect(chain?.count == 3)
            let feed = ChangeFeed(client: c, repo: id, source: RemoteDirectorySource(client: c, repo: id))
            #expect(try await feed.changes(since: base, to: head).count == 2)
        }
    }
}
