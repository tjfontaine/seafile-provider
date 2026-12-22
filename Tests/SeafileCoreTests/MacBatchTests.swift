import Foundation
import Testing
@testable import SeafileCore

/// Findings 146-158 (except 151, 153 and 154, which have their own tests): the Mac's results on 50ac55b.
/// Core derivations are tested directly; what lives only in SwiftUI views is checked in the App's source.
@Suite struct MacBatchTests {
    static let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Apple")

    static func app(_ name: String) throws -> String {
        try String(contentsOf: apple.appendingPathComponent("App").appendingPathComponent(name), encoding: .utf8)
    }

    static func account(_ name: String, user: String = "alex@example.org", url: String = "https://files.example.org") -> AccountConfig {
        AccountConfig(displayName: name, primaryURL: URL(string: url)!, username: user, deviceName: "Mac")
    }

    /// The text between `start` and the next `end` after it.
    static func slice(_ s: String, from start: String, to end: String) -> String {
        guard let a = s.range(of: start) else { return "" }
        guard let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return String(s[a.lowerBound...]) }
        return String(s[a.lowerBound..<b.lowerBound])
    }

    // MARK: 146

    /// Finding 146: at "Seafile is ready" Escape and Return did nothing. A key monitor for the setup
    /// window treats Escape, Return and Enter as Done, and Done is drawn as the default button.
    @Test func f146_escapeAndReturnMeanDoneInTheSetupWindowOnly() throws {
        #expect(OnboardingKeys.meansDone(keyCode: 53)) // Escape
        #expect(OnboardingKeys.meansDone(keyCode: 36)) // Return
        #expect(OnboardingKeys.meansDone(keyCode: 76)) // keypad Enter
        #expect(!OnboardingKeys.meansDone(keyCode: 49)) // Space stays the checkbox's
        #expect(OnboardingKeys.isOnboardingWindow(identifier: "onboarding-AppWindow-1", title: ""))
        #expect(OnboardingKeys.isOnboardingWindow(identifier: nil, title: "Set Up Seafile"))
        #expect(!OnboardingKeys.isOnboardingWindow(identifier: "onboardingx", title: "Settings"))
        #expect(!OnboardingKeys.isOnboardingWindow(identifier: "needs-a-look-AppWindow-1", title: "Needs a Look"))
        let v = try Self.app("OnboardingView.swift")
        let scenes = try Self.app("SeafileProviderApp.swift")
        #expect(scenes.contains("Window(\"\(OnboardingKeys.windowTitle)\", id: WindowID.onboarding)"))
        let done = Self.slice(v, from: "Button(\"Done\")", to: ".accessibilityIdentifier")
        #expect(done.contains(".keyboardShortcut(.defaultAction)"))
        #expect(done.contains(".buttonStyle(.borderedProminent)"))
        #expect(v.contains("NSEvent.addLocalMonitorForEvents(matching: .keyDown)"))
        #expect(v.contains("OnboardingKeys.meansDone(keyCode: event.keyCode)"))
    }

    // MARK: 147

    /// Finding 147: at 320 pt the footer cut "Import Folde…" and "Add Accoun…". The status-first footer
    /// has icons only; the text actions are items of its "⋯" menu, so none is cut, and the buttons with a
    /// count or a menu keep their natural width.
    @Test func f147_footerButtonsKeepTheirWidth() throws {
        let rows = try Self.app("MenuRows.swift")
        let footer = Self.slice(rows, from: "struct MenuFooter", to: "private var shortcuts")
        let more = Self.slice(footer, from: "            Menu {\n", to: "} label: {")
        for title in ["Import Folder…", "Add Account…", "Quit Seafile"] {
            #expect(more.contains("Button(\"\(title)\")"), "\(title)")
        }
        for title in ["Sync Now", "Settings…"] {
            #expect(footer.contains(".accessibilityLabel(\"\(title)\")") && footer.contains(".help(\"\(title)\")"), "\(title)")
        }
        #expect(Self.slice(footer, from: "if n > 0 {", to: ".accessibilityIdentifier").contains(".fixedSize()"))
        #expect(Self.slice(footer, from: "Image(systemName: \"ellipsis.circle\")", to: ".accessibilityIdentifier(A11yID.Menu.more)").contains(".fixedSize()"))
    }

    // MARK: 148

    /// Finding 148: offline showed only as a glyph. The per-account line and the menu bar label say it.
    @Test func f148_offlineInWordsForEveryone() {
        let now = Date()
        let s = StatusSnapshot(accountID: "a", state: .upToDate, lastSync: now.addingTimeInterval(-600))
        #expect(s.shown(serverUnreachable: true).line(now: now) == "Can't reach the server. Last synced 10 minutes ago.")
        #expect(MenuBarState.offline.title(needsALook: 0) == "Can't reach the server")
        #expect(MenuBarState.upToDate.title(needsALook: 0) == "Up to date")
        #expect(Set(MenuBarState.allCases.map { $0.phrase(needsALook: 1) }).count == MenuBarState.allCases.count)
        // one account's watcher seeing the server down marks every account on that server
        let a = Self.account("A"), b = Self.account("B", user: "sam@example.org"), c = Self.account("C", url: "https://other.example.org")
        #expect(ServerReach.spread([a.id], accounts: [a, b, c]) == [a.id, b.id])
        #expect(ServerReach.spread([], accounts: [a, b, c]).isEmpty)
    }

    // MARK: 149

    /// Finding 149: Increase Contrast. No fixed opacity or plain secondary style in the App: secondary
    /// text goes primary when the contrast setting is increased, read from the environment so it follows
    /// a change live; the menu's buttons are bordered.
    @Test func f149_secondaryTextFollowsIncreaseContrast() throws {
        let dir = Self.apple.appendingPathComponent("App")
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
            let s = try Self.app(name)
            #expect(!s.contains(".foregroundStyle(.secondary)"), "\(name)")
            // .opacity(0) only hides the zero-size shortcut buttons; no other fixed opacity
            #expect(!s.replacingOccurrences(of: ".opacity(0)", with: "").contains(".opacity("), "\(name)")
        }
        let v = try Self.app("MenuView.swift")
        let helpers = try Self.app("ViewHelpers.swift")
        let m = Self.slice(helpers, from: "struct SecondaryText", to: "extension StatusTint")
        #expect(m.contains("@Environment(\\.colorSchemeContrast)"))
        #expect(m.contains("contrast == .increased"))
        #expect(v.contains(".buttonStyle(.bordered)"))
    }

    // MARK: 150

    /// Finding 150: keyboard navigation. Each account, the footer rows and the Settings panes are focus
    /// sections, and the panel is made key when it opens.
    @Test func f150_focusSectionsAndAKeyPanel() throws {
        let v = try Self.app("MenuView.swift"), rows = try Self.app("MenuRows.swift")
        #expect(Self.slice(rows, from: "struct AccountRow", to: "/// Running:").contains(".focusSection()"))
        #expect(Self.slice(rows, from: "struct MenuFooter", to: "private var shortcuts").contains(".focusSection()"))
        #expect(v.contains(".onAppear { MenuPanelKey.makeKey() }"))
        #expect(MenuBarVisibility.isMenuPanel(typeName: "SwiftUI.MenuBarExtraWindow"))
        #expect(!MenuBarVisibility.isMenuPanel(typeName: "NSStatusBarWindow"))
        let s = try Self.app("SettingsView.swift")
        #expect(s.components(separatedBy: ".focusSection()").count - 1 >= 2)
    }

    // MARK: 152

    /// Finding 152: Settings' account rows. The name is cut at its end (its start, the user part, stays),
    /// user and server are their own line, and the tooltip adds the full address instead of the name.
    @Test func f152_accountRowsKeepTheUserAndDontRepeatTheName() throws {
        let a = Self.account("alex@example.org on files.example.org")
        #expect(AccountRowText.help(a) == "alex@example.org on https://files.example.org")
        #expect(AccountRowText.help(a) != a.displayName || a.displayName.isEmpty)
        #expect(AccountRowText.caption(a) == "alex@example.org · files.example.org")
        let s = try Self.app("SettingsView.swift")
        let row = Self.slice(s, from: "ForEach(model.accounts) { a in", to: ".tag(a.id)")
        #expect(row.components(separatedBy: ".help(").count - 1 == 2) // one tooltip, ".help(AccountRowText.help(a))" (finding 166)
        #expect(row.contains(".help(AccountRowText.help(a))"))
        #expect(!row.contains(".help(a.displayName)"))
        #expect(!row.contains(".truncationMode(.middle)"))
        #expect(row.contains("AccountRowText.caption(a)"))
    }

    // MARK: 155

    /// Finding 155: notification categories are stable ids, not built from button titles; the
    /// Needs a Look sign-in row names the account instead of "· /".
    @Test func f155_stableCategoriesAndTheAccountOnSignInRows() throws {
        let n = UserNotice(kind: .signedOut, accountID: "a", id: "signed-out.a", title: "t", body: "b", action: .signIn, button: "Sign In…")
        #expect(n.categoryID == "seafile.signIn")
        #expect(UserNotice(kind: .uploadFailed, accountID: "a", id: "x", title: "t", body: "b", action: .retry(needsALookID: "1"), button: "Try Again").categoryID == "seafile.retry")
        #expect(UserNotice(kind: .keptBoth, accountID: "a", id: "x", title: "t", body: "b", action: .showInFinder(itemID: nil), button: "Show in Finder").categoryID == "seafile.showInFinder")
        #expect(UserNotice(kind: .importDone, accountID: "a", id: "x", title: "t", body: "b", action: .openApp, button: nil).categoryID == nil)
        #expect(UserNotice.categories.allSatisfy { !$0.id.contains(" ") && !$0.id.contains("…") })
        #expect(Set(UserNotice.categories.map(\.id)).count == UserNotice.categories.count)
        let signIn = NeedsALookItem(id: "s", kind: .signInNeeded, library: "", path: "/", date: Date())
        #expect(signIn.locationLine(accountName: "My Files") == "My Files")
        let file = NeedsALookItem(id: "f", kind: .uploadFailed, library: "Docs", path: "/a/b.txt", date: Date())
        #expect(file.locationLine(accountName: "My Files") == "Docs · /a/b.txt")
        // we never remove delivered notifications by anything but our own ids
        let notifier = try Self.app("Notifier.swift")
        #expect(!notifier.contains("removeAllDeliveredNotifications"))
        #expect(!notifier.contains("removeAllPendingNotificationRequests"))
        #expect(!notifier.contains("\"seafile.\\("))
    }

    // MARK: 156

    /// Finding 156: Sync Now left the panel open. It closes it.
    @Test func f156_syncNowClosesThePanel() throws {
        let v = try Self.app("MenuView.swift")
        #expect(v.contains("@Environment(\\.dismiss) private var dismiss"))
        #expect(v.contains("MenuFooter(model: model, close: { dismiss() })"))
        let rows = try Self.app("MenuRows.swift")
        #expect(Self.slice(rows, from: "Button { model.syncNow()", to: ".disabled").contains("close()"))
    }

    // MARK: 157

    /// Finding 157: with the item hidden under Menu Bar Controls a launch showed nothing. A hidden item
    /// opens Settings at launch; an unknown one doesn't (no Settings at every login on a guess).
    @Test func f157_hiddenItemRoutesTheLaunchToSettings() throws {
        #expect(MenuBarVisibility.judge(statusWindows: [false]) == .hidden)
        #expect(MenuBarVisibility.judge(statusWindows: [false]).opensSettingsAtLaunch)
        #expect(MenuBarVisibility.judge(statusWindows: [true]) == .visible)
        #expect(MenuBarVisibility.judge(statusWindows: [false, true]) == .visible)
        #expect(MenuBarVisibility.judge(statusWindows: []) == .unknown)
        #expect(MenuBarVisibility.judge(statusWindows: nil) == .unknown)
        #expect(!MenuBarVisibility.unknown.opensSettingsAtLaunch && !MenuBarVisibility.visible.opensSettingsAtLaunch)
        #expect(MenuBarVisibility.isStatusWindow(typeName: "NSStatusBarWindow"))
        let m = try Self.app("AppModel.swift")
        let launch = Self.slice(m, from: "func checkMenuBarAtLaunch()", to: "/// Bound to")
        #expect(launch.contains("opensSettingsAtLaunch") && launch.contains("show(WindowID.settings)"))
        // finding 164: reopen relaunches instead of re-inserting
        #expect(m.contains("relaunchesOnReopen"))
    }

    // MARK: 158

    /// Finding 158: VoiceOver heard 14 identical "Open in Finder" buttons for 7 accounts. Each button's
    /// label names its account (the visible text stays short), each account is a container named after
    /// it, and name and status are one element.
    @Test func f158_accountButtonsNameTheirAccount() throws {
        let names = ["My Files", "Alex", "Work", "Photos", "Archive", "Shared", "Books"]
        for make in [AccountSpeech.openInFinder, AccountSpeech.openWebsite, AccountSpeech.signOut, AccountSpeech.signIn,
                     AccountSpeech.remove, AccountSpeech.restoreDeleted, AccountSpeech.rescan] {
            let labels = names.map(make)
            #expect(Set(labels).count == names.count)
            #expect(zip(labels, names).allSatisfy { $0.contains($1) })
        }
        #expect(AccountSpeech.openInFinder("My Files") == "Open My Files in Finder")
        #expect(AccountSpeech.summary("My Files", status: "Up to date") == "My Files, Up to date")
        let item = NeedsALookItem(id: "f", kind: .uploadFailed, library: "Docs", path: "/a/report.pdf", date: Date())
        #expect(AccountSpeech.itemAction("Try Again", file: item.speechSubject(accountName: "My Files")) == "Try Again: report.pdf")
        #expect(NeedsALookItem(id: "s", kind: .signInNeeded, library: "", path: "/", date: Date()).speechSubject(accountName: "My Files") == "My Files")

        let rows = try Self.app("MenuRows.swift")
        let block = Self.slice(rows, from: "struct AccountRow", to: "/// Running:")
        #expect(block.contains(".accessibilityLabel(AccountSpeech.openInFinder(name))"))
        // Open Website moved to the footer's "⋯" menu, one item per account
        #expect(Self.slice(rows, from: "struct MenuFooter", to: "private var shortcuts").contains(".accessibilityLabel(AccountSpeech.openWebsite(a.displayName))"))
        #expect(block.contains(".accessibilityElement(children: .combine)"))
        #expect(block.contains(".accessibilityLabel(AccountSpeech.summary("))
        #expect(block.contains(".accessibilityElement(children: .contain)"))
        let settings = try Self.app("SettingsView.swift")
        for label in ["AccountSpeech.signOut(", "AccountSpeech.signIn(", "AccountSpeech.remove(", "AccountSpeech.restoreDeleted(", "AccountSpeech.summary("] {
            #expect(settings.contains(label), "\(label)")
        }
        #expect(try Self.app("NeedsALookView.swift").contains("AccountSpeech.itemAction("))
        #expect(try Self.app("DiagnosticsView.swift").contains("AccountSpeech.rescan("))
    }

    // MARK: 159

    /// Finding 159: VoiceOver on the other surfaces. (a) a Needs a Look row is a container with its
    /// actions; (b) the status item's label is the state the glyph shows and its help adds the count;
    /// (c) the list's − names the selected account; (d) closing the last window hides the app;
    /// (e) Options reads once; (f) the Diagnostics report has a name.
    @Test func f159_voiceOverOnTheOtherSurfaces() throws {
        let look = try Self.app("NeedsALookView.swift")
        let row = Self.slice(look, from: "struct NeedsALookRow", to: ".confirmationDialog")
        #expect(row.contains(".accessibilityElement(children: .contain)") && !row.contains("children: .combine"))
        #expect(look.contains(".accessibilityActions {"))

        #expect(MenuBarState.needsALook.title(needsALook: 1) == "1 item needs a look")
        #expect(MenuBarState.upToDate.title(needsALook: 0) == "Up to date")
        for state in MenuBarState.allCases {
            #expect(!state.title(needsALook: 2).contains("account"))
        }
        let app = try Self.app("SeafileProviderApp.swift")
        #expect(!app.contains(".help(model.menuLabel)"))
        // finding 166: no help on the status item at all (the count was read first)
        #expect(!Self.slice(app, from: "Image(nsImage: MenuBarGlyph", to: ".modifier(WindowRouter").contains(".help("))

        let settings = try Self.app("SettingsView.swift")
        let minus = Self.slice(settings, from: "Image(systemName: \"minus\")", to: ".accessibilityIdentifier")
        #expect(minus.contains("AccountSpeech.remove($0.displayName)"))

        #expect(MenuBarVisibility.hidesAppAfterClosing("SwiftUI.AppKitWindow", remainingVisible: ["NSStatusBarWindow", "SwiftUI.MenuBarExtraWindow"]))
        #expect(MenuBarVisibility.hidesAppAfterClosing("SwiftUI.AppKitWindow", remainingVisible: []))
        #expect(!MenuBarVisibility.hidesAppAfterClosing("SwiftUI.AppKitWindow", remainingVisible: ["SwiftUI.AppKitWindow"]))
        #expect(!MenuBarVisibility.hidesAppAfterClosing("SwiftUI.MenuBarExtraWindow", remainingVisible: []))
        #expect(app.contains("NSWindow.willCloseNotification") && app.contains("NSApplication.shared.hide(nil)"))

        let onboarding = try Self.app("OnboardingView.swift")
        let options = Self.slice(onboarding, from: "Button(\"Options\")", to: ".accessibilityIdentifier")
        #expect(!options.contains("accessibilityValue"))
        #expect(options.contains(".accessibilityLabel(\"Options\")"))

        #expect(try Self.app("DiagnosticsView.swift").contains(".accessibilityLabel(\"Diagnostics report\")"))
    }
}
