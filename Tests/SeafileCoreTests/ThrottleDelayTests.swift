import Synchronization
import Testing
@testable import SeafileCore

@Suite struct ThrottleDelayTests {
    @Test func honorsServerDelay() async throws {
        let calls = Mutex(0)
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await fast.run(idempotent: true) {
            let first = calls.withLock { n in n += 1; return n == 1 }
            return first ? HTTPResponse(status: 429, headers: ["retry-after": "1"]) : HTTPResponse(status: 200)
        }
        #expect(result.status == 200)
        #expect(start.duration(to: clock.now) >= .seconds(1))
    }

    @Test(arguments: [true, false]) func neverReplaysBeyondBudget(idempotent: Bool) async throws {
        let calls = Mutex(0)
        let result = try await fast.run(idempotent: idempotent) {
            calls.withLock { $0 += 1 }
            return HTTPResponse(status: 429, headers: ["Retry-After": idempotent ? "120" : "1"])
        }
        #expect(result.status == 429)
        #expect(calls.withLock { $0 } == 1)
    }
}
