import Foundation
import Testing
@testable import SeafileCore

@Suite struct KeepAliveTests {
    let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func theOnlyInstanceRuns() {
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: false, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .run)
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: false, relaunch: false, agentEnabled: false, handoverAt: nil, now: now) == .run)
    }

    @Test func anOpenedInstanceLeavesItToTheRunningOne() {
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: true, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .leaveToOther)
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: true, relaunch: false, agentEnabled: false, handoverAt: nil, now: now) == .leaveToOther)
    }

    // cd8f1ea: launchd's instance quit with status 0 beside an opened one, so launchd never started it
    // again. It never yields: it asks the others to quit, whether or not a handover is under way
    @Test func launchdsInstanceNeverYields() {
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: true, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .askOthersToQuit)
        #expect(KeepAlive.atLaunch(underLaunchd: true, othersRunning: true, relaunch: false, agentEnabled: true,
                                   handoverAt: now.addingTimeInterval(-1), now: now) == .askOthersToQuit)
        #expect(KeepAlive.stillTwoExitStatus != 0)
    }

    @Test func anOpenedInstanceHandsOverToLaunchd() {
        #expect(KeepAlive.atLaunch(underLaunchd: false, othersRunning: false, relaunch: false, agentEnabled: true, handoverAt: nil, now: now) == .handOver)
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
