#if os(macOS) && canImport(Network)
import Network
#endif

/// Bridges AppModel (MainActor) to SeafileCore's LocalMCPHandler and serves it over 127.0.0.1 on macOS.
final class LocalMCPHost: @unchecked Sendable {
    private final class Bridge: LocalMCPBackend, @unchecked Sendable {
        weak var model: AppModel?
        init(model: AppModel) { self.model = model }

        func accountSummaries() async -> [LocalAccountSummary] {
            await MainActor.run {
                guard let model else { return [] }
                return model.accounts.map { acct in
                    let st = model.status[acct.id]
                    return LocalAccountSummary(
                        accountID: acct.id,
                        displayName: acct.displayName,
                        paused: model.paused,
                        state: st?.state.rawValue ?? "unknown",
                        pendingUploads: st?.pendingUploads ?? 0,
                        pendingDownloads: st?.activeTransfers ?? 0,
                        domains: [acct.id]
                    )
                }
            }
        }

        func attachedVolumes() async -> [AttachedVolume] {
            #if os(macOS)
            return (try? VolumeScanner.scan(root: URL(fileURLWithPath: "/Volumes"))) ?? []
            #else
            return []
            #endif
        }

        func activeImports() async -> [ActiveImportReport] {
            await MainActor.run {
                #if os(macOS) || os(Linux)
                guard let model else { return [] }
                return model.imports.jobs.map { job in
                    let done = job.outcome == .completed
                    let safe = done && job.failed == 0 && job.filesDone >= job.filesTotal
                    return ActiveImportReport(
                        opID: job.id,
                        repoID: job.repo,
                        destination: job.destination,
                        filesDone: job.filesDone,
                        filesTotal: job.filesTotal,
                        bytesDone: job.bytesDone,
                        bytesTotal: job.bytesTotal,
                        verifiedOnNAS: done && job.failed == 0 ? job.filesDone : 0,
                        failed: job.failed,
                        safeToEjectCard: safe
                    )
                }
                #else
                return []
                #endif
            }
        }

        func sendCommand(accountID: String, command: AppCommand) async throws {
            let seal = await MainActor.run { AppGroup.seal }
            let inbox = CommandInbox(directory: AppGroup.container, accountID: accountID, seal: seal)
            try inbox.post(command)
            await MainActor.run {
                guard let acct = model?.accounts.first(where: { $0.id == accountID }) else { return }
                Task { await DomainController.signal(acct) }
            }
        }

        func cancelImport(opID: String) async -> Bool {
            await MainActor.run {
                #if os(macOS) || os(Linux)
                guard let model, model.imports.jobs.contains(where: { $0.id == opID && $0.isRunning }) else { return false }
                model.imports.cancel(opID)
                return true
                #else
                return false
                #endif
            }
        }
    }

    let handler: LocalMCPHandler
    private let token: String
    private let bridge: Bridge
    #if os(macOS) && canImport(Network)
    private var listener: NWListener?
    private var heartbeatTask: Task<Void, Never>?
    private let queue = DispatchQueue(label: "seafile.local-mcp")
    #endif

    @MainActor
    init(model: AppModel) {
        let tok = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.token = tok
        let b = Bridge(model: model)
        self.bridge = b
        self.handler = LocalMCPHandler(token: tok, backend: b)
    }

    func notifyImportEnded(_ job: ImportJob) {
        let safe = (job.outcome == .completed && job.failed == 0 && job.filesDone >= job.filesTotal)
        Task {
            await handler.emitEvent(name: "seafile.local.import.completed", data: [
                "op_id": job.id,
                "repo_id": job.repo,
                "safe_to_eject_card": safe ? "true" : "false",
            ])
        }
    }

