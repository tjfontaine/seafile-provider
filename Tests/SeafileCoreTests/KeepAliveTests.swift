import Foundation
import Testing
@testable import SeafileCore

@Suite struct KeepAliveTests {
    let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func theOnlyInstanceRuns() {
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: false, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .run)
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: false, relaunch: false, agentEnabled: false, handoverAt: nil, now: now) == .run)
    }

    @Test func aSecondInstanceLeavesItToTheFirst() {
        // at registration launchd starts one while the opened instance runs: it quits, exit status 0
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: true, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .leaveToOther)
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: true, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .leaveToOther)
        // a stale handover doesn't count
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: true, relaunch: false, agentEnabled: true,
                                   handoverAt: now.addingTimeInterval(-60), now: now) == .leaveToOther)
    }

    @Test func anOpenedInstanceHandsOverToLaunchd() {
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: false, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .handOver)
        // launchd's instance waits for the opened one to quit
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: true, relaunch: false, agentEnabled: true,
                                   handoverAt: now.addingTimeInterval(-1), now: now) == .waitForOther)
        // one handover at a time: an opened instance during a fresh handover just runs
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: false, relaunch: false, agentEnabled: true,
                                   handoverAt: now.addingTimeInterval(-1), now: now) == .run)
    }

    @Test func aRelaunchTheAppAskedForRuns() {
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: true, relaunch: true, agentEnabled: true, handoverAt: nil, now: now) == .run)
    }

    @Test func theLaunchAgentTemplateKeepsTheAppAlive() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apple/App/LaunchAgents").appendingPathComponent(KeepAlive.plistName)
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(plist["BundleProgram"] as? String == "Contents/MacOS/Seafile")
        #expect((plist["KeepAlive"] as? [String: Any])?["SuccessfulExit"] as? Bool == false)
        #expect((plist["EnvironmentVariables"] as? [String: String])?[KeepAlive.environmentKey] == "1")
        #expect((plist["Label"] as? String)?.hasPrefix("__BUNDLE_ID__") == true)
    }
}

@Suite struct LoginStepsTests {
    // fc99e08, item 1: an upgraded install has the older login item and an agent the system reads as not
    // found (never registered): register the agent, then remove the older item
    @Test func anUpgradedInstallMovesToTheAgent() {
        #expect(KeepAlive.loginSteps(wanted: true, agent: .notFound, mainApp: .enabled) == [.registerAgent, .unregisterMainApp])
        #expect(KeepAlive.loginSteps(wanted: true, agent: .notRegistered, mainApp: .notRegistered) == [.registerAgent])
    }

    @Test func everyLaunchIsIdempotent() {
        #expect(KeepAlive.loginSteps(wanted: true, agent: .enabled, mainApp: .notRegistered).isEmpty)
        #expect(KeepAlive.loginSteps(wanted: true, agent: .requiresApproval, mainApp: .notFound).isEmpty)
        #expect(KeepAlive.loginSteps(wanted: false, agent: .notFound, mainApp: .notRegistered).isEmpty)
    }

    @Test func offRemovesBoth() {
        #expect(KeepAlive.loginSteps(wanted: false, agent: .enabled, mainApp: .enabled) == [.unregisterAgent, .unregisterMainApp])
    }
}
