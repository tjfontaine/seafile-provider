import Sparkle

/// The app updates itself with Sparkle 2 (ARCHITECTURE.md, "Updates"). Sparkle checks the feed daily,
/// downloads in the background (SUAutomaticallyUpdate) and verifies the EdDSA signature and the Apple
/// code signature; this class decides when the downloaded update installs, so the person is never asked:
///
/// - `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`: after an automatic download we
///   take the install over (return true) and run Sparkle's handler once `UpdatePolicy.installNow` says so:
///   the gate is clear (no pending writes, no transfer in flight, no held delete), and for stable, it is
///   02:00-06:00 local time. Sparkle still installs on quit by itself (its documentation: "In either case
///   Sparkle will always attempt to install the update when the app terminates").
/// - `updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`: a relaunch (after a check the person
///   started, or our own install) waits for the gate, whatever the channel.
///
/// Signatures from Sparkle 2.11.0's SPUUpdaterDelegate.h (checked 2026-12-19); the Linux stub matches.
/// VERIFY-ON-MAC (handoff steps 59-62): that the immediate handler relaunches through the postpone hook,
/// and that fileproviderd runs the new extension after the bundle is replaced.
@MainActor
final class Updater: NSObject, SPUUpdaterDelegate {
    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "updates")
    /// How often a held install looks at the gate again.
    static let recheck: Duration = .seconds(60)
    /// The app's one updater, set by the app delegate at launch (nil until then, and in previews).
    static var current: Updater?

    /// The Diagnostics line: channel or off, and the gate now.
    static func diagnosticsLine(_ model: AppModel) -> String {
        let state = current.map { $0.enabled ? "channel \($0.channel.rawValue)" : "off (no feed in this build)" } ?? "off"
        return "updates: \(state)  \(model.updateGate().line)"
    }

    let channel: UpdateChannel
    /// The feed for this Mac's channel; nil: this build has no real feed or key, and Sparkle never starts.
    let feed: URL?
    private let gate: @MainActor () -> UpdateGate.Decision
    /// Sparkle holds its delegate weakly: the app delegate keeps this object, and this keeps the controller.
    private var controller: SPUStandardUpdaterController?
    private var installHandler: (() -> Void)?
    private var relaunchHandler: (() -> Void)?
    private var waiting: Task<Void, Never>?
    private var lastLine: String?

    init(gate: @escaping @MainActor () -> UpdateGate.Decision, bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.gate = gate
        // Put a Mac on a channel with a launch argument once (`open -a Seafile --args -SeafileUpdateChannel
        // beta`): it is saved here and outlives Sparkle's relaunch. `defaults write` from Terminal doesn't
        // reach the sandboxed app's container (seen on the Mac, step 59).
        if let save = UpdateChannel.toPersist(argument: defaults.volatileDomain(forName: UserDefaults.argumentDomain)[UpdateChannel.key],
                                              stored: bundle.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0)?[UpdateChannel.key] }) {
            defaults.set(save.rawValue, forKey: UpdateChannel.key)
            Self.log.notice("updates: channel \(save.rawValue, privacy: .public) saved from the launch argument")
        }
        channel = UpdateChannel.resolve(info: bundle.object(forInfoDictionaryKey: UpdateChannel.key),
                                        override: defaults.object(forKey: UpdateChannel.key))
        feed = UpdateFeed.feed(channel: channel, stable: bundle.object(forInfoDictionaryKey: "SUFeedURL"),
                               beta: bundle.object(forInfoDictionaryKey: "SeafileBetaFeedURL"),
                               publicKey: bundle.object(forInfoDictionaryKey: "SUPublicEDKey"))
        super.init()
    }

    var enabled: Bool { controller != nil }

    func start() {
        guard controller == nil else { return }
        guard feed != nil else {
            Self.log.notice("updates: off (this build has no feed URL or public key) build=\(BuildInfo.current.line, privacy: .public)")
            return
        }
        let c = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        c.updater.userAgentString = BuildInfo.current.userAgent // the feed's access log names the build too
        controller = c
        c.startUpdater()
        Self.log.notice("updates: on channel=\(self.channel.rawValue, privacy: .public) build=\(BuildInfo.current.line, privacy: .public)")
    }

    /// Settings › Check for Updates…: Sparkle's own window (the person asked).
    func checkForUpdates() { controller?.checkForUpdates(nil) }

    // MARK: SPUUpdaterDelegate

    /// Beta Macs read the beta feed; stable ones the build's SUFeedURL (nil keeps Sparkle's default).
    func feedURLString(for updater: SPUUpdater) -> String? {
        channel == .beta ? feed?.absoluteString : nil
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        Self.log.notice("updates: downloaded \(item.displayVersionString, privacy: .public) (\(item.versionString, privacy: .public))")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        installHandler = immediateInstallHandler
        Self.log.notice("updates: \(item.versionString, privacy: .public) ready; installs when \(self.channel == .stable ? "02:00-06:00 and nothing is pending" : "nothing is pending", privacy: .public), or at quit")
        evaluate()
        return true
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let decision = gate()
        Self.log.notice("updates: relaunch for \(item.versionString, privacy: .public): \(decision.line, privacy: .public)")
        guard !decision.isClear else { return false }
        relaunchHandler = installHandler
        evaluate()
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        Self.log.notice("updates: relaunching into the new build")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        // SUSparkleErrorDomain 1001 (SUNoUpdateError) is a check that found nothing: not an error (Mac step 62)
        let e = error as NSError
        if e.domain == "SUSparkleErrorDomain", e.code == 1001 { Self.log.notice("updates: up to date"); return }
        Self.log.error("updates: aborted: \(Redact.code(error), privacy: .public)")
    }

    // MARK: waiting for the gate

    /// Runs a held handler if its time has come, else looks again in a minute.
    private func evaluate() {
        let decision = gate()
        if decision.line != lastLine { lastLine = decision.line; Self.log.notice("\(decision.line, privacy: .public)") }
        if let h = relaunchHandler, decision.isClear {
            relaunchHandler = nil
            Self.log.notice("updates: gate clear, relaunching")
            h()
        }
        if let h = installHandler, UpdatePolicy.installNow(channel: channel, gate: decision) {
            installHandler = nil
            Self.log.notice("updates: installing now (channel \(self.channel.rawValue, privacy: .public))")
            h()
        }
        guard relaunchHandler != nil || installHandler != nil else { waiting?.cancel(); waiting = nil; return }
        guard waiting == nil else { return }
        waiting = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.recheck)
                guard let self, !Task.isCancelled else { return }
                self.waiting = nil
                self.evaluate()
                return
            }
        }
    }
}

extension AppModel {
    /// Whether an update may install now (UpdateGate): every account's status as shown, with the
    /// system's own pending count for its domain.
    func updateGate() -> UpdateGate.Decision {
        UpdateGate.decide(accounts.compactMap { a in status[a.id].map { UpdateGate.Domain($0, systemPending: systemPending[a.id]) } })
    }
}

/// Installs are automatic and there is no update window to remind about; saying so stops Sparkle's
/// warning that a background app "does not implement gentle reminders" (seen on the Mac, steps 59-61).
/// The standard driver still shows the window for Check for Updates… (the person asked).
extension Updater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
