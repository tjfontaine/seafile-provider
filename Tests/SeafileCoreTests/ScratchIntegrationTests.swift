import Foundation
import Testing
import Synchronization
@testable import SeafileCore

/// End-to-end against the scratch Seafile (scratch/scratch.sh up; eval "$(scratch/scratch.sh env)").
/// Skipped without SEAFILE_TEST_URL. Refuses anything but a 127.0.0.1 URL: never a server with real data.
enum Scratch {
    static let env = ProcessInfo.processInfo.environment
    static var enabled: Bool { env["SEAFILE_TEST_URL"].map(isLocal) == true }

    /// The host itself must be 127.0.0.1 (parsed, not a string prefix: "http://127.0.0.1:80@other.example"
    /// starts the same way), with no user info and an explicit port.
    static func isLocal(_ s: String) -> Bool {
        guard let c = URLComponents(string: s) else { return false }
        return c.scheme == "http" && c.host == "127.0.0.1" && c.user == nil && c.password == nil && c.port != nil
    }

    static func client() async throws -> SeafileClient {
        let url = URL(string: env["SEAFILE_TEST_URL"]!)!
        let t = URLSessionTransport()
        // a dead first candidate proves endpoint fallback on every run
        let sel = EndpointSelector(candidates: [URL(string: "http://127.0.0.1:9")!, url], transport: t, probeTimeout: 2)
        let c = SeafileClient(endpoints: sel, transport: t)
        try await signIn(c)
        return c
    }

    /// Signs in, waiting out the server's sign-in throttle (429) when a run signs in many times a minute.
    static func signIn(_ c: SeafileClient, device: DeviceInfo? = nil) async throws {
        for attempt in 1... {
            do { _ = try await c.signIn(username: env["SEAFILE_TEST_USER"]!, password: env["SEAFILE_TEST_PASSWORD"]!, device: device); return }
            catch SeafileError.server(let status, _) where status == 429 && attempt < 20 { try await Task.sleep(for: .seconds(3)) }
        }
    }
}

extension SeafileClient {
    func createLibrary(_ name: String) async throws -> RepoID {
        let r = try await send("api2/repos/", method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"],
                               body: Data("name=\(name)".utf8), idempotent: false)
        return RepoID((try json(r) as! [String: Any])["repo_id"] as! String)!
    }
    func deleteLibrary(_ repo: RepoID) async throws { _ = try await send("api2/repos/\(repo.value)/", method: "DELETE") }
    func rename(_ repo: RepoID, path: String, to newName: String, dir: Bool = false) async throws {
        _ = try await send("api2/repos/\(repo.value)/\(dir ? "dir" : "file")/", method: "POST", query: [.init(name: "p", value: path)],
                           headers: ["Content-Type": "application/x-www-form-urlencoded"],
                           body: Data("operation=rename&newname=\(newName.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)".utf8),
                           idempotent: false, redirectMeansDone: true)
    }
    func tree(_ repo: RepoID) async throws -> (commit: Commit, files: [String: Dirent], source: RemoteDirectorySource) {
        let head = try await headCommitID(repo)
        let c = try await commit(repo, head)
        let src = RemoteDirectorySource(client: self, repo: repo)
        try await src.prefetch(head: head, known: nil)
        return (c, try await flatten(src, c.rootID), src)
    }
}

/// An upload source that fails after `failAfter` bytes, to simulate a dropped connection.
struct FlakySource: UploadSource {
    let inner: DataSource
    let failAfter: Int64
    var size: Int64 { inner.size }
    func read(offset: Int64, count: Int) throws -> Data {
        if offset >= failAfter { throw SeafileError.transport("simulated drop") }
        return try inner.read(offset: offset, count: count)
    }
}

func pseudoRandom(_ n: Int, seed: UInt64) -> Data {
    var g = SplitMix(seed: seed)
    var d = Data(capacity: n)
    while d.count < n { withUnsafeBytes(of: g.next()) { d.append(contentsOf: $0.prefix(n - d.count)) } }
    return d
}

