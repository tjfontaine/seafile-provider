// Linux only: signature-only stand-ins for the part of Sparkle 2 that Apple/App/Updater.swift uses, so
// `swift build` type-checks it. Written from Sparkle 2.11.0's headers (SPUUpdater.h, SPUUpdaterDelegate.h,
// SPUStandardUpdaterController.h, SUAppcastItem.h): SPUUpdater, SPUUpdaterDelegate and
// SPUStandardUpdaterController are NS_SWIFT_UI_ACTOR (@MainActor), SUAppcastItem is NS_SWIFT_SENDABLE.
// The delegate's methods are Objective-C optional requirements, modelled as protocol-extension defaults.
// The Mac build links the real Sparkle (Apple/project.yml) and never sees this module.
import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("Sparkle stub: \(f) is a Linux type-check stub") }

public final class SUAppcastItem: NSObject, @unchecked Sendable {
    public var versionString: String { stub() }
    public var displayVersionString: String { stub() }
    public var minimumSystemVersion: String? { stub() }
}

@MainActor
public final class SPUUpdater: NSObject {
    public var canCheckForUpdates: Bool { stub() }
    public var sessionInProgress: Bool { stub() }
    public var automaticallyChecksForUpdates: Bool { get { stub() } set { stub() } }
    public var automaticallyDownloadsUpdates: Bool { get { stub() } set { stub() } }
    public var updateCheckInterval: TimeInterval { get { stub() } set { stub() } }
    public var userAgentString: String { get { stub() } set { stub() } }
    public var lastUpdateCheckDate: Date? { stub() }
    public var feedURL: URL? { stub() }
    public func checkForUpdates() { stub() }
    public func checkForUpdatesInBackground() { stub() }
}

@MainActor
public protocol SPUUpdaterDelegate: NSObjectProtocol {
    func feedURLString(for updater: SPUUpdater) -> String?
    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem)
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool
    func updaterWillRelaunchApplication(_ updater: SPUUpdater)
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error)
}

public extension SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? { nil }
    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {}
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool { false }
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool { false }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {}
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {}
}

@MainActor
public protocol SPUStandardUserDriverDelegate: NSObjectProtocol {}

@MainActor
public final class SPUStandardUpdaterController: NSObject {
    public init(startingUpdater: Bool, updaterDelegate: (any SPUUpdaterDelegate)?,
                userDriverDelegate: (any SPUStandardUserDriverDelegate)?) { stub() }
    public var updater: SPUUpdater { stub() }
    public func startUpdater() { stub() }
    public func checkForUpdates(_ sender: Any?) { stub() }
}
