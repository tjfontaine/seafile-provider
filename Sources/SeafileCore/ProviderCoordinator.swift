import Foundation

/// Status of one active File Provider domain on this device.
public struct ProviderDomainStatus: Codable, Sendable, Equatable {
    public var domainID: String
    public var repoIDs: [String]
    public var state: String
    public var pendingUploads: Int
    public var pendingDownloads: Int

    public init(domainID: String, repoIDs: [String], state: String, pendingUploads: Int, pendingDownloads: Int) {
        self.domainID = domainID
        self.repoIDs = repoIDs
        self.state = state
        self.pendingUploads = pendingUploads
        self.pendingDownloads = pendingDownloads
    }

    enum CodingKeys: String, CodingKey {
        case domainID = "domain_id"
        case repoIDs = "repo_ids"
        case state
        case pendingUploads = "pending_uploads"
        case pendingDownloads = "pending_downloads"
    }
}

/// Read-only summary of a removable volume (SD card, external SSD) attached to this device.
public struct AttachedVolume: Codable, Sendable, Equatable {
    public var volumeID: String
    public var label: String
    public var bytesTotal: Int64
    public var bytesUsed: Int64
    public var readOnly: Bool
    public var cameraHints: [String]

    public init(volumeID: String, label: String, bytesTotal: Int64, bytesUsed: Int64,
                readOnly: Bool, cameraHints: [String]) {
        self.volumeID = volumeID
        self.label = label
        self.bytesTotal = bytesTotal
        self.bytesUsed = bytesUsed
        self.readOnly = readOnly
        self.cameraHints = cameraHints
    }

    enum CodingKeys: String, CodingKey {
        case volumeID = "volume_id"
        case label
        case bytesTotal = "bytes_total"
        case bytesUsed = "bytes_used"
        case readOnly = "read_only"
        case cameraHints = "camera_hints"
    }
}

/// Live summary of an active import running on this device.
public struct ActiveImportReport: Codable, Sendable, Equatable {
    public var opID: String
    public var repoID: String
    public var destination: String
    public var filesDone: Int
    public var filesTotal: Int
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var verifiedOnNAS: Int
    public var failed: Int
    public var safeToEjectCard: Bool

    public init(opID: String, repoID: String, destination: String, filesDone: Int, filesTotal: Int,
                bytesDone: Int64, bytesTotal: Int64, verifiedOnNAS: Int, failed: Int, safeToEjectCard: Bool) {
        self.opID = opID
        self.repoID = repoID
        self.destination = destination
        self.filesDone = filesDone
        self.filesTotal = filesTotal
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.verifiedOnNAS = verifiedOnNAS
        self.failed = failed
        self.safeToEjectCard = safeToEjectCard
    }

    enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case repoID = "repo_id"
        case destination
        case filesDone = "files_done"
        case filesTotal = "files_total"
        case bytesDone = "bytes_done"
        case bytesTotal = "bytes_total"
        case verifiedOnNAS = "verified_on_nas"
        case failed
        case safeToEjectCard = "safe_to_eject_card"
    }
}

/// Periodic heartbeat sent by Seafile.app to seafile-mcp's /providers/heartbeat endpoint.
public struct ProviderHeartbeat: Codable, Sendable, Equatable {
    public var deviceID: String
    public var displayName: String
    public var platform: String
    public var appVersion: String
    public var capabilities: [String]
    public var domains: [ProviderDomainStatus]
    public var volumes: [AttachedVolume]
    public var activeImports: [ActiveImportReport]

    public init(deviceID: String, displayName: String, platform: String, appVersion: String,
                capabilities: [String], domains: [ProviderDomainStatus], volumes: [AttachedVolume],
                activeImports: [ActiveImportReport]) {
        self.deviceID = deviceID
        self.displayName = displayName
        self.platform = platform
        self.appVersion = appVersion
        self.capabilities = capabilities
        self.domains = domains
        self.volumes = volumes
        self.activeImports = activeImports
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case displayName = "display_name"
        case platform
        case appVersion = "app_version"
        case capabilities
        case domains
        case volumes
        case activeImports = "active_imports"
    }
}

/// Minimal JSON value wrapper for heterogeneous provider command arguments.
public enum CoordJSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case null

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        self = .null
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }

    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
}

/// Command delivered by seafile-mcp in the heartbeat acknowledgement.
public struct ProviderCommand: Codable, Sendable, Equatable {
    public var commandID: String
    public var kind: String
    public var args: [String: CoordJSONValue]
    public var opID: String?

    enum CodingKeys: String, CodingKey {
        case commandID = "command_id"
        case kind
        case args
        case opID = "op_id"
    }
}

public struct HeartbeatAck: Codable, Sendable, Equatable {
    public var ok: Bool
    public var serverTime: String
    public var commands: [ProviderCommand]

    enum CodingKeys: String, CodingKey {
        case ok
        case serverTime = "server_time"
        case commands
    }
}

public struct CommandProgressReport: Codable, Sendable, Equatable {
    public var filesDone: Int
    public var filesTotal: Int
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var verifiedOnNAS: Int
    public var failed: Int

    public init(filesDone: Int, filesTotal: Int, bytesDone: Int64, bytesTotal: Int64, verifiedOnNAS: Int, failed: Int) {
        self.filesDone = filesDone
        self.filesTotal = filesTotal
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.verifiedOnNAS = verifiedOnNAS
        self.failed = failed
    }

    enum CodingKeys: String, CodingKey {
        case filesDone = "files_done"
        case filesTotal = "files_total"
        case bytesDone = "bytes_done"
        case bytesTotal = "bytes_total"
        case verifiedOnNAS = "verified_on_nas"
        case failed
    }
}

