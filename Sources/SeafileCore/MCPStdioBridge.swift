import Foundation

/// CLI mode for `Seafile --mcp-stdio ...` invoked by Claude Desktop's `claude_desktop_config.json`.
public enum MCPStdioMode: Sendable, Equatable {
    case local
    case remote(url: URL?, accountID: String?)
}

/// Bridges newline-delimited JSON-RPC 2.0 on stdin/stdout to a Streamable HTTP MCP endpoint.
public struct MCPStdioBridge: Sendable {
    public let endpointURL: URL
    public let token: String
    public let transport: any HTTPTransport

    public init(endpointURL: URL, token: String, transport: any HTTPTransport) {
        self.endpointURL = endpointURL
        self.token = token
        self.transport = transport
    }

    public static func parseArgs(_ args: [String]) -> MCPStdioMode? {
        guard let idx = args.firstIndex(of: "--mcp-stdio") else { return nil }
        let next = idx + 1
        let target = next < args.count ? args[next] : "local"
        if target == "local" {
            return .local
        }
        if target == "remote" {
            var url: URL?
            var accountID: String?
            var i = next + 1
            while i < args.count {
                if args[i] == "--url", i + 1 < args.count {
                    url = URL(string: args[i + 1])
                    i += 2
                } else if args[i] == "--account", i + 1 < args.count {
                    accountID = args[i + 1]
                    i += 2
                } else {
                    i += 1
                }
            }
            return .remote(url: url, accountID: accountID)
        }
        return nil
    }

    /// Forwards one JSON-RPC line to the MCP HTTP endpoint and returns 0..N JSON-RPC response lines.
    public func forwardLine(_ line: String) async -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let reqID = Self.extractID(from: trimmed)
        let req = HTTPRequest(
            method: "POST",
            url: endpointURL,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
            ],
            body: Data(trimmed.utf8),
            timeout: 120
        )
        do {
            let resp = try await transport.send(req)
            if resp.status == 202 || resp.body.isEmpty {
                return []
            }
            guard (200..<300).contains(resp.status) else {
                return Self.errorLine(id: reqID, message: "MCP endpoint returned HTTP \(resp.status)")
            }
            let ctype = resp.headers.first { $0.key.lowercased() == "content-type" }?.value.lowercased() ?? ""
            let text = String(decoding: resp.body, as: UTF8.self)
            if ctype.contains("text/event-stream") {
                var out: [String] = []
                for rawLine in text.split(whereSeparator: \.isNewline) {
                    if rawLine.hasPrefix("data:") {
                        let payload = rawLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if !payload.isEmpty { out.append(payload) }
                    }
                }
                return out
            }
            let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return flat.isEmpty ? [] : [flat]
        } catch {
            return Self.errorLine(id: reqID, message: "MCP bridge transport error: \(error.localizedDescription)")
        }
    }

    private static func extractID(from json: String) -> Any? {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            return nil
        }
        return obj["id"]
    }

    private static func errorLine(id: Any?, message: String) -> [String] {
        guard let id else { return [] }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": -32000, "message": message],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        return [String(decoding: data, as: UTF8.self)]
    }
}
