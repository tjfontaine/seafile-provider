import Foundation
import Testing
@testable import SeafileCore

// Mac step 60: the extension exited with a write waiting and nothing started it again
@Suite struct ExtensionWakeTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func snap(pending: Int, age: TimeInterval, state: StatusSnapshot.State = .syncing) -> StatusSnapshot {
        StatusSnapshot(accountID: "a", state: state, pendingUploads: pending, updated: now.addingTimeInterval(-age))
    }
    @Test func wakesOnlyWhenWritesWaitAndTheStatusIsStale() {
        #expect(ExtensionWake.shouldWake(snap(pending: 1, age: 61), now: now, lastWake: nil))
        #expect(!ExtensionWake.shouldWake(snap(pending: 1, age: 30), now: now, lastWake: nil)) // extension running
        #expect(!ExtensionWake.shouldWake(snap(pending: 0, age: 3600, state: .upToDate), now: now, lastWake: nil)) // idle exit is fine
        #expect(!ExtensionWake.shouldWake(snap(pending: 2, age: 3600, state: .signedOut), now: now, lastWake: nil))
        #expect(!ExtensionWake.shouldWake(nil, now: now, lastWake: nil))
    }
    @Test func doesNotRepeatWithinTheRetryTime() {
        let s = snap(pending: 1, age: 600)
        #expect(!ExtensionWake.shouldWake(s, now: now, lastWake: now.addingTimeInterval(-60)))
        #expect(ExtensionWake.shouldWake(s, now: now, lastWake: now.addingTimeInterval(-121)))
    }
}

@Suite struct UnreachableLatchTests {
    @Test func resolvedOncePerOutage() {
        var l = UnreachableLatch()
        var r = l.serverAnswered(); #expect(!r)    // nothing reported: nothing to resolve
        l.reportedUnreachable(); l.reportedUnreachable()
        r = l.serverAnswered(); #expect(r)         // the first answer resolves it
        r = l.serverAnswered(); #expect(!r)        // and only once
        l.reportedUnreachable()
        r = l.serverAnswered(); #expect(r)         // a later outage again
    }
}