public struct CommandReportPayload: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case running, completed, failed, cancelled }
    public var deviceID: String
    public var status: Status
    public var progress: CommandProgressReport?
    public var result: [String: String]?
    public var error: String?

    public init(deviceID: String, status: Status, progress: CommandProgressReport? = nil,
                result: [String: String]? = nil, error: String? = nil) {
        self.deviceID = deviceID
        self.status = status
        self.progress = progress
        self.result = result
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case status
        case progress
        case result
        case error
    }
}

/// Ingest directives routed out of heartbeat commands for ImportController / ImportRunner.
public enum ProviderIngestDirective: Sendable, Equatable {
    case start(commandID: String, opID: String?, volumeID: String, sourcePath: String, destRepoID: String, destPath: String)
    case cancel(commandID: String, targetCommandID: String)
}

/// Read-only scanner for attached removable volumes (e.g. /Volumes on macOS).
public enum VolumeScanner {
    private static let hintPaths = ["DCIM", "PRIVATE/M4ROOT", "CLIP", "AVCHD", "CANONMSC"]

    public static func scan(root: URL) throws -> [AttachedVolume] {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: root.path).sorted()
        var out: [AttachedVolume] = []
        let isMacSystemVolumes = root.standardizedFileURL.path == "/Volumes"
        for name in names {
            if name.hasPrefix(".") { continue }
            let url = root.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard (attrs[.type] as? FileAttributeType) == .typeDirectory else { continue }
            #if os(macOS)
            if isMacSystemVolumes {
                let vals = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsBrowsableKey])
                if vals?.volumeIsInternal == true || vals?.volumeIsBrowsable == false {
                    continue
                }
            }
            #endif
            var hints: [String] = []
            for h in hintPaths {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.appendingPathComponent(h).path, isDirectory: &isDir), isDir.boolValue {
                    hints.append(h)
                }
            }
            let fsAttrs = try? fm.attributesOfFileSystem(forPath: url.path)
            let total = (fsAttrs?[.systemSize] as? NSNumber)?.int64Value ?? 0
            let free = (fsAttrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            let used = max(0, total - free)
            out.append(AttachedVolume(
                volumeID: url.path,
                label: name,
                bytesTotal: total,
                bytesUsed: used,
                readOnly: !fm.isWritableFile(atPath: url.path),
                cameraHints: hints
            ))
        }
        return out
    }
}

/// Routes commands received from seafile-mcp into the File Provider CommandInbox or ingest directives.
public enum ProviderCommandRouter {
    public static func route(_ commands: [ProviderCommand], inbox: CommandInbox) throws -> [ProviderIngestDirective] {
        var directives: [ProviderIngestDirective] = []
        for cmd in commands {
            switch cmd.kind {
            case "sync_now":
                try inbox.post(.syncNow)
            case "refresh_libraries":
                try inbox.post(.refreshLibraries)
            case "sync_library":
                if let rid = cmd.args["repo_id"]?.stringValue, !rid.isEmpty {
                    try inbox.post(.syncLibrary(rid))
                }
            case "set_pinned":
                if let itemID = cmd.args["item_id"]?.stringValue, !itemID.isEmpty {
                    try inbox.post(.setPinned(itemID: itemID, pinned: cmd.args["pinned"]?.boolValue ?? true))
                }
            case "ingest.start":
                if let vol = cmd.args["volume_id"]?.stringValue,
                   let repo = cmd.args["dest_repo_id"]?.stringValue,
                   let dest = cmd.args["dest_path"]?.stringValue {
                    directives.append(.start(
                        commandID: cmd.commandID,
                        opID: cmd.opID,
                        volumeID: vol,
                        sourcePath: cmd.args["source_path"]?.stringValue ?? "/",
                        destRepoID: repo,
                        destPath: dest
                    ))
                }
            case "ingest.cancel":
                if let target = cmd.args["target_command_id"]?.stringValue {
                    directives.append(.cancel(commandID: cmd.commandID, targetCommandID: target))
                }
            default:
                break
            }
        }
        return directives
    }
}

/// Authenticated HTTP client talking to seafile-mcp's /providers/* coordination endpoints.
public struct ProviderCoordinator: Sendable {
    public let baseURL: URL
    public let token: String
    public let transport: any HTTPTransport

    public init(baseURL: URL, token: String, transport: any HTTPTransport) {
        self.baseURL = baseURL
        self.token = token
        self.transport = transport
    }

    public func sendHeartbeat(_ heartbeat: ProviderHeartbeat) async throws -> HeartbeatAck {
        let url = baseURL.appendingPathComponent("providers/heartbeat")
        let body = try JSONEncoder().encode(heartbeat)
        let req = HTTPRequest(
            method: "POST",
            url: url,
            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
            body: body,
            timeout: 15
        )
        let resp = try await transport.send(req)
        guard (200..<300).contains(resp.status) else {
            throw SeafileError.server(status: resp.status, body: "provider heartbeat failed")
        }
        return try JSONDecoder().decode(HeartbeatAck.self, from: resp.body)
    }

    public func reportCommand(commandID: String, payload: CommandReportPayload) async throws {
        let url = baseURL.appendingPathComponent("providers/commands/\(commandID)/report")
        let body = try JSONEncoder().encode(payload)
        let req = HTTPRequest(
            method: "POST",
            url: url,
            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
            body: body,
            timeout: 15
        )
        let resp = try await transport.send(req)
        guard (200..<300).contains(resp.status) else {
            throw SeafileError.server(status: resp.status, body: "provider command report failed")
        }
    }
}
