import Foundation
import Synchronization
import Testing
@testable import SeafileCore

@Suite struct SessionDisconnectTests {
    @Test(arguments: ["accepted", "notSent", "wrongID", "overshoot", "badCommit", "cancelled", "stalled", "lostCommit", "badSize"])
    func interruption(_ mode: String) async throws {
        let chunk = 1 << 20, size = chunk + 1
        let puts = Mutex(0), commits = Mutex(0), saved = Mutex<String?>(nil)
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            let ok = FileChecksumTests.ok
            switch r.url.lastPathComponent {
            case "server-info": return ok(["features": ["file-sha256-v1", "upload-sessions"]])
            case "file": return HTTPResponse(status: 404)
            case "upload-link": return ok("https://seafile.example.org/seafhttp/upload-api/tok")
            case "commit":
                let n = commits.withLock { $0 += 1; return $0 }
                if mode == "badCommit" { return ok([:]) }
                if mode == "lostCommit" && n == 1 { throw URLError(.networkConnectionLost) }
                return ok(["id": FileChecksumTests.fid])
            case "tok":
                var offset = 0, id = "bound", length = size
                if r.method == "PUT" {
                    let n = puts.withLock { $0 += 1; return $0 }
                    if mode == "cancelled" { throw URLError(.cancelled) }
                    if mode == "stalled" || (n == 1 && !["lostCommit", "badCommit"].contains(mode)) {
                        throw URLError(.networkConnectionLost)
                    }
                    offset = Int(r.headers["Upload-Offset"]!)! + r.body!.count
                } else if r.method == "GET" {
                    offset = ["stalled", "notSent"].contains(mode) ? 0 : chunk
                    if mode == "wrongID" { id = "different" }
                    if mode == "overshoot" { offset = size }
                    if mode == "badSize" { length += 1 }
                    if mode == "lostCommit" { offset = size }
                }
                return ok(["session_id": id, "size": length, "offset": offset])
            default: throw Down()
            }
        }
        let c = FileChecksumTests.client(t)
        _ = try await c.serverInfo()
        var options = UploadOptions(); options.chunkSize = chunk
        options.session = SessionResume(sessionID: nil) { id in saved.withLock { $0 = id } }
        let succeeds = ["accepted", "notSent", "lostCommit"].contains(mode)
        do {
            let result = try await c.upload(repo, parentDir: "/", name: "file", source: DataSource(Data(count: size)),
                                            precondition: .mustNotExist, options: options)
            #expect(succeeds)
            #expect(result.fileID.hex == FileChecksumTests.fid)
        } catch {
            #expect(!succeeds, "unexpected error: \(error)")
        }
        #expect(saved.withLock { $0 } == (succeeds ? nil : "bound"))
        let writes = t.requests.filter { $0.method == "PUT" }
        #expect(writes.count <= 3)
        #expect(t.requests.filter { $0.method == "POST" && $0.url.lastPathComponent == "tok" }.count == 1)
        if mode == "accepted" || mode == "notSent" {
            let offsets = writes.compactMap { $0.headers["Upload-Offset"] }
            #expect(offsets == (mode == "accepted" ? ["0", String(chunk)] : ["0", "0", String(chunk)]))
        }
        if mode == "cancelled" { #expect(writes.count == 1) }
        if mode == "lostCommit" { #expect(commits.withLock { $0 } == 2) }
        if !succeeds && mode != "badCommit" { #expect(commits.withLock { $0 } == 0) }
    }
}
