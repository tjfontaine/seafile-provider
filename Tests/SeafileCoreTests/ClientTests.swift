import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// A scripted transport: a handler per request, and a log of what was sent.
final class FakeTransport: HTTPTransport {
    let handler: @Sendable (HTTPRequest) throws -> HTTPResponse
    let log = Mutex<[HTTPRequest]>([])
    let delay: Duration?
    let inFlight = Mutex((now: 0, peak: 0))
    init(delay: Duration? = nil, _ handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse) { self.handler = handler; self.delay = delay }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        log.withLock { $0.append(request) }
        if let delay, request.url.rawPath.contains("/block/") {
            inFlight.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
            try? await Task.sleep(for: delay) // never block a cooperative thread in a fake
            inFlight.withLock { $0.now -= 1 }
        }
        return try handler(request)
    }
    var requests: [HTTPRequest] { log.withLock { $0 } }
}

struct Down: Error {}
let home = URL(string: "https://seafile.example.org")!
let tailnet = URL(string: "https://seafile.vpn.example.org")!
let repo = RepoID("6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c")!
let fast = RetryPolicy(maxAttempts: 3, baseDelay: .milliseconds(1), maxDelay: .milliseconds(2))

func pong(_ r: HTTPRequest) -> HTTPResponse? {
    r.url.rawPath.hasSuffix("/api2/ping/") ? HTTPResponse(status: 200, body: Data("\"pong\"".utf8)) : nil
}

@Suite struct EndpointTests {
    @Test func prefersHomeWhenItAnswers() async throws {
        let t = FakeTransport { r in try pong(r) ?? { throw Down() }() }
        let s = EndpointSelector(candidates: [home, tailnet], transport: t)
        #expect(try await s.select() == home)
    }

    @Test func fallsBackToAlternateAndReprobesAfterInvalidate() async throws {
        let homeUp = Mutex(false)
        let t = FakeTransport { r in
            if r.url.host == home.host && !homeUp.withLock({ $0 }) { throw Down() }
            return try pong(r) ?? { throw Down() }()
        }
        let s = EndpointSelector(candidates: [home, tailnet], transport: t)
        #expect(try await s.select() == tailnet)
        homeUp.withLock { $0 = true }
        #expect(try await s.select() == tailnet) // sticky until something fails or the path changes
        await s.invalidate()
        #expect(try await s.select() == home)
    }

    @Test func nothingAnswers() async throws {
        let s = EndpointSelector(candidates: [home, tailnet], transport: FakeTransport { _ in throw Down() })
        await #expect(throws: SeafileError.unreachable(["seafile.example.org", "seafile.vpn.example.org"])) { try await s.select() }
    }
}

