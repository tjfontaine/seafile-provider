import Foundation
import Testing
import SeafileCore
#if canImport(AppKit)
import AppKit
#endif
@testable import ProviderShared

@Suite struct StatusPresentationTests {
    @Test func panelSymbol_followsBadgeAndUpToDateIsACheck() {
        #expect(MenuBarState.upToDate.panelSymbol == "checkmark.circle.fill")
        for s in MenuBarState.allCases where s != .upToDate { #expect(s.panelSymbol == s.badgeSymbol) }
        #expect(Set(MenuBarState.allCases.map(\.panelSymbol)).count == MenuBarState.allCases.count)
    }
    @Test func tints() {
        #expect(MenuBarState.upToDate.tint == .ok); #expect(MenuBarState.syncing.tint == .active)
        for s in [MenuBarState.needsALook, .cantSync, .signedOut] { #expect(s.tint == .attention) }
        for s in [MenuBarState.offline, .notSetUp] { #expect(s.tint == .quiet) }
    }
    @Test func shortLine_signedOutWins() {
        #expect(StatusPresentation.shortLine(nil, signedOut: true) == "Signed out")
        #expect(StatusPresentation.accountState(nil, signedOut: true) == .signedOut)
    }
    @Test func shortLine_states() {
        func l(_ st: StatusSnapshot.State, p: Int = 0, a: Int = 0) -> String {
            StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: st, pendingUploads: p, activeTransfers: a), signedOut: false) }
        #expect(StatusPresentation.shortLine(nil, signedOut: false) == "Starting…")
        #expect(l(.upToDate) == "Up to date")
        #expect(l(.upToDate, p: 3) == "3 items waiting to upload")
        #expect(l(.syncing, p: 6, a: 2) == "Syncing 6 items")
        #expect(l(.syncing, p: 1) == "Syncing 1 item")
        #expect(l(.offline, p: 3) == "Can't reach the server")
        #expect(l(.paused) == "Paused")
        #expect(l(.error) == "Can't sync right now")
    }
    @Test func shortLine_syncingZero() {
        #expect(StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: .syncing), signedOut: false) == "Syncing")
    }
    @Test func headerDetail_sumsSyncingAccounts() {
        let a = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 6, activeTransfers: 2)
        let b = StatusSnapshot(accountID: "b", state: .syncing, activeTransfers: 3)
        let c = StatusSnapshot(accountID: "c", state: .upToDate, pendingUploads: 9)
        #expect(StatusPresentation.headerDetail([a, b, c]) == "Syncing 9 items")
    }
    @Test func headerDetail_syncingZero() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .syncing)]) == "Syncing")
    }
    @Test func headerDetail_lastSynced() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let a = StatusSnapshot(accountID: "a", state: .upToDate, lastSync: now.addingTimeInterval(-180))
        let b = StatusSnapshot(accountID: "b", state: .upToDate, lastSync: now.addingTimeInterval(-7_200))
        #expect(StatusPresentation.headerDetail([a, b], now: now) == "Last synced " + RelativeTime.ago(now.addingTimeInterval(-180), now: now))
    }
    @Test func headerDetail_upToDateNeverSynced() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .upToDate)]) == nil)
    }
    @Test func headerDetail_nilWhenSomethingIsWrong() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .offline)]) == nil)
    }
    @Test func noticeLabels() {
        #expect(StatusPresentation.notice(.enableInSettings).label == "Turn on in System Settings")
        #expect(StatusPresentation.notice(.loginItem).label == "Allow in Login Items")
        #expect(StatusPresentation.notice(.addDomain).label == "Not in Finder")
        #expect(StatusPresentation.notice(.firstListing).label == "Waiting for the first sync")
        #expect(StatusPresentation.notice(.signIn).label == "Signed out")
        #expect(StatusPresentation.notice(.keychain).label == "Keychain problem")
        #expect(StatusPresentation.notice(.saveAccount).label == "Couldn't save the account")
    }
    @Test func libraries() {
        func lib(_ t: String, _ p: String, enc: Bool = false) -> Library {
            Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000001")!, name: "L", type: t, permission: p, encrypted: enc) }
        #expect(StatusPresentation.librarySymbol(lib("repo", "rw")) == "folder")
        #expect(StatusPresentation.librarySymbol(lib("srepo", "rw")) == "person.2")
        #expect(StatusPresentation.librarySymbol(lib("grepo", "rw")) == "person.3")
        #expect(StatusPresentation.librarySymbol(lib("grepo", "r")) == "lock")
        #expect(StatusPresentation.librarySymbol(lib("repo", "rw", enc: true)) == "lock.shield")
        #expect(StatusPresentation.libraryKind(lib("repo", "rw")) == "Your library")
        #expect(StatusPresentation.libraryKind(lib("srepo", "rw")) == "Shared with you")
        #expect(StatusPresentation.libraryKind(lib("grepo", "rw")) == "Group library")
        #expect(StatusPresentation.libraryKind(lib("srepo", "r")) == "Read-only")
        #expect(StatusPresentation.libraryKind(lib("repo", "rw", enc: true)) == "Encrypted")
    }
    #if canImport(AppKit)
    @Test func everySymbolExists() {
        for name in StatusPresentation.allSymbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }
    #endif
}
