import Foundation
import Testing
@testable import SeafileCore

private actor MockCoordTransport: HTTPTransport {
    var requests: [HTTPRequest] = []
    var responses: [HTTPResponse] = []

    func enqueue(_ response: HTTPResponse) { responses.append(response) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { return HTTPResponse(status: 500) }
        return responses.removeFirst()
    }
}

@Suite("ProviderCoordinatorTests")
struct ProviderCoordinatorTests {
    @Test func volumeScannerDetectsCameraCardsAndSkipsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-vol-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let card = root.appendingPathComponent("EOS_DIGITAL")
        try FileManager.default.createDirectory(at: card.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1024).write(to: card.appendingPathComponent("DCIM/IMG_0001.CR3"))

        let sony = root.appendingPathComponent("SONY_A7")
        try FileManager.default.createDirectory(at: sony.appendingPathComponent("PRIVATE/M4ROOT"), withIntermediateDirectories: true)

        // Symlink (like /Volumes/Macintosh HD -> /) must be ignored
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Macintosh HD"), withDestinationURL: root)

        let vols = try VolumeScanner.scan(root: root)
        #expect(vols.map(\.label) == ["EOS_DIGITAL", "SONY_A7"])
        #expect(vols[0].cameraHints == ["DCIM"])
        #expect(vols[1].cameraHints == ["PRIVATE/M4ROOT"])
    }

    @Test func heartbeatSendsAuthAndRoutesCommandsToInboxAndIngest() async throws {
        let transport = MockCoordTransport()
        let ackJSON = """
        {
          "ok": true,
          "server_time": "2026-12-27T23:50:00Z",
          "commands": [
            {"command_id": "cmd_1", "kind": "sync_library", "args": {"repo_id": "11111111-2222-3333-4444-555555555555"}, "op_id": null},
            {"command_id": "cmd_2", "kind": "set_pinned", "args": {"item_id": "item-9", "pinned": true}, "op_id": null},
            {"command_id": "cmd_3", "kind": "ingest.start", "args": {"volume_id": "vol-1", "source_path": "/DCIM", "dest_repo_id": "11111111-2222-3333-4444-555555555555", "dest_path": "/Originals"}, "op_id": "op_99"}
          ]
        }
        """
        await transport.enqueue(HTTPResponse(status: 200, body: Data(ackJSON.utf8)))
        await transport.enqueue(HTTPResponse(status: 200, body: Data(#"{"command_id":"cmd_3","status":"completed","safe_to_eject_card":true}"#.utf8)))

        let coord = ProviderCoordinator(baseURL: URL(string: "https://seafile-mcp.test")!, token: "tok123", transport: transport)
        let hb = ProviderHeartbeat(
            deviceID: "emily-mac",
            displayName: "Emily's MacBook Pro",
            platform: "macOS",
            appVersion: "0.1.0 (13)",
            capabilities: ["ingest", "sync_signal", "volumes"],
            domains: [ProviderDomainStatus(domainID: "prod", repoIDs: ["11111111-2222-3333-4444-555555555555"], state: "idle", pendingUploads: 0, pendingDownloads: 0)],
            volumes: [AttachedVolume(volumeID: "vol-1", label: "EOS_DIGITAL", bytesTotal: 512_000_000_000, bytesUsed: 100_000_000_000, readOnly: true, cameraHints: ["DCIM"])],
            activeImports: []
        )
        let ack = try await coord.sendHeartbeat(hb)
        #expect(ack.ok)
        #expect(ack.commands.count == 3)

        // Route commands into real CommandInbox + ingest directives
        let inboxDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inboxDir) }
        let inbox = CommandInbox(directory: inboxDir, accountID: "emily-acct")

        let directives = try ProviderCommandRouter.route(ack.commands, inbox: inbox)
        let drained = inbox.drain()
        #expect(drained == [
            .syncLibrary("11111111-2222-3333-4444-555555555555"),
            .setPinned(itemID: "item-9", pinned: true),
        ])
        #expect(directives.count == 1)
        #expect(directives[0] == .start(
            commandID: "cmd_3",
            opID: "op_99",
            volumeID: "vol-1",
            sourcePath: "/DCIM",
            destRepoID: "11111111-2222-3333-4444-555555555555",
            destPath: "/Originals"
        ))

        // Report verified completion back to coordinator
        try await coord.reportCommand(
            commandID: "cmd_3",
            payload: CommandReportPayload(
                deviceID: "emily-mac",
                status: .completed,
                progress: CommandProgressReport(filesDone: 10, filesTotal: 10, bytesDone: 1000, bytesTotal: 1000, verifiedOnNAS: 10, failed: 0),
                error: nil
            )
        )

        let reqs = await transport.requests
        #expect(reqs.count == 2)
        #expect(reqs[0].url.path == "/providers/heartbeat")
        #expect(reqs[0].headers["Authorization"] == "Bearer tok123")
        #expect(reqs[1].url.path == "/providers/commands/cmd_3/report")
    }
}
