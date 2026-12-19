import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 246 (Mac VERIFY 132 on the fork): a file deleted in Finder while its create was still
/// uploading went on uploading and was committed; after a relaunch, recovery committed it and it came
/// back. The system then names the item by the create's template identifier (a create into the Trash, or
/// a delete); `dropCreate` stops the upload, drops its session on the server and closes the create.
/// Run with `scratch.sh up --fork --throttle` for a PUT stopped mid-transfer; without the throttle each
/// PUT is held a moment before it goes, so the drop still lands before the commit.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct DeletedCreateScratchTests {
    typealias R = ReviewScratchTests

    /// Watches an engine's upload-session traffic: the session id the server gave, PUTs started, commits.
    final class Watch: Sendable {
        let session = Mutex<String?>(nil), puts = Mutex(0), commits = Mutex(0)
        func install(_ hooks: HookTransport, failFirstPut: Bool = false) {
            hooks.set(before: { r in
                guard r.url.path.contains("/upload-session/") else { return .pass }
                if r.method == "POST", r.url.path.hasSuffix("/commit") { self.commits.withLock { $0 += 1 } }
                if r.method == "PUT" {
                    let n = self.puts.withLock { $0 += 1; return $0 }
                    if failFirstPut, n == 1 { throw SeafileError.transport("simulated: the extension was killed") }
                    try await Task.sleep(for: .seconds(2)) // cancellable, as the request itself is
                }
                return .pass
            }, after: { r, resp in
                guard r.method == "POST", r.url.path.contains("/upload-session/"), !r.url.path.hasSuffix("/commit"),
                      let o = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any], let id = o["session_id"] as? String else { return }
                self.session.withLock { $0 = id }
            })
        }
        func waitForPut(_ n: Int = 1) async throws {
            for _ in 0..<600 where puts.withLock({ $0 }) < n { try await Task.sleep(for: .milliseconds(50)) }
            #expect(puts.withLock { $0 } >= n, "no PUT started")
        }
    }

    /// The session's status on the server: 200 while it is open, 404 once dropped.
    static func sessionStatus(_ env: R.Env, _ id: String) async throws -> Int {
        let link = try await env.other.link("upload", env.repo, "/")
        let url = try #require(SeafileClient.sessionURL(link))
        return try await URLSessionTransport().send(HTTPRequest(method: "GET", url: url, headers: [SeafileClient.sessionHeader: id], timeout: 30)).status
    }

    static func newEngine(_ env: R.Env, _ hooks: HookTransport) async throws -> SyncEngine {
        let url = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: hooks, probeTimeout: 2), transport: hooks)
        try await Scratch.signIn(c)
        let e = try await SyncEngine(client: c, store: try StateStore(path: env.dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
        _ = try await e.refreshLibraries()
        return e
    }

    // deleted while its first PUT is under way: no more bytes, no commit, the session gone, nothing on
    // the server, the create closed (before: it uploaded to the end and committed)
    @Test func f246_createDeletedMidUploadIsNotCommitted() async throws {
        try await R.withEngine("f246-drop") { env in
            guard try await env.client.serverInfo().supportsUploadSessions else { return } // stock: no sessions
            let e = env.engine, w = Watch(); w.install(env.hooks)
            let staged = try R.stage(env, ForkFeaturesScratchTests.random(10 << 20))
            let lib = env.lib
            let create = Task { try await e.create(in: lib, name: "big.bin", isDirectory: false, stagedFile: staged, mtime: nil, template: "tmpl-f246-a") }
            try await w.waitForPut()
            let sid = try #require(w.session.withLock { $0 })
            #expect(try await Self.sessionStatus(env, sid) == 200)
            #expect(await e.dropCreate(template: "tmpl-f246-a") == .notSent)
            await #expect(throws: (any Error).self) { _ = try await create.value }
            env.hooks.clear()
            #expect(w.commits.withLock { $0 } == 0)
            #expect(try await Self.sessionStatus(env, sid) == 404)
            #expect(try await env.other.dirent(env.repo, path: "/big.bin") == nil)
            let rows = try await e.store.journal(templateID: "tmpl-f246-a")
            #expect(rows.map(\.state) == [.cancelled], "\(rows.map(\.state))")
            #expect(!FileManager.default.fileExists(atPath: staged))
            let log = await e.diagnostics.recent().compactMap(\.publicText)
            #expect(log.contains { $0.contains("not sent") }, "\(log)")
            // nothing comes back later
            await e.recoverJournal()
            #expect(try await env.other.dirent(env.repo, path: "/big.bin") == nil)
        }
    }

    // the relaunch variant: the create was cut off with its session recorded; after the relaunch,
    // recovery resumes it, and the delete arriving then stops it (before: recovery committed it)
    @Test func f246_relaunchedCreateDeletedIsNotCommitted() async throws {
        try await R.withEngine("f246-relaunch") { env in
            guard try await env.client.serverInfo().supportsUploadSessions else { return }
            let w1 = Watch(); w1.install(env.hooks, failFirstPut: true)
            let staged = try R.stage(env, ForkFeaturesScratchTests.random(10 << 20))
            await #expect(throws: (any Error).self) {
                _ = try await env.engine.create(in: env.lib, name: "big.bin", isDirectory: false, stagedFile: staged, mtime: nil, template: "tmpl-f246-b")
            }
            env.hooks.clear()
            var row = try #require(try await env.engine.store.journal(templateID: "tmpl-f246-b").first)
            let sid = try #require(row.uploadSession)
            row.state = .sent // as a kill leaves it
            try await env.engine.store.journalUpdate(row)

            let hooks2 = HookTransport(), w2 = Watch(); w2.install(hooks2)
            let relaunched = try await Self.newEngine(env, hooks2)
            let recovery = Task { await relaunched.recoverJournal() }
            try await w2.waitForPut()
            #expect(await relaunched.dropCreate(template: "tmpl-f246-b") == .notSent)
            await recovery.value
            hooks2.clear()
            #expect(w2.commits.withLock { $0 } == 0)
            #expect(try await Self.sessionStatus(env, sid) == 404)
            #expect(try await env.other.dirent(env.repo, path: "/big.bin") == nil)
            #expect(try await relaunched.store.journal(templateID: "tmpl-f246-b").map(\.state) == [.cancelled])
        }
    }

    // a create the server finished first is reported as landed, for the caller to delete as asked
    @Test func f246_landedCreateIsReported() async throws {
        try await R.withEngine("f246-landed") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "small.txt", isDirectory: false, stagedFile: try R.stage(env, Data("s".utf8)),
                                          mtime: nil, template: "tmpl-f246-c")
            #expect(await e.dropCreate(template: "tmpl-f246-c") == .landed(made.id))
            #expect(await e.dropCreate(template: "tmpl-none") == .none)
        }
    }
}

@Suite struct PublicLogLineTests {
    // 246c: lifecycle lines carry a public form without names for the Mac's unified log; the app's
    // Diagnostics keeps the full message; secrets are stripped from both
    @Test func f246c_publicTextBesideTheMessage() async {
        let d = Diagnostics()
        await d.log(.info, "write", "/Private/big.bin: create cancelled by the system; not sent", public: "create 0123456789ab cancelled by the system; not sent")
        await d.log(.info, "write", "/Private/other.txt: something else")
        await d.log(.info, "write", "x", public: "token=abc123 leaked")
        let r = await d.recent()
        #expect(r[0].message.contains("/Private/big.bin") && r[0].publicText == "create 0123456789ab cancelled by the system; not sent")
        #expect(r[1].publicText == nil)
        #expect(r[2].publicText?.contains("abc123") == false)
        #expect(AppProblem.domainsUnlisted.message.contains("couldn't list"))
    }
}
