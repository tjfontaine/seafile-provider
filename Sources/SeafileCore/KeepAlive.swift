import Foundation

/// Keeping the app running (Mac results for 3a1786e, item 4: after `kill -9` of the app nothing ran for
/// 4 min 19 s). The app is the only process that can finish a write the extension answered early (the
/// system ends the extension seconds after its last request, and nothing wakes it for a stale heartbeat),
/// so it starts at login as a launch agent of its own bundle with `KeepAlive {SuccessfulExit = false}`:
/// launchd starts it again after a crash or a kill, and leaves it alone after Quit (exit status 0).
/// "Keeping the app running" in ARCHITECTURE.md.
///
/// This is the decision each launch makes; the app does what it says (AppDelegate).
public enum KeepAlive {
    /// Set in the launch agent's EnvironmentVariables: this process was started by launchd.
    public static let environmentKey = "SEAFILE_KEEPALIVE"
    /// The agent's property list, in Contents/Library/LaunchAgents (SMAppService.agent(plistName:)).
    public static let plistName = "keepalive.plist"
    /// When an instance opened by the person asked launchd to take over (a time interval since 2001).
    public static let handoverKey = "keepalive.handoverAt"
    /// A handover older than this is over (it worked or it didn't).
    public static let handoverFresh: TimeInterval = 15
    /// How long the instance handing over waits for launchd's instance to appear.
    public static let handoverWait: Duration = .seconds(8)
    /// How long launchd's instance waits for another instance to quit after asking it to. An instance
    /// with a window open (setup, Settings) quits when it closes, so this is longer than a handover.
    public static let othersQuitWait: Duration = .seconds(30)
    /// launchd's instance gives up waiting with this status, never 0: SuccessfulExit = false then starts
    /// it again (after ThrottleInterval), and it asks again (Mac results for cd8f1ea: it quit with 0
    /// beside an opened instance, launchd left it stopped, and killing the other left nothing running).
    public static let stillTwoExitStatus: Int32 = 75 // EX_TEMPFAIL
    /// The distributed notification launchd's instance posts to ask other instances of the app to quit
    /// (no user info: a sandboxed app may post only the name). Suffixed to the bundle identifier.
    public static let quitRequestSuffix = ".keepalive.quit-request"

    public enum Launch: String, Sendable, Equatable {
        /// The only instance (or a relaunch the app asked for itself): start as usual.
        case run
        /// Opened by the person while another instance runs: bring that one forward and quit.
        case leaveToOther
        /// Started by launchd while another instance runs: this one stays (only it is kept alive). Ask the
        /// others to quit, wait for them, and exit with stillTwoExitStatus if they don't.
        case askOthersToQuit
        /// Opened by the person (not by launchd) while the agent is enabled: this instance isn't kept
        /// alive, so start launchd's and quit once it is up.
        case handOver
    }

    public static func atLaunch(underLaunchd: Bool, othersRunning: Bool, relaunch: Bool, agentEnabled: Bool,
                                handoverAt: Date?, now: Date = Date()) -> Launch {
        if relaunch { return .run } // the old instance quits as soon as this one is open (finding 164)
        if underLaunchd { return othersRunning ? .askOthersToQuit : .run } // launchd's never yields
        if othersRunning { return .leaveToOther }
        let handingOver = handoverAt.map { abs(now.timeIntervalSince($0)) < handoverFresh } ?? false
        if agentEnabled, !handingOver { return .handOver }
        return .run
    }

    /// The public log line for a launch.
    public static func logLine(_ l: Launch, underLaunchd: Bool) -> String {
        "launch: \(l.rawValue) (\(underLaunchd ? "started by launchd" : "opened"))"
    }

    /// What start at login needs, from the two services' states. Run at every launch with an account, not
    /// only from the setting and setup (Mac results for fc99e08, item 1: an upgraded install kept its old
    /// login item, and the agent was never registered). Idempotent: nothing when they already match. An
    /// agent the system hasn't registered can read `.notFound` as well as `.notRegistered`, so both mean
    /// "register it"; only a failed registration falls back to the older login item (the app does that).
    public enum LoginStep: String, Sendable, Equatable {
        case registerAgent, unregisterAgent, unregisterMainApp
    }

    public static func loginSteps(wanted: Bool, agent: LoginItemState, mainApp: LoginItemState) -> [LoginStep] {
        let on: Set<LoginItemState> = [.enabled, .requiresApproval]
        var steps: [LoginStep] = []
        if wanted {
            if !on.contains(agent) { steps.append(.registerAgent) }
        } else if on.contains(agent) {
            steps.append(.unregisterAgent)
        }
        if on.contains(mainApp) { steps.append(.unregisterMainApp) } // after the agent: never left with neither
        return steps
    }
}