@Suite struct ClientBehaviourTests {
    func client(_ t: FakeTransport) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "acct", retry: fast)
    }

    static func syncToken(_ r: HTTPRequest) -> HTTPResponse? {
        r.url.rawPath.hasSuffix("/download-info/") ? HTTPResponse(status: 200, body: Data(#"{"token":"synctok"}"#.utf8)) : nil
    }

    @Test func retriesTransientGetsButNotPosts() async throws {
        let n = Mutex(0)
        let t = FakeTransport { r in
            if let p = pong(r) ?? Self.syncToken(r) { return p }
            if r.url.rawPath.hasSuffix("/commit/HEAD") {
                return n.withLock { $0 += 1; return $0 } < 3 ? HTTPResponse(status: 503)
                    : HTTPResponse(status: 200, body: Data(#"{"is_corrupted": 0, "head_commit_id": "\#(String(repeating: "a", count: 40))"}"#.utf8))
            }
            return HTTPResponse(status: 503)
        }
        let c = client(t)
        #expect(try await c.headCommitID(repo).hex == String(repeating: "a", count: 40))
        #expect(n.withLock { $0 } == 3)
        let before = t.requests.count
        await #expect(throws: SeafileError.self) { try await c.clientSSOLink() } // POST: one try only
        #expect(t.requests.count == before + 1)
    }

    @Test func clientErrorsAreNotRetriedAndMapToPlainCases() async throws {
        let t = FakeTransport { r in pong(r) ?? HTTPResponse(status: 401) }
        await #expect(throws: SeafileError.unauthorized) { try await client(t).libraries() }
        #expect(t.requests.filter { !$0.url.rawPath.hasSuffix("ping/") }.count == 1)
    }

    @Test func syncTokenSentAndCached() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) ?? Self.syncToken(r) { return p }
            #expect(r.headers["Seafile-Repo-Token"] == "synctok")
            return HTTPResponse(status: 200, body: Data("[1, 2]".utf8))
        }
        let c = client(t)
        _ = try await c.blockMap(repo, file: ObjectID(String(repeating: "b", count: 40))!)
        _ = try await c.blockMap(repo, file: ObjectID(String(repeating: "c", count: 40))!)
        #expect(t.requests.filter { $0.url.rawPath.hasSuffix("download-info/") }.count == 1)
    }

    @Test func corruptBlockIsRejected() async throws {
        let t = FakeTransport { r in pong(r) ?? Self.syncToken(r) ?? HTTPResponse(status: 200, body: Data("not the block".utf8)) }
        await #expect(throws: SeafileError.self) { try await client(t).block(repo, SHA1.objectID(Data("the block".utf8))) }
    }

    @Test func packFSIsAskedAgainForWhatTheServerLeftOut() async throws {
        // Serve the captured fixture objects, at most 2 per answer (the server stops packs early when big).
        let ids = try Fixtures.fsIDs()
        let t = FakeTransport { r in
            if let p = pong(r) ?? Self.syncToken(r) { return p }
            let asked = try JSONSerialization.jsonObject(with: r.body!) as! [String]
            var out = Data()
            for h in asked.prefix(2) {
                let raw = try Fixtures.data("fs/\(h)")
                out.append(contentsOf: Array(h.utf8))
                out.append(contentsOf: withUnsafeBytes(of: UInt32(raw.count).bigEndian, Array.init))
                out.append(raw)
            }
            return HTTPResponse(status: 200, body: out)
        }
        let objs = try await client(t).fsObjects(repo, ids)
        #expect(objs.count == ids.count)
        #expect(t.requests.filter { $0.url.rawPath.hasSuffix("pack-fs/") }.count == (ids.count + 1) / 2)
    }

    @Test func staleUpdateIsAConflictAndNothingIsSent() async throws {
        let server = ObjectID(String(repeating: "e", count: 40))!
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/file/detail/") { return HTTPResponse(status: 200, body: Data(#"{"id":"\#(server.hex)"}"#.utf8)) }
            Issue.record("unexpected request \(r.url)")
            return HTTPResponse(status: 500)
        }
        let edited = ObjectID(String(repeating: "d", count: 40))!
        await #expect(throws: SeafileError.conflict(serverFileID: server)) {
            try await client(t).upload(repo, parentDir: "/", name: "Budget.numbers", source: DataSource(Data("x".utf8)),
                                       precondition: .expectFileID(edited))
        }
    }

    @Test func blockReaderBoundsInFlightAndSlicesRanges() async throws {
        let blocks = (0..<10).map { i in Data((0..<1000).map { UInt8(truncatingIfNeeded: $0 &+ i) }) }
        let t = FakeTransport(delay: .milliseconds(10)) { r in
            if let p = pong(r) ?? Self.syncToken(r) { return p }
            let id = r.url.lastPathComponent
            return HTTPResponse(status: 200, body: blocks.first { SHA1.hexDigest($0) == id }!)
        }
        let file = FileObject(size: 10_000, blockIDs: blocks.map(SHA1.objectID))
        let layout = try FileLayout(file: file, blockSizes: Array(repeating: 1000, count: 10))
        let reader = BlockReader(client: client(t), repo: repo, maxInFlight: 3)
        let all = blocks.reduce(Data(), +)
        #expect(try await reader.read(layout, range: 0..<10_000) == all)
        #expect(try await reader.read(layout, range: 1_500..<4_200) == all[1_500..<4_200])
        #expect(try await reader.read(layout, range: 9_999..<20_000) == all[9_999..<10_000])
        #expect(t.inFlight.withLock { $0.peak } <= 3)
        #expect(t.inFlight.withLock { $0.peak } >= 2)
    }
}

extension URL {
    /// The path with its trailing slash (URL.path drops it; Seafile's routes end in "/").
    var rawPath: String { URLComponents(url: self, resolvingAgainstBaseURL: false)?.path ?? path }
}
