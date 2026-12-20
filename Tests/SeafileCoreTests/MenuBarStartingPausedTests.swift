import Foundation
import Testing
@testable import SeafileCore

/// The menu bar item read "Up to date" for an account whose extension hadn't reported yet, and when every
/// account was paused. Now: Starting and Paused, each with its own badge and words.
@Suite struct MenuBarStartingPausedTests {
    static func derive(_ states: [StatusSnapshot.State?], accounts: Int? = nil) -> MenuBarState {
        MenuBarState.derive(accounts: accounts ?? states.count, signedOut: 0, needsALook: 0, states: states)
    }

    @Test func noStatusYetIsStarting() {
        #expect(Self.derive([nil]) == .starting)
        #expect(Self.derive([.upToDate, nil]) == .starting)
        #expect(Self.derive([], accounts: 1) == .starting) // an account missing from the list
        #expect(Self.derive([.upToDate], accounts: 2) == .starting)
        // stronger states still win
        #expect(Self.derive([.syncing, nil]) == .syncing)
        #expect(Self.derive([.offline, nil]) == .offline)
        #expect(MenuBarState.derive(accounts: 1, signedOut: 1, needsALook: 0, states: [nil]) == .signedOut)
        #expect(MenuBarState.derive(accounts: 2, signedOut: 0, needsALook: 1, states: [nil, .upToDate]) == .needsALook)
    }

    @Test func allPausedIsPaused() {
        #expect(Self.derive([.paused]) == .paused)
        #expect(Self.derive([.paused, .paused]) == .paused)
    }

    @Test func theActiveAccountsDecide() {
        #expect(Self.derive([.paused, .upToDate]) == .upToDate)
        #expect(Self.derive([.paused, .syncing]) == .syncing)
        #expect(Self.derive([.paused, nil]) == .starting)
        #expect(Self.derive([.paused, .error]) == .cantSync)
        #expect(Self.derive([.upToDate, .upToDate]) == .upToDate)
    }

    @Test func glyphAndVoiceOver() {
        #expect(MenuBarState.starting.badgeSymbol == "ellipsis.circle.fill")
        #expect(MenuBarState.paused.badgeSymbol == "pause.circle.fill")
        #expect(MenuBarState.starting.title(needsALook: 0) == "Starting")
        #expect(MenuBarState.paused.title(needsALook: 0) == "Paused")
        #expect(MenuBarState.accessibilityLabel(MenuBarState.paused.title(needsALook: 0)) == "Seafile: Paused")
        // still one badge and one phrase per state
        let badges = MenuBarState.allCases.map(\.badgeSymbol)
        #expect(Set(badges).count == badges.count)
        #expect(Set(MenuBarState.allCases.map { $0.phrase(needsALook: 1) }).count == MenuBarState.allCases.count)
    }
}
