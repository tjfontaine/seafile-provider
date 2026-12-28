import Foundation
import Testing
@testable import SeafileCore

private actor FakeLocalBackend: LocalMCPBackend {
    var statuses: [LocalAccountSummary] = [
        LocalAccountSummary(
            accountID: "acct-1",
            displayName: "Emily",
            paused: false,
            state: "idle",
            pendingUploads: 0,
            pendingDownloads: 0,
            domains: ["11111111-2222-3333-4444-555555555555"]
        )
    ]
    var volumes: [AttachedVolume] = [
        AttachedVolume(
            volumeID: "/Volumes/EOS_DIGITAL",
            label: "EOS_DIGITAL",
            bytesTotal: 512_000_000_000,
            bytesUsed: 120_000_000_000,
            readOnly: true,
            cameraHints: ["DCIM"]
        )
    ]
    var imports: [ActiveImportReport] = [
        ActiveImportReport(
            opID: "imp-1",
            repoID: "11111111-2222-3333-4444-555555555555",
            destination: "/Originals/Card01",
            filesDone: 10,
            filesTotal: 10,
            bytesDone: 50_000_000,
            bytesTotal: 50_000_000,
            verifiedOnNAS: 10,
            failed: 0,
            safeToEjectCard: true
        )
    ]
    var postedCommands: [(accountID: String, command: AppCommand)] = []
    var cancelledImports: [String] = []

    func accountSummaries() async -> [LocalAccountSummary] { statuses }
    func attachedVolumes() async -> [AttachedVolume] { volumes }
    func activeImports() async -> [ActiveImportReport] { imports }
    func sendCommand(accountID: String, command: AppCommand) async throws {
        postedCommands.append((accountID, command))
    }
    func cancelImport(opID: String) async -> Bool {
        cancelledImports.append(opID)
        return imports.contains { $0.opID == opID }
    }
}

@Suite("LocalMCPServerTests")
struct LocalMCPServerTests {
    @Test func rejectsBadTokenOrForeignHost() async throws {
        let backend = FakeLocalBackend()
        let handler = LocalMCPHandler(token: "secret-local-token", backend: backend)

        let badAuth = await handler.handleHTTP(
            method: "POST", path: "/mcp",
            headers: ["host": "127.0.0.1:8765", "authorization": "Bearer wrong"],
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        )
        #expect(badAuth.status == 401)

        let badHost = await handler.handleHTTP(
            method: "POST", path: "/mcp",
            headers: ["host": "evil.example.com", "authorization": "Bearer secret-local-token"],
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        )
        #expect(badHost.status == 403)
    }

    @Test func initializeToolsListAndCallsWorkEndToEnd() async throws {
        let backend = FakeLocalBackend()
        let handler = LocalMCPHandler(token: "tok", backend: backend)
        let headers = ["host": "127.0.0.1:9999", "authorization": "Bearer tok"]

        // 1. initialize
        let initResp = await handler.handleHTTP(
            method: "POST", path: "/mcp", headers: headers,
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        )
        #expect(initResp.status == 200)
        let initObj = try JSONSerialization.jsonObject(with: initResp.body) as? [String: Any]
        let initRes = initObj?["result"] as? [String: Any]
        #expect(initRes?["protocolVersion"] as? String == "2026-07-28")

        // 2. tools/list
        let listResp = await handler.handleHTTP(
            method: "POST", path: "/mcp", headers: headers,
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        )
        let listObj = try JSONSerialization.jsonObject(with: listResp.body) as? [String: Any]
        let tools = ((listObj?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names == [
            "seafile_local_status",
            "seafile_local_volumes",
            "seafile_local_imports",
            "seafile_local_sync",
            "seafile_local_ingest_cancel",
        ])

        // 3. tools/call seafile_local_volumes
        let volResp = await handler.handleHTTP(
            method: "POST", path: "/mcp", headers: headers,
            body: Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"seafile_local_volumes","arguments":{}}}"#.utf8)
        )
        #expect(volResp.status == 200)
        #expect(String(decoding: volResp.body, as: UTF8.self).contains("EOS_DIGITAL"))

        // 4. tools/call seafile_local_sync -> posts AppCommand
        let syncResp = await handler.handleHTTP(
            method: "POST", path: "/mcp", headers: headers,
            body: Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"seafile_local_sync","arguments":{"account_id":"acct-1","action":"sync_library","repo_id":"11111111-2222-3333-4444-555555555555"}}}"#.utf8)
        )
        #expect(syncResp.status == 200)
        let cmds = await backend.postedCommands
        #expect(cmds.count == 1)
        #expect(cmds[0].command == .syncLibrary("11111111-2222-3333-4444-555555555555"))

        // 5. events/list + events/poll (SEP-3415)
        await handler.emitEvent(name: "seafile.local.volume.attached", data: ["label": "EOS_DIGITAL"])
        let pollResp = await handler.handleHTTP(
            method: "POST", path: "/mcp", headers: headers,
            body: Data(#"{"jsonrpc":"2.0","id":5,"method":"events/poll","params":{"name":"seafile.local.volume.attached"}}"#.utf8)
        )
        #expect(pollResp.status == 200)
        let pollObj = try JSONSerialization.jsonObject(with: pollResp.body) as? [String: Any]
        let events = ((pollObj?["result"] as? [String: Any])?["events"] as? [[String: Any]]) ?? []
        #expect(events.count == 1)
    }
}
