import Foundation
import Testing
@testable import SeafileCore

/// A Mac check: after an install the extension wasn't registered; turned off in System Settings it isn't
/// running either. Every library failed with "NSFileProviderErrorDomain -2001 < -2014", the orange row
/// listed all 24, and the header said "Up to date".
@Suite struct ExtensionHealthTests {
    static let missing = NSError(domain: "NSFileProviderErrorDomain", code: -2001,
                                 userInfo: [NSUnderlyingErrorKey: NSError(domain: "NSFileProviderErrorDomain", code: -2014)])

    @Test func providerNotFoundMeansTheExtensionIsOff() {
        #expect(ExtensionHealth.isOff(Self.missing))
        #expect(Redact.code(Self.missing) == "NSFileProviderErrorDomain -2001 < NSFileProviderErrorDomain -2014")
        // under another error too
        #expect(ExtensionHealth.isOff(NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: Self.missing])))
        #expect(!ExtensionHealth.isOff(NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [:])))
        #expect(!ExtensionHealth.isOff(NSError(domain: "NSFileProviderErrorDomain", code: -2008)))
    }

    @Test func oneLinePerAccountAndNotUpToDate() {
        let f = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: true, extensionReported: true, enabledFor: 600, extensionOff: true)
        let n = Setup.notices(f, startAtLogin: false, loginItem: .enabled)
        #expect(n.count == 1 && n[0].step == .extensionOff && n[0].action == .openFileProviderSettings)
        #expect(n[0].message == "Seafile's Finder extension isn't running. Turn it on in System Settings › General › Login Items & Extensions › File Providers, or reinstall Seafile.")
        #expect(f.notSyncing)
        #expect(Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: false, extensionReported: true, enabledFor: nil).notSyncing)
        // the last status file said "Up to date": not any more
        let shown = StatusSnapshot(accountID: "a", state: .upToDate).shown(serverUnreachable: false, extensionOff: true)
        #expect(shown.state == .error && shown.line() == "Not syncing: Finder extension is off")
        #expect(StatusSnapshot(accountID: "a", state: .upToDate).shown(serverUnreachable: false, systemPending: 0).state == .upToDate)
        // the header
        #expect(ExtensionHealth.header(off: 2, accounts: 2) == "Not syncing: Finder extension is off")
        #expect(ExtensionHealth.header(off: 1, accounts: 2) == "1 account not syncing: Finder extension is off")
        #expect(ExtensionHealth.header(off: 0, accounts: 2) == nil)
    }

    @Test func freeUpSpaceSaysItOnce() {
        var s = EvictionSummary()
        s.extensionOff = true
        #expect(s.level == .problem && s.sentence == ExtensionHealth.message)
        #expect(s.notice(accountID: "a").kind == .spaceNotFreed)
    }
}