@Suite(.serialized, .enabled(if: Scratch.enabled, "needs the scratch Seafile (scratch/scratch.sh)"))
struct ScratchIntegrationTests {
    @Test func readWriteRoundTrip() async throws {
        let c = try await Scratch.client()
        #expect(await c.endpoints.current == URL(string: Scratch.env["SEAFILE_TEST_URL"]!)) // fell back past the dead one
        let info = try await c.serverInfo()
        #expect(info.version.hasPrefix("13."))
        let repo = try await c.createLibrary("seafilecore-it-\(UUID().uuidString.prefix(8))")
        do {
            #expect(try await c.libraries().contains { $0.id == repo && !$0.isReadOnly })

            // create: small file, then the same name again -> the server keeps both, we never overwrite
            let small = try await c.upload(repo, parentDir: "/", name: "Cafe\u{301}.txt", source: DataSource(Data("v1\n".utf8)), precondition: .mustNotExist)
            #expect(small.name == "Caf\u{e9}.txt" && !small.keptBoth) // NFC, as the server stores it
            let again = try await c.upload(repo, parentDir: "/", name: "Café.txt", source: DataSource(Data("other\n".utf8)), precondition: .mustNotExist)
            #expect(again.keptBoth && again.name != "Café.txt")

            // chunked, resumable upload of a 3-block file into a new folder, with an interruption
            let big = pseudoRandom(20 * 1024 * 1024 + 4321, seed: 7)
            var opts = UploadOptions(); opts.chunkSize = 6 << 20; opts.mtime = Date(timeIntervalSince1970: 1_700_000_000)
            _ = try await c.send("api2/repos/\(repo.value)/dir/", method: "POST", query: [.init(name: "p", value: "/Videos")],
                                 headers: ["Content-Type": "application/x-www-form-urlencoded"], body: Data("operation=mkdir".utf8), idempotent: false,
                                 redirectMeansDone: true)
            await #expect(throws: SeafileError.self) {
                try await c.upload(repo, parentDir: "/Videos", name: "clip.mov", source: FlakySource(inner: DataSource(big), failAfter: 12 << 20),
                                   precondition: .mustNotExist, options: opts)
            }
            let resumeAt = try await c.uploadedBytes(repo, parentDir: "/Videos", name: "clip.mov")
            #expect(resumeAt == 12 << 20)
            let up = try await c.upload(repo, parentDir: "/Videos", name: "clip.mov", source: DataSource(big), precondition: .mustNotExist, options: opts)
            #expect(up.size == Int64(big.count))

            // read it back over the sync protocol, whole and by range, every block verified
            let (c1, files1, src) = try await c.tree(repo)
            let clip = try #require(files1["/Videos/clip.mov"])
            #expect(clip.id == up.fileID && clip.size == Int64(big.count) && clip.mtime == 1_700_000_000)
            let reader = BlockReader(client: c, repo: repo, maxInFlight: 4)
            let layout = try await reader.layout(file: clip.id)
            #expect(layout.blockIDs.count == 3)
            #expect(try await reader.read(layout, range: 0..<layout.size) == big)
            let r = Int64(8 << 20) - 10 ..< Int64(8 << 20) + 10
            #expect(try await reader.read(layout, range: r) == big[Int(r.lowerBound)..<Int(r.upperBound)])

            // update with the right base version succeeds; with a stale one it is a conflict
            let v2 = try await c.upload(repo, parentDir: "/", name: "Café.txt", source: DataSource(Data("v2\n".utf8)), precondition: .expectFileID(small.fileID))
            #expect(v2.fileID != small.fileID)
            await #expect(throws: SeafileError.conflict(serverFileID: v2.fileID)) {
                try await c.upload(repo, parentDir: "/", name: "Café.txt", source: DataSource(Data("v3\n".utf8)), precondition: .expectFileID(small.fileID))
            }

            // remote rename + folder rename -> TreeDiff sees renames; identity map keeps identifiers
            var map = IdentityMap()
            _ = map.apply(try await TreeDiff(source: src).diff(old: nil, new: c1.rootID), repo: repo)
            let clipID = try #require(map.id(repo: repo, path: "/Videos/clip.mov"))
            try await c.rename(repo, path: "/Videos", to: "Home movies", dir: true)
            try await c.rename(repo, path: "/Home movies/clip.mov", to: "Birthday.mov")
            let heads = try await c.headCommits([repo])
            let (c2, files2, src2) = try await c.tree(repo)
            #expect(heads[repo] == c2.id)
            try await src2.prefetch(head: c1.id, known: nil) // old tree objects for the diff
            // Direct diff: the folder was renamed AND changed inside, so only the file pairs (documented limit).
            let direct = try await TreeDiff(source: src2).diff(old: c1.rootID, new: c2.rootID)
            #expect(direct.contains { if case .deleted("/Videos", _) = $0 { true } else { false } })
            // Commit-by-commit (ChangeFeed): both renames pair, nothing is reported deleted.
            let steps = try await ChangeFeed(client: c, repo: repo, source: src2).changes(since: c1.id, to: c2.id)
            #expect(steps.count >= 2, "\(steps.map { $0.changes.count })")
            let folderID = try #require(map.id(repo: repo, path: "/Videos"))
            var deleted: [ItemID] = []
            for s in steps { deleted += map.apply(s.changes, repo: repo).deleted }
            #expect(deleted.isEmpty)
            #expect(map.id(repo: repo, path: "/Home movies") == folderID)
            #expect(map.id(repo: repo, path: "/Home movies/Birthday.mov") == clipID)
            #expect(files2["/Home movies/Birthday.mov"]?.id == clip.id)
            #expect(map.count == files2.count)
        } catch {
            try? await c.deleteLibrary(repo)
            throw error
        }
        try await c.deleteLibrary(repo)
    }
}

