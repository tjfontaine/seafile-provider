import Foundation

/// Per-account local File Provider status returned by `seafile_local_status`.
public struct LocalAccountSummary: Codable, Sendable, Equatable {
    public var accountID: String
    public var displayName: String
    public var paused: Bool
    public var state: String
    public var pendingUploads: Int
    public var pendingDownloads: Int
    public var domains: [String]

    public init(accountID: String, displayName: String, paused: Bool, state: String,
                pendingUploads: Int, pendingDownloads: Int, domains: [String]) {
        self.accountID = accountID
        self.displayName = displayName
        self.paused = paused
        self.state = state
        self.pendingUploads = pendingUploads
        self.pendingDownloads = pendingDownloads
        self.domains = domains
    }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case paused
        case state
        case pendingUploads = "pending_uploads"
        case pendingDownloads = "pending_downloads"
        case domains
    }
}

/// Bridge implemented by AppModel (macOS) and fakes (tests) for the local MCP server.
public protocol LocalMCPBackend: Sendable {
    func accountSummaries() async -> [LocalAccountSummary]
    func attachedVolumes() async -> [AttachedVolume]
    func activeImports() async -> [ActiveImportReport]
    func sendCommand(accountID: String, command: AppCommand) async throws
    func cancelImport(opID: String) async -> Bool
}