    func start() {
        #if os(macOS) && canImport(Network)
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { return }
        self.listener = listener
        let tok = self.token
        let h = self.handler
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                Self.writeDiscovery(port: port, token: tok)
            }
        }
        listener.newConnectionHandler = { conn in
            Self.serve(conn, handler: h, queue: self.queue)
        }
        listener.start(queue: queue)
        startHeartbeatLoop()
        #endif
    }

    func stop() {
        #if os(macOS) && canImport(Network)
        heartbeatTask?.cancel()
        heartbeatTask = nil
        listener?.cancel()
        listener = nil
        #endif
    }

    #if os(macOS) && canImport(Network)
    private func startHeartbeatLoop() {
        guard heartbeatTask == nil else { return }
        let b = self.bridge
        heartbeatTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            while !Task.isCancelled {
                await Self.sendHeartbeatsOnce(bridge: b)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private struct HeartbeatTarget: Sendable {
        let account: AccountConfig
        let token: String
        let state: String
        let pendingUploads: Int
        let pendingDownloads: Int
        let imports: [ActiveImportReport]
        let seal: ConfigSeal?
    }

    private static func sendHeartbeatsOnce(bridge: Bridge) async {
        let targets: [HeartbeatTarget] = await MainActor.run {
            guard let model = bridge.model else { return [] }
            let creds = KeychainCredentialStore()
            let seal = AppGroup.seal
            let allImports: [ActiveImportReport] = model.imports.jobs.map { job in
                let done = job.outcome == .completed
                let safe = done && job.failed == 0 && job.filesDone >= job.filesTotal
                return ActiveImportReport(
                    opID: job.id,
                    repoID: job.repo,
                    destination: job.destination,
                    filesDone: job.filesDone,
                    filesTotal: job.filesTotal,
                    bytesDone: job.bytesDone,
                    bytesTotal: job.bytesTotal,
                    verifiedOnNAS: done && job.failed == 0 ? job.filesDone : 0,
                    failed: job.failed,
                    safeToEjectCard: safe
                )
            }
            return model.accounts.compactMap { acct in
                guard let tok = (try? creds.read(acct.credentialKey)) ?? nil, !tok.isEmpty else { return nil }
                let st = model.status[acct.id]
                return HeartbeatTarget(
                    account: acct,
                    token: tok,
                    state: st?.state.rawValue ?? "idle",
                    pendingUploads: st?.pendingUploads ?? 0,
                    pendingDownloads: st?.activeTransfers ?? 0,
                    imports: allImports,
                    seal: seal
                )
            }
        }
        guard !targets.isEmpty else { return }
        let volumes = (try? VolumeScanner.scan(root: URL(fileURLWithPath: "/Volumes"))) ?? []
        let appVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0.1.0"
        let hostName = Host.current().localizedName ?? "Mac"
        let transport = URLSessionTransport()

        for t in targets {
            let hidden = Set(t.account.hiddenLibraries)
            let repoIDs: [String]
            if let libs = await MainActor.run(body: { bridge.model }) {
                let loaded = await libs.libraries(for: t.account, writableOnly: false)
                repoIDs = loaded.filter { !hidden.contains($0.id.value) }.map(\.id.value).sorted()
            } else {
                repoIDs = []
            }
            let deviceID = "\(t.account.id):\(t.account.deviceName.isEmpty ? hostName : t.account.deviceName)"
            let display = t.account.deviceName.isEmpty ? hostName : t.account.deviceName
            let hb = ProviderHeartbeat(
                deviceID: deviceID,
                displayName: display,
                platform: "macOS",
                appVersion: appVer,
                capabilities: ["ingest", "sync_signal", "volumes", "local_mcp"],
                domains: [ProviderDomainStatus(
                    domainID: t.account.id,
                    repoIDs: repoIDs,
                    state: t.state,
                    pendingUploads: t.pendingUploads,
                    pendingDownloads: t.pendingDownloads
                )],
                volumes: volumes,
                activeImports: t.imports
            )
            let coord = ProviderCoordinator(baseURL: t.account.primaryURL, token: t.token, transport: transport)
            guard let ack = try? await coord.sendHeartbeat(hb) else { continue }
            guard !ack.commands.isEmpty else { continue }
            let inbox = CommandInbox(directory: AppGroup.container, accountID: t.account.id, seal: t.seal)
            _ = try? ProviderCommandRouter.route(ack.commands, inbox: inbox)
            let acct = t.account
            await MainActor.run {
                _ = Task { await DomainController.signal(acct) }
            }
            try? await Task.sleep(for: .seconds(2))
            let after = await MainActor.run { () -> (String, Int, Int) in
                let st = bridge.model?.status[acct.id]
                return (st?.state.rawValue ?? t.state, st?.pendingUploads ?? 0, st?.activeTransfers ?? 0)
            }
            for cmd in ack.commands where cmd.kind != "ingest.start" && cmd.kind != "ingest.cancel" {
                try? await coord.reportCommand(
                    commandID: cmd.commandID,
                    payload: CommandReportPayload(
                        deviceID: deviceID,
                        status: .completed,
                        result: [
                            "signalled": "true",
                            "domain_state": after.0,
                            "pending_uploads": "\(after.1)",
                            "pending_downloads": "\(after.2)",
                            "app_version": appVer,
                        ]
                    )
                )
            }
        }
    }
    private static var discoveryURL: URL {
        AppGroup.container.appendingPathComponent("mcp-local.json")
    }

    private static func writeDiscovery(port: UInt16, token: String) {
        let url = discoveryURL
        let doc: [String: String] = ["url": "http://127.0.0.1:\(port)/mcp", "token": token]
        guard let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Runs Seafile.app as a headless stdio-to-HTTP MCP bridge for Claude Desktop (no GUI/MenuBarExtra).
    static func runStdioBridge(_ mode: MCPStdioMode) -> Never {
        guard let target = resolveBridgeTarget(mode) else {
            fputs("seafile-mcp-stdio: unable to resolve endpoint or credentials for \(mode)\n", stderr)
            Foundation.exit(1)
        }
        let bridge = MCPStdioBridge(endpointURL: target.url, token: target.token, transport: URLSessionTransport())
        while let line = readLine(strippingNewline: true) {
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                let responses = await bridge.forwardLine(line)
                for r in responses {
                    fputs(r + "\n", stdout)
                    fflush(stdout)
                }
                sem.signal()
            }
            sem.wait()
        }
        Foundation.exit(0)
    }

    private static func resolveBridgeTarget(_ mode: MCPStdioMode) -> (url: URL, token: String)? {
        switch mode {
        case .local:
            let candidates = [discoveryURL, AppGroup.appPrivateDirectory.appendingPathComponent("mcp-local.json")]
            for url in candidates {
                if let data = try? Data(contentsOf: url),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
                   let uStr = obj["url"], let endpoint = URL(string: uStr),
                   let tok = obj["token"], !tok.isEmpty {
                    return (endpoint, tok)
                }
            }
            return nil
        case .remote(let urlOverride, let accountID):
            let envTok = ProcessInfo.processInfo.environment["SEAFILE_MCP_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let accounts = (try? AppGroup.accounts.load()) ?? []
            let account = accountID.flatMap { id in accounts.first { $0.id == id } } ?? accounts.first
            let endpoint = urlOverride ?? account?.primaryURL.appendingPathComponent("mcp")
            guard let endpoint else { return nil }
            if let envTok, !envTok.isEmpty {
                return (endpoint, envTok)
            }
            guard let account, let tok = (try? KeychainCredentialStore().read(account.credentialKey)) ?? nil, !tok.isEmpty else {
                return nil
            }
            return (endpoint, tok)
        }
    }

    private static func serve(_ conn: NWConnection, handler: LocalMCPHandler, queue: DispatchQueue) {
        conn.start(queue: queue)
        receiveFullHTTP(conn, buffer: Data(), handler: handler, queue: queue)
    }

    private static func receiveFullHTTP(_ conn: NWConnection, buffer: Data, handler: LocalMCPHandler, queue: DispatchQueue) {
        let maxBytes = 1 << 20
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, isComplete, error in
            var acc = buffer
            if let chunk { acc.append(chunk) }
            if acc.count > maxBytes || error != nil {
                conn.cancel()
                return
            }
            if let parsed = parseCompleteHTTPRequest(acc) {
                Task {
                    let resp = await handler.handleHTTP(method: parsed.method, path: parsed.path, headers: parsed.headers, body: parsed.body)
                    let wire = formatHTTPResponse(resp)
                    conn.send(content: wire, completion: .contentProcessed { _ in conn.cancel() })
                }
                return
            }
            if isComplete || (chunk?.isEmpty ?? true) {
                conn.cancel()
                return
            }
            receiveFullHTTP(conn, buffer: acc, handler: handler, queue: queue)
        }
    }

    private static func parseCompleteHTTPRequest(_ data: Data) -> (method: String, path: String, headers: [String: String], body: Data)? {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: sep) else { return nil }
        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let bodySlice = data[range.upperBound...]
        let expected = Int(headers["content-length"] ?? "0") ?? 0
        guard bodySlice.count >= expected else { return nil }
        let body = Data(bodySlice.prefix(expected))
        return (String(parts[0]), String(parts[1]), headers, body)
    }

    private static func formatHTTPResponse(_ resp: LocalHTTPResponse) -> Data {
        let reason: String = switch resp.status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        default: "Error"
        }
        var head = "HTTP/1.1 \(resp.status) \(reason)\r\n"
        head += "Content-Type: \(resp.headers["Content-Type"] ?? "application/json")\r\n"
        head += "Content-Length: \(resp.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(resp.body)
        return out
    }
    #endif
}
