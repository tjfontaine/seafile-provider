import Testing
@testable import ProviderShared

/// The accessibility identifiers UI tests and automation rely on: unique, in one scheme, keys used verbatim.
@Suite struct AccessibilityIDTests {
    static let account = "acct-1"
    static let other = "acct-2"

    static var all: [String] {
        let a = account
        return [
            A11yID.Menu.window, A11yID.Menu.setUp, A11yID.Menu.needsALook, A11yID.Menu.importFolder, A11yID.Menu.syncNow,
            A11yID.Menu.diagnostics, A11yID.Menu.settings, A11yID.Menu.quit, A11yID.Menu.lastError,
            A11yID.Menu.account(a), A11yID.Menu.accountName(a), A11yID.Menu.accountFinder(a), A11yID.Menu.accountBrowser(a),
            A11yID.Menu.accountStatus(a), A11yID.Menu.accountNotice(a, step: "signIn"),
            A11yID.Menu.accountNoticeButton(a, step: "signIn"), A11yID.Menu.accountNotice(a, step: "enableInSettings"),
            A11yID.Menu.importJob("j1"), A11yID.Menu.importJobRemove("j1"), A11yID.Menu.importJobProgress("j1"),
            A11yID.Settings.startAtLogin, A11yID.Settings.noAccounts, A11yID.Settings.account(a), A11yID.Settings.server(a),
            A11yID.Settings.alternate(a), A11yID.Settings.alternateSave(a), A11yID.Settings.library(a, repoID: "r1"),
            A11yID.Settings.signOut(a), A11yID.Settings.remove(a), A11yID.Settings.removeConfirm(a), A11yID.Settings.removeCancel(a),
            A11yID.Onboarding.server, A11yID.Onboarding.alternate, A11yID.Onboarding.allowHTTP, A11yID.Onboarding.allowHTTPAlternate,
            A11yID.Onboarding.checkServer, A11yID.Onboarding.serverSummary, A11yID.Onboarding.name, A11yID.Onboarding.deviceName,
            A11yID.Onboarding.username, A11yID.Onboarding.password, A11yID.Onboarding.signIn, A11yID.Onboarding.signInSSO,
            A11yID.Onboarding.startAtLogin, A11yID.Onboarding.ready, A11yID.Onboarding.done, A11yID.Onboarding.busy,
            A11yID.Onboarding.problem, A11yID.Onboarding.notice(step: "signIn"), A11yID.Onboarding.noticeButton(step: "signIn"),
            A11yID.NeedsALook.empty, A11yID.NeedsALook.item("i1"), A11yID.NeedsALook.itemHeadline("i1"),
            A11yID.NeedsALook.itemLocation("i1"), A11yID.NeedsALook.itemAction("i1", action: "dismiss"),
            A11yID.NeedsALook.itemAction("i1", action: "retry"),
            A11yID.Import.account, A11yID.Import.library, A11yID.Import.destination, A11yID.Import.cancel, A11yID.Import.start,
            A11yID.Diagnostics.report, A11yID.Diagnostics.copyReport, A11yID.Diagnostics.syncNow, A11yID.Diagnostics.rescan, A11yID.Diagnostics.account,
            A11yID.Action.title, A11yID.Action.message, A11yID.Action.close,
            // findings 89-91: Add account, the pre-filled sign-in, the signed-out account's Sign in button
            A11yID.Menu.addAccount, A11yID.Settings.addAccount, A11yID.Settings.signIn(a), A11yID.Onboarding.signInAgain(a),
            A11yID.Onboarding.signInAgainOffer,
            // HIG batch (findings 100-138)
            A11yID.Menu.lastErrorAction, A11yID.Menu.lastErrorClose, A11yID.Menu.statusItem, A11yID.Menu.accountRestore(a),
            A11yID.Menu.importJobStop("j1"), A11yID.Menu.importJobRetry("j1"), A11yID.Menu.importJobShow("j1"),
            A11yID.Settings.general, A11yID.Settings.accounts, A11yID.Settings.accountList, A11yID.Settings.removeSelected,
            A11yID.Settings.diagnostics, A11yID.Settings.removedFolderShow, A11yID.Settings.alternateProblem(a),
            A11yID.Settings.librariesState(a), A11yID.Settings.librariesRetry(a),
            A11yID.Onboarding.cancel, A11yID.Onboarding.options, A11yID.Onboarding.openInFinder, A11yID.Onboarding.deletedFilesNote,
            A11yID.Onboarding.connectAnyway,
            A11yID.NeedsALook.itemDetail("i1"), A11yID.NeedsALook.confirmDontUpload,
            A11yID.Import.tip, A11yID.Action.signIn,
        ]
    }

    @Test func unique() {
        let ids = Self.all
        #expect(Set(ids).count == ids.count, "duplicates: \(Dictionary(grouping: ids, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted())")
    }

    @Test func oneScheme() {
        for id in Self.all {
            #expect(id.hasPrefix("seafile."), "\(id)")
            #expect(!id.contains(" "), "\(id)")
            #expect(!id.hasSuffix("."), "\(id)")
        }
    }

    @Test func keysAreVerbatimAndScoped() {
        #expect(A11yID.Menu.accountFinder(Self.account) == "seafile.menu.account.acct-1.finder")
        #expect(A11yID.Settings.library(Self.account, repoID: "r1") == "seafile.settings.account.acct-1.library.r1")
        #expect(A11yID.NeedsALook.itemAction("i1", action: "signIn") == "seafile.needsALook.item.i1.signIn")
        // the same control for two accounts never collides
        #expect(A11yID.Settings.signOut(Self.account) != A11yID.Settings.signOut(Self.other))
        #expect(A11yID.Settings.signIn(Self.account) == "seafile.settings.account.acct-1.signIn")
        #expect(A11yID.Onboarding.signInAgain(Self.account) == "seafile.onboarding.signInAgain.acct-1")
        // a child is always under its parent's identifier
        #expect(A11yID.Menu.accountStatus(Self.account).hasPrefix(A11yID.Menu.account(Self.account) + "."))
        #expect(A11yID.Menu.accountNoticeButton(Self.account, step: "signIn").hasPrefix(A11yID.Menu.accountNotice(Self.account, step: "signIn")))
    }
}
