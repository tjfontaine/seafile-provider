import Foundation
import Testing
import SeafileCore

@Suite struct ServerSummaryTests {
    @Test func serverSummaryInit() {
        let s = SignInFlow.ServerSummary(version: "11.0", method: .both, reachable: [])
        #expect(s.method == .both)
    }
}
