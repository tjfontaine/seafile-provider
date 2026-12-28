import Foundation
import Testing
@testable import SeafileCore

private actor FakeBridgeTransport: HTTPTransport {
    var requests: [HTTPRequest] = []
    var responses: [HTTPResponse] = []

    func enqueue(_ r: HTTPResponse) { responses.append(r) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { return HTTPResponse(status: 500) }
        return responses.removeFirst()
    }
}

@Suite("MCPStdioBridgeTests")
struct MCPStdioBridgeTests {
    @Test func parsesLocalAndRemoteModes() {
        #expect(MCPStdioBridge.parseArgs(["Seafile"]) == nil)
        #expect(MCPStdioBridge.parseArgs(["Seafile", "--mcp-stdio", "local"]) == .local)
        #expect(
            MCPStdioBridge.parseArgs(["Seafile", "--mcp-stdio", "remote", "--url", "https://seafile.home.tanagataine.xyz/mcp"])
                == .remote(url: URL(string: "https://seafile.home.tanagataine.xyz/mcp"), accountID: nil)
        )
        #expect(
            MCPStdioBridge.parseArgs(["Seafile", "--mcp-stdio", "remote", "--account", "acct-1"])
                == .remote(url: nil, accountID: "acct-1")
        )
    }

    @Test func forwardsJSONAndSSEAndReturnsRPCErrorOnFailure() async throws {
        let transport = FakeBridgeTransport()
        let bridge = MCPStdioBridge(
            endpointURL: URL(string: "https://seafile.home.tanagataine.xyz/mcp")!,
            token: "tok-abc",
            transport: transport
        )

        // 1. Standard JSON response
        await transport.enqueue(HTTPResponse(
            status: 200,
            headers: ["content-type": "application/json"],
            body: Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8)
        ))
        let out1 = await bridge.forwardLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        #expect(out1 == [#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#])

        // 2. Notification -> 202 Accepted -> no stdout lines
        await transport.enqueue(HTTPResponse(status: 202, headers: [:], body: Data()))
        let out2 = await bridge.forwardLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(out2.isEmpty)

        // 3. SSE event stream response -> extracts data lines
        let sse = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}\n\n"
        await transport.enqueue(HTTPResponse(
            status: 200,
            headers: ["content-type": "text/event-stream"],
            body: Data(sse.utf8)
        ))
        let out3 = await bridge.forwardLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(out3 == [#"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#])

        // 4. Upstream HTTP 401 -> returns JSON-RPC error with matching id so client never hangs
        await transport.enqueue(HTTPResponse(status: 401, headers: [:], body: Data("unauthorized".utf8)))
        let out4 = await bridge.forwardLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        #expect(out4.count == 1)
        let errObj = try JSONSerialization.jsonObject(with: Data(out4[0].utf8)) as? [String: Any]
        #expect(errObj?["id"] as? Int == 3)
        #expect((errObj?["error"] as? [String: Any])?["code"] as? Int == -32000)

        let reqs = await transport.requests
        #expect(reqs.count == 4)
        #expect(reqs[0].headers["Authorization"] == "Bearer tok-abc")
    }
}