/// Runs `before` once, just ahead of the first update-api POST: a competing write lands after the
/// client's own version check, so only the server can catch it.
final class RaceTransport: HTTPTransport, @unchecked Sendable {
    let inner: HTTPTransport
    let before: @Sendable () async throws -> Void
    private let fired = Mutex(false)
    init(inner: HTTPTransport, before: @escaping @Sendable () async throws -> Void) { self.inner = inner; self.before = before }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.method == "POST", request.url.path.contains("update-api"), fired.withLock({ f in defer { f = true }; return !f }) {
            try await before()
        }
        return try await inner.send(request)
    }
}

/// Needs a scratch fileserver with the expected_file_id extension; set SEAFILE_TEST_EXPECTED_FILE_ID=1.
@Suite(.enabled(if: Scratch.enabled && Scratch.env["SEAFILE_TEST_EXPECTED_FILE_ID"] == "1", "needs the expected_file_id fileserver"))
struct ExpectedFileIDScratchTests {
    @Test func serverCatchesARaceTheClientCannot() async throws {
        let a = try await Scratch.client()
        let url = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let repo = try await a.createLibrary("race-\(UInt32.random(in: 0...UInt32.max))")
        let v1 = try await a.upload(repo, parentDir: "/", name: "doc.txt", source: DataSource(Data("v1\n".utf8)), precondition: .mustNotExist)

        let competing = Mutex<ObjectID?>(nil)
        let t = RaceTransport(inner: URLSessionTransport()) {
            let r = try await a.upload(repo, parentDir: "/", name: "doc.txt", source: DataSource(Data("other\n".utf8)),
                                       precondition: .expectFileID(v1.fileID))
            competing.withLock { $0 = r.fileID }
        }
        let b = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: t, probeTimeout: 2), transport: t)
        try await b.signIn(username: Scratch.env["SEAFILE_TEST_USER"]!, password: Scratch.env["SEAFILE_TEST_PASSWORD"]!)
        do {
            _ = try await b.upload(repo, parentDir: "/", name: "doc.txt", source: DataSource(Data("mine\n".utf8)), precondition: .expectFileID(v1.fileID))
            Issue.record("the stale update was accepted")
        } catch SeafileError.conflict(let server) {
            let other = try #require(competing.withLock { $0 })
            #expect(server == other)
        }
        #expect(try await a.fileID(repo, path: "/doc.txt") == competing.withLock { $0 })
        try await a.deleteLibrary(repo)
    }
}

/// Needs the scratch notification server: scratch.sh up --notify (env prints SEAFILE_TEST_NOTIFICATION=1).
@Suite(.enabled(if: Scratch.enabled && Scratch.env["SEAFILE_TEST_NOTIFICATION"] == "1", "needs scratch.sh up --notify"),
       .timeLimit(.minutes(1)))
struct NotificationScratchTests {
    @Test func pushArrivesWithoutPolling() async throws {
        let c = try await Scratch.client()
        let repo = try await c.createLibrary("push-\(UInt32.random(in: 0...UInt32.max))")
        // Preflight with the raw pieces, so a failure names its cause instead of timing out: the JWT,
        // the websocket handshake and the subscribe message (the watcher swallows these and retries).
        let jwt = try await c.notificationJWT(repo)
        var ws = URLComponents(url: URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!.appending(path: "notification"), resolvingAgainstBaseURL: false)!
        ws.scheme = "ws"
        let conn = try await URLSessionWebSocketFactory().connect(ws.url!, headers: [:])
        do {
            try await withTimeout(.seconds(15)) { try await conn.send(NotificationMessage.subscribe([(repo, jwt)])) }
        } catch {
            Issue.record("websocket to \(ws.url!) failed: \(error)")
            conn.close(); try? await c.deleteLibrary(repo); return
        }
        conn.close()
        // polling every 10 minutes: within this test a change can only arrive by push
        let w = ChangeWatcher(client: c, websockets: URLSessionWebSocketFactory(), pollInterval: .seconds(600), pushRetry: .seconds(2))
        await w.setRepos([repo])
        var events = await w.start().makeAsyncIterator()
        #expect(await events.next() == .modeChanged(.push))
        _ = try await c.upload(repo, parentDir: "/", name: "a.txt", source: DataSource(Data("x\n".utf8)), precondition: .mustNotExist)
        #expect(await events.next() == .changed(repo))
        await w.stop()
        try await c.deleteLibrary(repo)
    }
}

/// Runs `body`, failing with a timeout error after `limit`.
func withTimeout<T: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await body() }
        g.addTask { try await Task.sleep(for: limit); throw SeafileError.transport("timed out after \(limit)") }
        defer { g.cancelAll() }
        return try await g.next()!
    }
}
