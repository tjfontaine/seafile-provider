import Foundation
import Testing
@testable import SeafileCore

/// Finding 247 (Mac VERIFY 135): with the account over quota, a create stayed pending and each system
/// retry became a new create that cancelled the last (14 in 6 minutes), so the write never failed, never
/// had a Needs a look row, and the menu said Syncing. After space was freed nothing retried it: the
/// system waits for signalErrorResolved after insufficientQuota.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct QuotaScratchTests {
    static func form(_ fields: [(String, String)]) -> Data { FormEncoding.body(fields) }
    static let formType = ["Content-Type": "application/x-www-form-urlencoded"]

    @Test func f247_quotaFailsOnceIntoNeedsALookAndRecovers() async throws {
        let admin = try await Scratch.client()
        let email = "quota-\(UInt32.random(in: 0...UInt32.max))@example.invalid", password = UUID().uuidString
        let made = try await admin.send("api/v2.1/admin/users/", method: "POST", headers: Self.formType,
                                        body: Self.form([("email", email), ("password", password)]), idempotent: false)
        // the admin API names the user by its internal id (<hex>@auth.local), which the answer carries
        let uid = try #require((try JSONSerialization.jsonObject(with: made.body) as? [String: Any])?["email"] as? String)
        func quota(_ mb: Int) async throws {
            _ = try await admin.send("api/v2.1/admin/users/\(uid)/", method: "PUT", headers: Self.formType, body: Self.form([("quota_total", String(mb))]))
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try await quota(1)
            let url = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
            let t = URLSessionTransport()
            let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: t, probeTimeout: 2), transport: t)
            _ = try await c.signIn(username: email, password: password)
            let repo = try await c.createLibrary("quota")
            let e = try await SyncEngine(client: c, store: try StateStore(path: dir.appendingPathComponent("s.db").path), deviceName: "Test Mac")
            _ = try await e.refreshLibraries()
            _ = try await e.sync(repo)
            let body = Data(repeating: 7, count: 2 << 20)
            func stage() throws -> String { let u = dir.appendingPathComponent(UUID().uuidString); try body.write(to: u); return u.path }
            // the first attempt and the system's retries of the same create
            for _ in 0..<3 {
                await #expect(throws: (any Error).self) {
                    _ = try await e.create(in: .library(repo), name: "q.bin", isDirectory: false, stagedFile: try stage(), mtime: nil, template: "tmpl-q")
                }
            }
            let open = try await e.store.journal(states: SyncEngine.openStates)
            #expect(open.count == 1 && open.first?.state == .failed && open.first?.failReason == .quota,
                    "\(open.map { "\($0.state) \(String(describing: $0.failReason))" })")
            #expect(try await c.spaceLeft() ?? .max < Int64(body.count))
            #expect(await !e.quotaRecovered()) // still full
            try await quota(100)
            #expect(await e.quotaRecovered())
            #expect(await !e.quotaRecovered()) // once
            // the system's retry after the signal goes through
            let made = try await e.create(in: .library(repo), name: "q.bin", isDirectory: false, stagedFile: try stage(), mtime: nil, template: "tmpl-q")
            #expect(made.filename == "q.bin")
            #expect(try await e.store.journal(states: SyncEngine.openStates).isEmpty)
            try await c.deleteLibrary(repo)
        } catch {
            _ = try? await admin.send("api/v2.1/admin/users/\(uid)/", method: "DELETE")
            throw error
        }
        _ = try await admin.send("api/v2.1/admin/users/\(uid)/", method: "DELETE")
    }
}

@Suite struct QuotaStatusTests {
    // 247: a write failed for good at its first attempt is "Can't upload", not "Syncing"
    @Test func f247_failedForGoodIsStuckAtOnce() {
        var e = JournalEntry(kind: .createFile, itemID: .mint(), repo: RepoID("11111111-2222-3333-4444-555555555555")!, path: "/q.txt")
        e.attempts = 1; e.lastError = "server(443)"; e.failReason = .quota; e.state = .failed
        #expect(SyncEngine.stuckMessage([e], running: []) == "Can't upload 1 item (your storage on the server is full)")
        #expect(SyncEngine.isFinal(SeafileError.server(status: 443, body: "Out of quota")))
        #expect(!SyncEngine.isFinal(SeafileError.server(status: 500, body: "")))
    }
}
