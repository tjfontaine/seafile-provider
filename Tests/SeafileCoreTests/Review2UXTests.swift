import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Second review, File Provider and daily use (findings 198-207, docs: seafile-provider-review2/ux-fp-perf.md),
/// and the 126 nit. 198 is Apple glue only (VERIFY on the Mac).
@Suite struct Review2UXTests {
    @Test func pendingLibrarySummary() {
        var p = PendingSummary()
        for _ in 0..<2 { p.record(library: true, uploading: false, blocked: false) }
        #expect(p.total == 2 && p.active == 0)
        let idle = StatusSnapshot(accountID: "a", state: .upToDate)
        #expect(idle.shown(serverUnreachable: false, systemPending: p.active, held: p.total).state == .error)
        #expect(idle.shown(serverUnreachable: true, held: 2).state == .offline)
        #expect(idle.shown(serverUnreachable: false, paused: true, held: 2).state == .paused)
        p.record(library: false, uploading: false, blocked: true)
        p.record(library: false, uploading: false, blocked: false)
        p.record(library: true, uploading: true, blocked: false)
        p.record(library: true, uploading: nil, blocked: false)
        #expect(p.total == 6 && p.active == 3)
        let mixed = idle.shown(serverUnreachable: false, systemPending: p.active, held: 3)
        #expect(mixed.state == .syncing && mixed.pendingUploads == 3)
    }
    // 201: a failure is put in a category that can be shown; the row's sentence follows it.
    @Test func f201_failuresHaveReasons() {
        #expect(WriteFailure.of(SeafileError.server(status: 443, body: "Out of quota.")) == .quota)
        #expect(WriteFailure.of(SeafileError.server(status: 400, body: "{\"error_msg\": \"name invalid\"}")) == .badName)
        #expect(WriteFailure.of(SeafileError.server(status: 413, body: "")) == .tooLarge)
        #expect(WriteFailure.of(SeafileError.server(status: 500, body: "")) == .serverError)
        #expect(WriteFailure.of(SeafileError.server(status: 409, body: "")) == .refused)
        #expect(WriteFailure.of(SeafileError.forbidden) == .readOnly)
        #expect(WriteFailure.of(SeafileError.transport("x")) == .unreachable)
        let row = NeedsALookItem(id: "jx", kind: .uploadFailed, library: "L", path: "/a.txt", copyPath: nil, itemID: nil,
                                 detail: WriteFailure.quota.rawValue, date: Date())
        #expect(row.detailLine == WriteFailure.quota.failedSentence)
        #expect(row.detailLine?.contains("will keep trying") == false)
        // no reason recorded (older rows): still not "will keep trying", the row is failed
        var old = row; old.detail = "HTTP 500: some server text"
        #expect(old.detailLine == WriteFailure.other.failedSentence)
        for f in WriteFailure.allCases { #expect(!f.failedSentence.contains("will keep trying")) }
    }

    // 201: every open write failing more than once is "Can't upload", not an endless "Syncing".
    @Test func f201_stuckWritesAreNotSyncing() {
        let repo = RepoID("11111111-2222-3333-4444-555555555555")!
        func entry(_ attempts: Int, _ reason: WriteFailure?) -> JournalEntry {
            var e = JournalEntry(kind: .modify, itemID: .mint(), repo: repo, path: "/a.txt")
            e.attempts = attempts; e.lastError = attempts > 0 ? "x" : nil; e.failReason = reason
            return e
        }
        #expect(SyncEngine.stuckMessage([entry(2, .quota), entry(3, .quota)], running: []) == "Can't upload 2 items (your storage on the server is full)")
        #expect(SyncEngine.stuckMessage([entry(2, .quota), entry(0, nil)], running: []) == nil) // one not tried yet
        let running = entry(4, .serverError)
        #expect(SyncEngine.stuckMessage([running], running: [running.opID]) == nil)
        #expect(SyncEngine.stuckMessage([entry(2, .quota), entry(2, .badName)], running: [])?.hasSuffix("(retrying)") == true)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 0, needsALook: 0, states: [.error]) == .cantSync)
        #expect(MenuBarState.cantSync.badgeSymbol != nil)
        let s = StatusSnapshot(accountID: "a", state: .error, pendingUploads: 2, message: "Can't upload 2 items (retrying)")
        #expect(s.line() == "Can't upload 2 items (retrying)")
    }

    // 202: a failed upload notifies once per item and reason, however many journal entries the system's
    // retries make.
    @Test func f202_oneNoticePerItemAndReason() {
        var p = NotificationPolicy()
        func snap(_ op: String, _ reason: WriteFailure) -> StatusSnapshot {
            StatusSnapshot(accountID: "a", state: .upToDate, needsALook: [
                NeedsALookItem(id: "j\(op)", kind: .uploadFailed, library: "L", path: "/a.txt", copyPath: nil, itemID: "item1",
                               detail: reason.rawValue, date: Date())])
        }
        _ = p.update(accountID: "a", accountName: "A", snapshot: StatusSnapshot(accountID: "a", state: .upToDate))
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap("op1", .quota)).count == 1)
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap("op2", .quota)).isEmpty) // the system tried again
        #expect(p.update(accountID: "a", accountName: "A", snapshot: snap("op3", .badName)).count == 1) // a new reason
    }

    // 203: a "Syncing" file with nothing waiting goes stale; the system's pending set counts.
    @Test func f203_staleSyncingAndThePendingSet() {
        let now = Date()
        let old = StatusSnapshot(accountID: "a", state: .syncing, activeTransfers: 1, updated: now.addingTimeInterval(-73 * 60))
        #expect(old.shown(serverUnreachable: false, systemPending: 0, now: now).state == .upToDate)
        #expect(old.shown(serverUnreachable: false, systemPending: 2, now: now).state == .syncing)
        let fresh = StatusSnapshot(accountID: "a", state: .syncing, updated: now.addingTimeInterval(-20))
        #expect(fresh.shown(serverUnreachable: false, now: now).state == .syncing)
        var waiting = old; waiting.pendingUploads = 3
        #expect(waiting.shown(serverUnreachable: false, now: now).state == .syncing) // something is really waiting
        let up = StatusSnapshot(accountID: "a", state: .upToDate, updated: now)
        let s = up.shown(serverUnreachable: false, systemPending: 4, now: now)
        #expect(s.state == .syncing && s.pendingUploads == 4)
        #expect(up.shown(serverUnreachable: false, systemPending: 0, now: now).state == .upToDate)
    }

    @Test func deadExtensionPIDClearsStaleInFlightTransfers() throws {
        let now = Date()
        let dl = DownloadProgress(files: 2, bytesLeft: 1024)
        let ghost = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 0, activeTransfers: 3,
                                   updated: now.addingTimeInterval(-5), downloads: dl, pid: Int32.max)
        // Dead writer clears activeTransfers/downloads immediately without waiting for staleAfter.
        let cleared = ghost.shown(serverUnreachable: false, systemPending: 0, writerAlive: false, now: now)
        #expect(cleared.state == .upToDate)
        #expect(cleared.activeTransfers == 0)
        #expect(cleared.downloads == nil)

        // With real pendingUploads still in the journal, stale activeTransfers from a dead PID do not inflate the count.
        var withPending = ghost; withPending.pendingUploads = 2; withPending.activeTransfers = 5
        let reconciled = withPending.shown(serverUnreachable: false, systemPending: 0, writerAlive: false, now: now)
        #expect(reconciled.state == .syncing)
        #expect(reconciled.activeTransfers == 0)
        #expect(reconciled.pendingUploads == 2)
        #expect(reconciled.downloads == nil)
        #expect(reconciled.line(now: now) == "Syncing 2 items")

        // Process liveness helper: nil falls back to true, current PID is alive, invalid/non-existent PIDs are dead.
        #expect(StatusSnapshot.isProcessAlive(nil))
        #expect(StatusSnapshot.isProcessAlive(ProcessInfo.processInfo.processIdentifier))
        #expect(!StatusSnapshot.isProcessAlive(0))
        #expect(!StatusSnapshot.isProcessAlive(-1))
        #expect(!StatusSnapshot.isProcessAlive(Int32.max))

        // StatusFile round-trips pid and overwriting on startup/refresh clears stale in-flight counts.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("status-pid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = StatusFile(directory: dir, accountID: "a")
        try file.write(ghost)
        let readStale = try #require(file.read())
        #expect(readStale.pid == Int32.max)
        #expect(!StatusSnapshot.isProcessAlive(readStale.pid))

        let livePID = ProcessInfo.processInfo.processIdentifier
        let fresh = StatusSnapshot(accountID: "a", state: .upToDate, pendingUploads: 0, activeTransfers: 0, updated: now, pid: livePID)
        try file.write(fresh)
        let readFresh = try #require(file.read())
        #expect(readFresh.state == .upToDate)
        #expect(readFresh.activeTransfers == 0)
        #expect(readFresh.pid == livePID)
        #expect(StatusSnapshot.isProcessAlive(readFresh.pid))
    }

    // 204: the journal summary, by state, with redacted errors that leave out the file's name; older status
    // files (no summary) still decode.
    @Test func f204_journalSummary() throws {
        let repo = RepoID("11111111-2222-3333-4444-555555555555")!
        var a = JournalEntry(kind: .modify, itemID: .mint(), repo: repo, path: "/Secret Plans/budget.xlsx")
        a.state = .failed; a.attempts = 5; a.failReason = .quota
        a.lastError = "server(443): /Secret Plans/budget.xlsx over quota Token abcdef0123456789"
        var b = JournalEntry(kind: .createFile, itemID: .mint(), repo: repo, path: "/x.txt"); b.state = .pending
        var c = JournalEntry(kind: .delete, itemID: .mint(), repo: repo, path: "/y.txt"); c.state = .cancelled
        let j = JournalSummary([a, b, c])
        #expect(j.counts == ["failed": 1, "open": 1, "cancelled": 1])
        #expect(j.entries.count == 2)
        let e = try #require(j.entries.first { $0.state == "failed" })
        #expect(e.kind == "modify" && e.attempts == 5 && e.reason == "quota")
        let err = try #require(e.lastError)
        #expect(!err.contains("budget") && !err.contains("Secret") && !err.contains("abcdef0123456789"), "\(err)")
        let text = j.lines.joined(separator: "\n")
        #expect(text.contains("failed 1") && text.contains("modify failed attempts 5 reason quota"))
        // round trip, and a file without the field
        var s = StatusSnapshot(accountID: "a", state: .upToDate); s.journal = j
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let back = try #require(try dec.decode(StatusSnapshot.self, from: enc.encode(s)).journal) // dates to the second
        #expect(back.counts == j.counts && back.entries.map(\.lastError) == j.entries.map(\.lastError) && back.lines.count == j.lines.count)
        s.journal = nil
        let plain = try JSONSerialization.jsonObject(with: enc.encode(s)) as! [String: Any]
        #expect(plain["journal"] == nil)
        #expect(try dec.decode(StatusSnapshot.self, from: JSONSerialization.data(withJSONObject: plain)).journal == nil)
    }

    // Root container allows adding sub-items (creating a folder at root creates a new Seafile library);
    // loose files at root are still refused.
    @Test func f205_rootAllowsAddingSubItems() {
        #expect(RootContainer.capabilities.contains(.addSubItems))
        #expect(RootContainer.capabilities.contains(.read) && RootContainer.capabilities.contains(.enumerate))
        #expect(SettingsText.newLibraryProblem("  ", existing: []) != nil)
        #expect(SettingsText.newLibraryProblem("a/b", existing: []) != nil)
        #expect(SettingsText.newLibraryProblem("Photos", existing: ["photos"]) != nil)
        #expect(SettingsText.newLibraryProblem("Photos 2", existing: ["Photos"]) == nil)
    }

    @Test func rootFolderCreateCallsCreateLibraryAndRejectsFiles() async throws {
        let newID = RepoID("11111111-2222-3333-4444-555555555555")!
        final class StubTransport: HTTPTransport, Sendable {
            let newID: RepoID
            let createdNames = Mutex<[String]>([])
            init(newID: RepoID) { self.newID = newID }
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let p = request.url.path.hasSuffix("/") ? String(request.url.path.dropLast()) : request.url.path
                if request.method == "GET", p.hasSuffix("/api2/ping") {
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"pong\"".utf8))
                }
                if request.method == "POST", p.hasSuffix("/api2/repos") {
                    let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                    createdNames.withLock { $0.append(body) }
                    let json = try JSONSerialization.data(withJSONObject: ["repo_id": newID.value])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "GET", p.hasSuffix("/api2/repos") {
                    let created = createdNames.withLock { !$0.isEmpty }
                    let list: [[String: Any]] = created ? [[
                        "id": newID.value,
                        "name": "Projects",
                        "type": "repo",
                        "permission": "rw",
                        "encrypted": false,
                    ]] : []
                    let json = try JSONSerialization.data(withJSONObject: list)
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "GET", p.hasSuffix("/api2/server-info") {
                    let json = try JSONSerialization.data(withJSONObject: ["version": "13.0.0"])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }
        let transport = StubTransport(newID: newID)
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://example.invalid")!], transport: transport),
                                   transport: transport, accountToken: "tok")
        let store = try StateStore(path: nil)
        let engine = try await SyncEngine(client: client, store: store, deviceName: "TestMac")

        let item = try await engine.create(in: .root, name: "Projects", isDirectory: true, stagedFile: nil, mtime: nil)
        #expect(item.id == .library(newID))
        #expect(item.parent == .root)
        #expect(item.filename == "Projects")
        #expect(item.isDirectory)
        #expect(item.capabilities.contains(.addSubItems))
        let posts = transport.createdNames.withLock { $0 }
        #expect(posts.count == 1 && posts[0].contains("name=Projects"))

        // Non-folder file at root is still rejected.
        await #expect(throws: EngineError.self) {
            _ = try await engine.create(in: .root, name: "loose.txt", isDirectory: false, stagedFile: nil, mtime: nil)
        }
    }

    @Test func ownedLibraryRenameAndEdgeCases() async throws {
        let newID = RepoID("11111111-2222-3333-4444-555555555556")!
        let sharedID = RepoID("22222222-3333-4444-5555-666666666666")!
        let roID = RepoID("33333333-4444-5555-6666-777777777777")!

        struct RecordedRequest: Sendable {
            let method: String
            let url: URL
            let body: String
        }

        final class RenameTransport: HTTPTransport, Sendable {
            let newID: RepoID
            let sharedID: RepoID
            let roID: RepoID
            let libraryName = Mutex<String?>(nil)
            let renameRequests = Mutex<[RecordedRequest]>([])

            init(newID: RepoID, sharedID: RepoID, roID: RepoID) {
                self.newID = newID; self.sharedID = sharedID; self.roID = roID
            }

            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let p = request.url.path.hasSuffix("/") ? String(request.url.path.dropLast()) : request.url.path
                if request.method == "GET", p.hasSuffix("/api2/ping") {
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"pong\"".utf8))
                }
                if request.method == "GET", p.hasSuffix("/api2/server-info") {
                    let json = try JSONSerialization.data(withJSONObject: ["version": "13.0.0"])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "POST", p.hasSuffix("/api2/repos") {
                    let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                    let name = URLComponents(string: "https://x?\(body)")?.queryItems?.first(where: { $0.name == "name" })?.value ?? "untitled folder"
                    libraryName.withLock { $0 = name }
                    let json = try JSONSerialization.data(withJSONObject: ["repo_id": newID.value])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "POST", p.hasSuffix("/api2/repos/\(newID.value)") {
                    let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                    renameRequests.withLock { $0.append(RecordedRequest(method: request.method, url: request.url, body: body)) }
                    if let renamed = URLComponents(string: "https://x?\(body)")?.queryItems?.first(where: { $0.name == "repo_name" })?.value {
                        libraryName.withLock { $0 = renamed }
                    }
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"success\"".utf8))
                }
                if request.method == "GET", p.hasSuffix("/api2/repos") {
                    var list: [[String: Any]] = [
                        ["id": sharedID.value, "name": "Shared Lib", "type": "srepo", "permission": "rw", "encrypted": false],
                        ["id": roID.value, "name": "Read Only Lib", "type": "repo", "permission": "r", "encrypted": false],
                    ]
                    if let name = libraryName.withLock({ $0 }) {
                        list.append(["id": newID.value, "name": name, "type": "repo", "permission": "rw", "encrypted": false])
                    }
                    let json = try JSONSerialization.data(withJSONObject: list)
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }

        let transport = RenameTransport(newID: newID, sharedID: sharedID, roID: roID)
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://example.invalid")!], transport: transport),
                                   transport: transport, accountToken: "tok")
        let store = try StateStore(path: nil)
        let engine = try await SyncEngine(client: client, store: store, deviceName: "TestMac")
        _ = try await engine.refreshLibraries()

        // Capabilities: shared and read-only libraries must NOT have .rename.
        let sharedItem = try #require(await engine.item(.library(sharedID)))
        #expect(!sharedItem.capabilities.contains(.rename))
        let roItem = try #require(await engine.item(.library(roID)))
        #expect(!roItem.capabilities.contains(.rename))

        // Finder's exact sequence: New Folder ("untitled folder") -> rename to "A Whole New Library".
        let created = try await engine.create(in: .root, name: "untitled folder", isDirectory: true, stagedFile: nil, mtime: nil)
        #expect(created.id == .library(newID))
        #expect(created.filename == "untitled folder")
        #expect(created.capabilities.contains(.rename))

        let renamed = try await engine.move(created.id, toParent: .root, newName: "A Whole New Library")
        #expect(renamed.id == .library(newID))
        #expect(renamed.parent == .root)
        #expect(renamed.filename == "A Whole New Library")
        #expect(await engine.item(.library(newID))?.filename == "A Whole New Library")

        // Verify SeafileClient.renameLibrary request URL (?op=rename) and repo_name form encoding.
        let reqs = transport.renameRequests.withLock { $0 }
        #expect(reqs.count == 1)
        #expect(reqs[0].method == "POST")
        #expect(reqs[0].url.absoluteString.contains("/api2/repos/\(newID.value)/?op=rename"))
        #expect(URLComponents(url: reqs[0].url, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "op", value: "rename")) == true)
        #expect(reqs[0].body == "repo_name=A%20Whole%20New%20Library")

        // Shared library rename is rejected.
        await #expect(throws: EngineError.self) {
            _ = try await engine.move(.library(sharedID), toParent: .root, newName: "Hijacked")
        }

        // Read-only library rename is rejected.
        await #expect(throws: EngineError.self) {
            _ = try await engine.move(.library(roID), toParent: .root, newName: "Hijacked RO")
        }

        // Reparenting a library into another folder is rejected.
        await #expect(throws: EngineError.self) {
            _ = try await engine.move(.library(newID), toParent: .library(sharedID), newName: "A Whole New Library")
        }

        // Blank and slash names are rejected.
        for bad in ["", "   ", "a/b", "a\\b", ".", ".."] {
            await #expect(throws: EngineError.self) {
                _ = try await engine.move(.library(newID), toParent: .root, newName: bad)
            }
        }
        // No extra rename requests were sent for rejected calls.
        #expect(transport.renameRequests.withLock { $0 }.count == 1)
    }

    @Test func ownedLibraryDeleteLifecycleAndEdgeCases() async throws {
        let newID = RepoID("44444444-5555-6666-7777-888888888888")!
        let newID2 = RepoID("44444444-5555-6666-7777-888888888889")!
        let sharedID = RepoID("55555555-6666-7777-8888-999999999999")!
        let roID = RepoID("66666666-7777-8888-9999-aaaaaaaaaaaa")!

        final class DeleteTransport: HTTPTransport, Sendable {
            let newID: RepoID
            let newID2: RepoID
            let sharedID: RepoID
            let roID: RepoID
            let createdCount = Mutex<Int>(0)
            let ownedLibs = Mutex<[RepoID: String]>([:])
            let deleteRequests = Mutex<[(method: String, path: String)]>([])

            init(newID: RepoID, newID2: RepoID, sharedID: RepoID, roID: RepoID) {
                self.newID = newID; self.newID2 = newID2; self.sharedID = sharedID; self.roID = roID
            }

            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let p = request.url.path.hasSuffix("/") ? String(request.url.path.dropLast()) : request.url.path
                if request.method == "GET", p.hasSuffix("/api2/ping") {
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"pong\"".utf8))
                }
                if request.method == "GET", p.hasSuffix("/api2/server-info") {
                    let json = try JSONSerialization.data(withJSONObject: ["version": "13.0.0"])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "POST", p.hasSuffix("/api2/repos") {
                    let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                    let name = URLComponents(string: "https://x?\(body)")?.queryItems?.first(where: { $0.name == "name" })?.value ?? "untitled folder"
                    let id = createdCount.withLock { c -> RepoID in
                        c += 1
                        return c == 1 ? newID : newID2
                    }
                    ownedLibs.withLock { $0[id] = name }
                    let json = try JSONSerialization.data(withJSONObject: ["repo_id": id.value])
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                if request.method == "POST", p.contains("/api2/repos/") {
                    let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                    if let renamed = URLComponents(string: "https://x?\(body)")?.queryItems?.first(where: { $0.name == "repo_name" })?.value {
                        for id in [newID, newID2] where p.hasSuffix("/api2/repos/\(id.value)") {
                            ownedLibs.withLock { $0[id] = renamed }
                        }
                    }
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"success\"".utf8))
                }
                if request.method == "DELETE", p.contains("/api2/repos/") {
                    deleteRequests.withLock { $0.append((request.method, request.url.absoluteString)) }
                    for id in [newID, newID2] where p.hasSuffix("/api2/repos/\(id.value)") {
                        ownedLibs.withLock { $0[id] = nil }
                    }
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("\"success\"".utf8))
                }
                if request.method == "GET", p.hasSuffix("/api2/repos") {
                    var list: [[String: Any]] = [
                        ["id": sharedID.value, "name": "Shared Lib", "type": "srepo", "permission": "rw", "encrypted": false],
                        ["id": roID.value, "name": "Read Only Lib", "type": "repo", "permission": "r", "encrypted": false],
                    ]
                    for (id, name) in ownedLibs.withLock({ $0 }) {
                        list.append(["id": id.value, "name": name, "type": "repo", "permission": "rw", "encrypted": false])
                    }
                    let json = try JSONSerialization.data(withJSONObject: list)
                    return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: json)
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }

        let transport = DeleteTransport(newID: newID, newID2: newID2, sharedID: sharedID, roID: roID)
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://example.invalid")!], transport: transport),
                                   transport: transport, accountToken: "tok")
        let store = try StateStore(path: nil)
        let engine = try await SyncEngine(client: client, store: store, deviceName: "TestMac")
        let changedCount = Mutex<Int>(0)
        await engine.setOnChange { changedCount.withLock { $0 += 1 } }
        _ = try await engine.refreshLibraries()

        // Capabilities: shared and read-only libraries must NOT have .delete or .trash.
        let sharedItem = try #require(await engine.item(.library(sharedID)))
        #expect(!sharedItem.capabilities.contains(.delete))
        #expect(!sharedItem.capabilities.contains(.trash))
        let roItem = try #require(await engine.item(.library(roID)))
        #expect(!roItem.capabilities.contains(.delete))
        #expect(!roItem.capabilities.contains(.trash))

        // Full Finder lifecycle: create("untitled folder") -> rename("A Whole New Library") -> Move to Trash.
        let created = try await engine.create(in: .root, name: "untitled folder", isDirectory: true, stagedFile: nil, mtime: nil)
        #expect(created.id == .library(newID))
        #expect(created.capabilities.contains(.delete))
        #expect(created.capabilities.contains(.trash))

        let renamed = try await engine.move(created.id, toParent: .root, newName: "A Whole New Library")
        #expect(renamed.filename == "A Whole New Library")

        let beforeDeleteChanges = changedCount.withLock { $0 }
        let trashed = try await engine.move(renamed.id, toParent: .trash, newName: renamed.filename)
        #expect(trashed.id == .library(newID))
        #expect(trashed.parent == .trash)
        #expect(await engine.item(.library(newID)) == nil)
        #expect(try await engine.children(of: .root).contains { $0.id == .library(newID) } == false)
        #expect(changedCount.withLock { $0 } > beforeDeleteChanges)

        // Direct delete (iOS Files / Delete Immediately) on a second created library.
        let created2 = try await engine.create(in: .root, name: "Temporary Library", isDirectory: true, stagedFile: nil, mtime: nil)
        #expect(created2.id == .library(newID2))
        let deleted2 = try await engine.delete(created2.id, baseContentVersion: nil)
        #expect(deleted2)
        #expect(await engine.item(.library(newID2)) == nil)
        #expect(try await engine.children(of: .root).contains { $0.id == .library(newID2) } == false)

        // Verify DELETE /api2/repos/<id>/ was called for both libraries.
        let reqs = transport.deleteRequests.withLock { $0 }
        #expect(reqs.count == 2)
        #expect(reqs[0].method == "DELETE" && reqs[0].path.hasSuffix("/api2/repos/\(newID.value)/"))
        #expect(reqs[1].method == "DELETE" && reqs[1].path.hasSuffix("/api2/repos/\(newID2.value)/"))

        // Deleting or trashing a shared or read-only library is rejected cleanly, with no HTTP DELETE sent.
        await #expect(throws: EngineError.self) {
            _ = try await engine.delete(.library(sharedID), baseContentVersion: nil)
        }
        await #expect(throws: EngineError.self) {
            _ = try await engine.move(.library(sharedID), toParent: .trash, newName: "Shared Lib")
        }
        await #expect(throws: EngineError.self) {
            _ = try await engine.delete(.library(roID), baseContentVersion: nil)
        }
        await #expect(throws: EngineError.self) {
            _ = try await engine.move(.library(roID), toParent: .trash, newName: "Read Only Lib")
        }
        #expect(transport.deleteRequests.withLock { $0 }.count == 2)
    }

    // 207: polls that fail back off.
    @Test func f207_pollBackoff() {
        let i = Duration.seconds(30)
        #expect(ChangeWatcher.pollDelay(i, push: false, failures: 0) == i)
        #expect(ChangeWatcher.pollDelay(i, push: false, failures: 1) == i * 2)
        #expect(ChangeWatcher.pollDelay(i, push: false, failures: 3) == i * 8)
        #expect(ChangeWatcher.pollDelay(i, push: false, failures: 40) == i * 16)
        #expect(ChangeWatcher.pollDelay(i, push: true, failures: 3) == i * 10)
    }

    // 126 nit: the launch argument -domainFormat.<id> 5 arrives as a string.
    @Test func f126_storedVersionFromALaunchArgument() {
        #expect(DomainFormat.storedVersion("5") == 5)
        #expect(DomainFormat.storedVersion(5) == 5)
        #expect(DomainFormat.storedVersion(NSNumber(value: 4)) == 4)
        #expect(DomainFormat.storedVersion("five") == nil)
        #expect(DomainFormat.storedVersion(nil) == nil)
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct Review2UXScratchTests {
    typealias R = ReviewScratchTests

    /// A library list with one made-up encrypted library added (the scratch server has none).
    static func withEncrypted(_ env: R.Env, id: String) {
        let inner = env.hooks.inner
        env.hooks.set(before: { r in
            guard r.method == "GET", r.url.path.hasSuffix("/api2/repos") || r.url.path.hasSuffix("/api2/repos/") else { return .pass }
            let real = try await inner.send(r)
            var list = (try JSONSerialization.jsonObject(with: real.body) as? [[String: Any]]) ?? []
            list.append(["id": id, "name": "Vault", "type": "repo", "permission": "rw", "encrypted": true])
            return .answer(HTTPResponse(status: 200, headers: real.headers, body: try JSONSerialization.data(withJSONObject: list)))
        })
    }

    // 199: an encrypted library's row can be marked resolved, and stays so; a hidden one has no row.
    @Test func f199_encryptedRowCanBeCleared() async throws {
        try await R.withEngine("r2-199") { env in
            let e = env.engine
            let vault = "99999999-8888-7777-6666-555555555555"
            Self.withEncrypted(env, id: vault)
            _ = try await e.refreshLibraries()
            env.hooks.clear()
            let row = try #require(try await e.needsALook().first { $0.kind == .encryptedLibrary && $0.id == "enc\(vault)" })
            try await e.dismiss(row)
            #expect(try await e.needsALook().contains { $0.kind == .encryptedLibrary && $0.id == "enc\(vault)" } == false)
            // a new engine on the same state remembers it
            let again = try await SyncEngine(client: env.client, store: try StateStore(path: env.dir.appendingPathComponent("state.db").path), deviceName: "Test Mac")
            Self.withEncrypted(env, id: vault)
            _ = try await again.refreshLibraries()
            env.hooks.clear()
            #expect(try await again.needsALook().contains { $0.kind == .encryptedLibrary && $0.id == "enc\(vault)" } == false)
            await again.shutdown()
            // hidden: no row in the first place
            let third = try await SyncEngine(client: env.client, store: try StateStore(path: nil), deviceName: "Test Mac")
            await third.setHiddenLibraries([RepoID(vault)!])
            Self.withEncrypted(env, id: vault)
            _ = try await third.refreshLibraries()
            env.hooks.clear()
            #expect(try await third.needsALook().contains { $0.kind == .encryptedLibrary && $0.id == "enc\(vault)" } == false)
            await third.shutdown()
        }
    }

    // 200, 201: a write the server refuses for good has one row (no second conflict row), with its reason;
    // 204: the status carries the journal summary; 203: the status writer hears every transition.
    @Test func f200_201_oneRowWithAReason() async throws {
        try await R.withEngine("r2-200") { env in
            let e = env.engine
            let heard = Mutex(0)
            await e.setOnJournalChange { heard.withLock { $0 += 1 } }
            let made = try await e.create(in: env.lib, name: "q.txt", isDirectory: false, stagedFile: try R.stage(env, Data("1".utf8)), mtime: nil)
            let afterCreate = heard.withLock { $0 }
            #expect(afterCreate >= 2) // sent, done
            env.hooks.set(before: { r in r.isUpload ? .answer(HTTPResponse(status: 403, body: Data("Permission denied".utf8))) : .pass })
            await #expect(throws: (any Error).self) {
                _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, Data("2".utf8)), mtime: nil)
            }
            env.hooks.clear()
            #expect(heard.withLock { $0 } > afterCreate)
            let look = try await e.needsALook()
            let rows = look.filter { $0.itemID == made.id.raw }
            #expect(rows.count == 1, "\(rows)")
            #expect(rows.first?.kind == .uploadFailed && rows.first?.detail == WriteFailure.readOnly.rawValue)
            #expect(try await e.store.openConflicts().isEmpty)
            let s = await e.statusSnapshot(accountID: "a", online: true, pushConnected: false, path: nil, lastSync: nil, active: 0)
            #expect(s.journal?.counts["failed"] == 1)
            #expect(s.journal?.entries.first?.reason == "readOnly")
        }
    }

    // 202: Don't Upload sticks: the system offering the same content again is answered "kept on this Mac",
    // with no upload; other content uploads as usual.
    @Test func f202_dontUploadIsHonoured() async throws {
        try await R.withEngine("r2-202") { env in
            let e = env.engine
            let made = try await e.create(in: env.lib, name: "d.txt", isDirectory: false, stagedFile: try R.stage(env, Data("1".utf8)), mtime: nil)
            env.hooks.set(before: { r in r.isUpload ? .answer(HTTPResponse(status: 403, body: Data())) : .pass })
            let v2 = Data("two".utf8)
            _ = try? await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, v2), mtime: nil)
            env.hooks.clear()
            let row = try #require(try await e.needsALook().first { $0.kind == .uploadFailed })
            try await e.dismiss(row) // Don't Upload
            let uploads = Mutex(0)
            env.hooks.set(before: { r in if r.isUpload { uploads.withLock { $0 += 1 } }; return .pass })
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, v2), mtime: nil)
            }
            #expect(uploads.withLock { $0 } == 0)
            #expect(try await e.needsALook().filter { $0.kind != .encryptedLibrary }.isEmpty)
            // a new edit is offered as usual
            let v3 = Data("three".utf8)
            _ = try await e.modifyContents(made.id, baseContentVersion: made.contentVersion, stagedFile: try R.stage(env, v3), mtime: nil)
            env.hooks.clear()
            #expect(try await R.content(env, "/d.txt") == v3)
        }
    }

    // 205: a new folder or a file at the root is refused; no library is made. A re-import's folder for an
    // existing library still merges (82).
    @Test func f205_nothingNewAtTheRoot() async throws {
        try await R.withEngine("r2-205") { env in
            let e = env.engine
            let name = "r2-205-new-\(UInt32.random(in: 0...UInt32.max))"
            await #expect(throws: EngineError.self) { _ = try await e.create(in: .root, name: name, isDirectory: true, stagedFile: nil, mtime: nil) }
            await #expect(throws: EngineError.self) { _ = try await e.create(in: .root, name: "loose.txt", isDirectory: false, stagedFile: try R.stage(env, Data("x".utf8)), mtime: nil) }
            #expect(try await env.other.libraries().contains { $0.name == name } == false)
            let lib = try #require(await e.libraries[env.repo])
            #expect(try await e.create(in: .root, name: lib.name, isDirectory: true, stagedFile: nil, mtime: nil).id == env.lib)
        }
    }

    // 206: a search does not load the tree of a library nobody opened. 207: only opened libraries are watched.
    @Test func f206_207_unopenedLibrariesCostNothing() async throws {
        try await R.withEngine("r2-206") { env in
            let e = env.engine
            let other = try await env.other.createLibrary(name: "r2-206-unopened-\(UInt32.random(in: 0...UInt32.max))")
            do {
                _ = try await env.other.upload(other, parentDir: "/", name: "needle-206.txt", source: DataSource(Data("n".utf8)), precondition: .mustNotExist)
                _ = try await R.put(env, "/", "needle-206-here.txt", Data("h".utf8))
                _ = try await e.sync(env.repo)
                _ = try await e.refreshLibraries()
                let hits = try await e.search("needle-206")
                #expect(try await e.store.anchor(other) == nil) // not synced by the search
                #expect(hits.allSatisfy { $0.repo == env.repo })
                let watched = await e.watchedLibraries()
                #expect(watched.contains(env.repo) && !watched.contains(other))
            } catch { try? await env.other.deleteLibrary(other); throw error }
            try await env.other.deleteLibrary(other)
        }
    }
}