public struct LocalHTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = ["Content-Type": "application/json"], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Pure-Swift loopback MCP 2026-07-28 handler for Seafile.app (non-overlapping `seafile_local_*` tools + SEP-3415 events).
public actor LocalMCPHandler {
    private struct EventRecord {
        var seq: Int
        var eventID: String
        var name: String
        var timestamp: String
        var data: [String: String]
    }

    private let token: String
    private let backend: any LocalMCPBackend
    private var seq = 0
    private var events: [EventRecord] = []
    private let maxEvents = 256

    public init(token: String, backend: any LocalMCPBackend) {
        self.token = token
        self.backend = backend
    }

    public func emitEvent(name: String, data: [String: String]) {
        seq += 1
        let iso = ISO8601DateFormatter().string(from: Date())
        events.append(EventRecord(seq: seq, eventID: "evt_\(UUID().uuidString.lowercased())", name: name, timestamp: iso, data: data))
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
    }

    public func handleHTTP(method: String, path: String, headers: [String: String], body: Data) async -> LocalHTTPResponse {
        let low = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        guard Self.isLoopbackHost(low["host"]) else {
            return Self.jsonError(status: 403, message: "forbidden host")
        }
        if path == "/healthz" && method == "GET" {
            return LocalHTTPResponse(status: 200, body: Data(#"{"ok":true,"app":"seafile-local-mcp"}"#.utf8))
        }
        guard Self.constantTimeEqual(Self.bearerToken(low["authorization"]), token) else {
            return Self.jsonError(status: 401, message: "invalid or missing bearer token")
        }
        guard path == "/mcp" && method == "POST" else {
            return Self.jsonError(status: 404, message: "not found")
        }
        guard let req = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rpcMethod = req["method"] as? String else {
            return Self.jsonError(status: 400, message: "malformed JSON-RPC request")
        }
        let reqID = req["id"]
        if reqID == nil {
            return LocalHTTPResponse(status: 202, body: Data())
        }
        let params = (req["params"] as? [String: Any]) ?? [:]
        switch rpcMethod {
        case "initialize":
            let requestedVersion = (params["protocolVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "2026-07-28"
            return Self.rpcResult(id: reqID, result: [
                "protocolVersion": requestedVersion,
                "serverInfo": ["name": "seafile-local", "version": "0.1.0"],
                "capabilities": [
                    "tools": [:],
                    "extensions": [
                        "io.modelcontextprotocol/events": [:],
                    ],
                ],
                "instructions": "Local Seafile File Provider tools on this Mac: local sync state, attached SD cards/volumes, local import progress, and signaling the Finder File Provider.",
            ])
        case "tools/list":
            return Self.rpcResult(id: reqID, result: ["tools": Self.toolDefinitions()])
        case "tools/call":
            return await handleToolCall(id: reqID, params: params)
        case "events/list":
            return Self.rpcResult(id: reqID, result: [
                "resultType": "complete",
                "events": Self.eventDefinitions(),
            ])
        case "events/poll":
            return handleEventsPoll(id: reqID, params: params)
        default:
            return Self.rpcError(id: reqID, code: -32601, message: "method not found: \(rpcMethod)")
        }
    }

    private func handleToolCall(id: Any?, params: [String: Any]) async -> LocalHTTPResponse {
        guard let name = params["name"] as? String else {
            return Self.rpcError(id: id, code: -32602, message: "missing tool name")
        }
        let args = (params["arguments"] as? [String: Any]) ?? [:]
        do {
            let text: String
            switch name {
            case "seafile_local_status":
                let rows = await backend.accountSummaries()
                text = try Self.encodeJSON(["accounts": rows])
            case "seafile_local_volumes":
                let vols = await backend.attachedVolumes()
                text = try Self.encodeJSON(["volumes": vols])
            case "seafile_local_imports":
                let imps = await backend.activeImports()
                text = try Self.encodeJSON(["imports": imps])
            case "seafile_local_sync":
                guard let acct = args["account_id"] as? String, !acct.isEmpty,
                      let action = args["action"] as? String else {
                    return Self.toolError(id: id, message: "account_id and action are required")
                }
                let cmd: AppCommand
                switch action {
                case "sync_now":
                    cmd = .syncNow
                case "refresh_libraries":
                    cmd = .refreshLibraries
                case "sync_library":
                    guard let rid = args["repo_id"] as? String, !rid.isEmpty else {
                        return Self.toolError(id: id, message: "sync_library requires repo_id")
                    }
                    cmd = .syncLibrary(rid)
                case "set_pinned":
                    guard let itemID = args["item_id"] as? String, !itemID.isEmpty else {
                        return Self.toolError(id: id, message: "set_pinned requires item_id")
                    }
                    cmd = .setPinned(itemID: itemID, pinned: (args["pinned"] as? Bool) ?? true)
                default:
                    return Self.toolError(id: id, message: "action must be sync_now, sync_library, refresh_libraries, or set_pinned")
                }
                try await backend.sendCommand(accountID: acct, command: cmd)
                text = try Self.encodeJSON(["ok": true, "account_id": acct, "action": action])
            case "seafile_local_ingest_cancel":
                guard let opID = args["op_id"] as? String, !opID.isEmpty else {
                    return Self.toolError(id: id, message: "op_id is required")
                }
                let ok = await backend.cancelImport(opID: opID)
                text = try Self.encodeJSON(["op_id": opID, "cancelled": ok])
            default:
                return Self.toolError(id: id, message: "unknown tool: \(name)")
            }
            return Self.rpcResult(id: id, result: [
                "content": [["type": "text", "text": text]],
                "isError": false,
            ])
        } catch {
            return Self.toolError(id: id, message: "local tool failed: \(error.localizedDescription)")
        }
    }

    private func handleEventsPoll(id: Any?, params: [String: Any]) -> LocalHTTPResponse {
        let wantName = params["name"] as? String
        let cursor = params["cursor"] as? String
        var after = 0
        if let cursor, cursor.hasPrefix("seq:"), let n = Int(cursor.dropFirst(4)) {
            after = n
        }
        let oldest = events.first?.seq ?? 0
        let truncated = after > 0 && oldest > 0 && after < oldest - 1
        let matched = events.filter { rec in
            if rec.seq <= after { return false }
            if let wantName, !wantName.isEmpty, rec.name != wantName { return false }
            return true
        }
        let outCursor = events.last.map { "seq:\($0.seq)" } ?? cursor
        let rows: [[String: Any]] = matched.map { rec in
            [
                "eventId": rec.eventID,
                "name": rec.name,
                "timestamp": rec.timestamp,
                "data": rec.data,
                "cursor": "seq:\(rec.seq)",
            ]
        }
        var res: [String: Any] = [
            "resultType": "complete",
            "events": rows,
            "truncated": truncated,
        ]
        if let outCursor { res["cursor"] = outCursor }
        return Self.rpcResult(id: id, result: res)
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let raw = host?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return false }
        let name = raw.split(separator: ":").first.map(String.init) ?? ""
        return name == "127.0.0.1" || name == "localhost"
    }

    private static func bearerToken(_ header: String?) -> String? {
        guard let h = header?.trimmingCharacters(in: .whitespaces) else { return nil }
        let parts = h.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1]).trimmingCharacters(in: .whitespaces)
    }

    private static func constantTimeEqual(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func encodeJSON(_ dict: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonError(status: Int, message: String) -> LocalHTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
        return LocalHTTPResponse(status: status, body: body)
    }

    private static func rpcResult(id: Any?, result: [String: Any]) -> LocalHTTPResponse {
        var payload: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { payload["id"] = id }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return LocalHTTPResponse(status: 200, body: body)
    }

    private static func rpcError(id: Any?, code: Int, message: String) -> LocalHTTPResponse {
        var payload: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        if let id { payload["id"] = id }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return LocalHTTPResponse(status: 200, body: body)
    }

    private static func toolError(id: Any?, message: String) -> LocalHTTPResponse {
        rpcResult(id: id, result: [
            "content": [["type": "text", "text": message]],
            "isError": true,
        ])
    }

    private static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "seafile_local_status",
                "description": "Inspect this Mac's Seafile File Provider accounts, sync state, pause state, and pending uploads/downloads.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
            ],
            [
                "name": "seafile_local_volumes",
                "description": "List removable volumes (SD cards, external SSDs) currently visible to this Mac along with camera-folder hints (DCIM, PRIVATE/M4ROOT).",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
            ],
            [
                "name": "seafile_local_imports",
                "description": "Inspect active and recent Seafile imports running on this Mac, including file/byte progress and safe_to_eject_card.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
            ],
            [
                "name": "seafile_local_sync",
                "description": "Signal this Mac's File Provider extension via CommandInbox (sync_now, sync_library, refresh_libraries, or set_pinned).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "account_id": ["type": "string"],
                        "action": ["type": "string", "enum": ["sync_now", "sync_library", "refresh_libraries", "set_pinned"]],
                        "repo_id": ["type": "string"],
                        "item_id": ["type": "string"],
                        "pinned": ["type": "boolean"],
                    ],
                    "required": ["account_id", "action"],
                    "additionalProperties": false,
                ],
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
            ],
            [
                "name": "seafile_local_ingest_cancel",
                "description": "Cancel an in-progress local import job on this Mac by op_id.",
                "inputSchema": [
                    "type": "object",
                    "properties": ["op_id": ["type": "string"]],
                    "required": ["op_id"],
                    "additionalProperties": false,
                ],
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
            ],
        ]
    }

    private static func eventDefinitions() -> [[String: Any]] {
        [
            [
                "name": "seafile.local.volume.attached",
                "description": "A removable volume or SD card became visible on this Mac.",
                "deliveryModes": ["poll"],
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "payloadSchema": ["type": "object", "properties": ["label": ["type": "string"]], "required": ["label"]],
            ],
            [
                "name": "seafile.local.import.completed",
                "description": "A local Seafile import finished on this Mac.",
                "deliveryModes": ["poll"],
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "payloadSchema": ["type": "object", "properties": ["op_id": ["type": "string"], "safe_to_eject_card": ["type": "string"]], "required": ["op_id"]],
            ],
        ]
    }
}
