import Foundation
import Synchronization
import Testing
@testable import SeafileCore

struct ChangeWatcherRecoveryTests {
    typealias Helpers = LifecycleFixTests

    @Test func disconnectInterruptsLongSafetyPoll() async {
        let ws = Helpers.SilentWS(pings: true)
        let watcher = ChangeWatcher(client: Helpers.watcherClient(), websockets: ws,
                                    pollInterval: .milliseconds(500), pushRetry: .seconds(60))
        let lines = Mutex<[String]>([])
        await watcher.setPollLog { line in lines.withLock { $0.append(line) } }
        await watcher.setRepos([repo])
        _ = await watcher.start()
        #expect(await Helpers.waitFor { lines.withLock { $0.last?.contains("push connected") == true } })
        ws.close()
        #expect(await Helpers.waitFor({ lines.withLock { $0.last?.contains("(polling)") == true } }, within: .seconds(2)))
        await watcher.stop()
    }

    private struct FailedPing: WebSocketFactory, WebSocketConnection {
        let socket = Helpers.SilentWS(pings: true)
        func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection { self }
        func send(_ text: String) async throws { try await socket.send(text) }
        func receive() async throws -> String { try await socket.receive() }
        func ping() async throws { throw Down() }
        func close() { socket.close() }
    }

    @Test func explicitPingErrorDoesNotWaitForPongDeadline() async {
        let ws = FailedPing()
        let watcher = ChangeWatcher(client: Helpers.watcherClient(), websockets: ws,
                                    pingInterval: .milliseconds(50), pingTimeout: .seconds(60), polls: false)
        // Exercise the ping failure directly, without racing connection setup on busy runners.
        await watcher.keepAlive(ws, interval: .zero, timeout: .seconds(60))
        #expect(ws.socket.closed.withLock { $0 })
    }

    private actor DelayedConnect: WebSocketFactory {
        let ws = Helpers.SilentWS(pings: true)
        private var gate: CheckedContinuation<Void, Never>?
        private var first = true
        var waiting: Bool { gate != nil }
        func release() { gate?.resume(); gate = nil }
        func connect(_ url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
            if first {
                first = false
                await withCheckedContinuation { gate = $0 }
            }
            return try await ws.connect(url, headers: headers)
        }
    }

    @Test func libraryChangeDuringConnectNeverSendsStaleSubscription() async {
        let factory = DelayedConnect()
        let other = RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!
        let watcher = ChangeWatcher(client: Helpers.watcherClient(), websockets: factory, polls: false)
        await watcher.setRepos([repo])
        _ = await watcher.start()
        #expect(await Helpers.waitFor { await factory.waiting })
        await watcher.setRepos([other])
        await factory.release()
        #expect(await Helpers.waitFor { await watcher.mode == .push })
        #expect(factory.ws.sent.withLock { $0 } == [NotificationMessage.subscribe([(other, "j")])])
        await watcher.stop()
    }

    @Test func renewalOnlyResubscribesWatchedLibraries() async {
        let other = RepoID("0b5c6a3e-8e4f-4f0e-9a51-2c1d3e4f5a6b")!
        let ws = FakeWS(messages: [other, repo].map { id in
            #"{"type":"jwt-expired","content":{"repo_id":"\#(id.value)"}}"#
        })
        let watcher = ChangeWatcher(client: Helpers.watcherClient(), websockets: ws, polls: false)
        await watcher.setRepos([repo])
        _ = await watcher.start()
        let expected = NotificationMessage.subscribe([(repo, "j")])
        #expect(await Helpers.waitFor { ws.sent.withLock { $0.count >= 2 } })
        #expect(ws.sent.withLock { $0 } == [expected, expected])
        await watcher.stop()
    }

    @Test func lostSocketRetriesSoonAndStopsCleanly() async {
        let ws = Helpers.SilentWS(pings: true)
        let watcher = ChangeWatcher(client: Helpers.watcherClient(), websockets: ws,
                                    pushRetry: .seconds(300), polls: false)
        await watcher.setRepos([repo])
        _ = await watcher.start()
        #expect(await Helpers.waitFor { await watcher.mode == .push })
        ws.close()
        #expect(await Helpers.waitFor({ ws.sent.withLock { $0.count >= 2 } }, within: .seconds(4)))
        await watcher.stop()
        #expect(await watcher.mode == .polling)
    }
}
