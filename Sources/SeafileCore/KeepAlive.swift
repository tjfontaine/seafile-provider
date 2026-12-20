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
    /// How long the instance handing over waits for launchd's instance to appear, and launchd's instance
    /// waits for the other to quit.
    public static let handoverWait: Duration = .seconds(8)

    public enum Launch: String, Sendable, Equatable {
        /// The only instance (or a relaunch the app asked for itself): start as usual.
        case run
        /// Another instance is already running: bring it forward and quit (exit status 0, so launchd
        /// doesn't start this one again).
        case leaveToOther
        /// Started by launchd for a handover: the other instance is about to quit; wait for it, then run.
        case waitForOther
        /// Opened by the person (not by launchd) while the agent is enabled: this instance isn't kept
        /// alive, so start launchd's and quit once it is up.
        case handOver
    }

    public static func atLaunch(underLaunchd: Bool, othersRunning: Bool, relaunch: Bool, agentEnabled: Bool,
                                handoverAt: Date?, now: Date = Date()) -> Launch {
        if relaunch { return .run } // the old instance quits as soon as this one is open (finding 164)
        let handingOver = handoverAt.map { abs(now.timeIntervalSince($0)) < handoverFresh } ?? false
        if othersRunning { return underLaunchd && handingOver ? .waitForOther : .leaveToOther }
        if !underLaunchd, agentEnabled, !handingOver { return .handOver }
        return .run
    }

    /// The public log line for a launch.
    public static func logLine(_ l: Launch, underLaunchd: Bool) -> String {
        "launch: \(l.rawValue) (\(underLaunchd ? "started by launchd" : "opened"))"
    }
}
