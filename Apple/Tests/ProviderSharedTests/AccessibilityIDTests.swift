import Foundation
import Testing
@testable import ProviderShared

/// The accessibility identifiers UI tests and automation rely on: unique, in one scheme, keys used verbatim.
@Suite struct AccessibilityIDTests {
    static let account = "acct-1"
    static let other = "acct-2"

    static var all: [String] {
        let a = account
        return [
            A11yID.Menu.pause, A11yID.Menu.freeUpSpace(a), A11yID.Menu.freeingSpace, A11yID.Menu.spaceResult, A11yID.Menu.spaceResultClose, A11yID.Menu.header,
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
            A11yID.Menu.lastErrorAction, A11yID.Menu.lastErrorClose, A11yID.Menu.statusItem, A11yID.Settings.restoreDeleted(a), A11yID.Settings.accountRow(a),
            A11yID.Menu.importJobStop("j1"), A11yID.Menu.importJobRetry("j1"), A11yID.Menu.importJobShow("j1"),
            A11yID.Settings.general, A11yID.Settings.accounts, A11yID.Settings.accountList, A11yID.Settings.removeSelected,
            A11yID.Settings.diagnostics, A11yID.Settings.removedFolderShow, A11yID.Settings.alternateProblem(a),
            A11yID.Settings.librariesState(a), A11yID.Settings.librariesRetry(a),
            A11yID.Onboarding.cancel, A11yID.Onboarding.options, A11yID.Onboarding.openInFinder, A11yID.Onboarding.deletedFilesNote,
            A11yID.Onboarding.connectAnyway,
            A11yID.NeedsALook.itemDetail("i1"), A11yID.NeedsALook.confirmDontUpload,
            A11yID.Import.tip, A11yID.Action.signIn,
            // status-first menu: the footer's "⋯" button
            A11yID.Menu.more,
        ]
    }

    @Test func moreButtonID() { #expect(A11yID.Menu.more == "seafile.menu.more") }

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

    /// Mac re-test of ba30fae: an identifier on a container (a DisclosureGroup, Form, stack…) is reported by
    /// every child that has none of its own, and even overrides the children's own, unless the container is
    /// made an element that contains them. So every identifier set on a multi-line container view must
    /// follow `.accessibilityElement(children: .contain)` in the same modifier chain.
    /// Reads the app's and the action sheet's sources (they are next to this file in the repository).
    @Test func containerIdentifiersDoNotLeakToChildren() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let containers = ["Form", "List", "DisclosureGroup", "ContentUnavailableView", "VStack", "HStack", "ScrollView",
                          "Section", "TabView", "Group", "GeneralSettings", "AccountsSettings"]
        var offenders: [String] = []
        for dir in ["App", "FileProviderUI"] {
            let folder = apple.appendingPathComponent(dir)
            for f in try FileManager.default.contentsOfDirectory(atPath: folder.path) where f.hasSuffix(".swift") {
                let lines = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8).components(separatedBy: "\n")
                for (n, line) in lines.enumerated() where line.trimmingCharacters(in: .whitespaces).hasPrefix(".accessibilityIdentifier(") {
                    // the modifier chain above it, then the view it modifies (walking back over a multi-line body)
                    var k = n - 1
                    var chain: [String] = []
                    while k >= 0, lines[k].trimmingCharacters(in: .whitespaces).hasPrefix(".") { chain.append(lines[k]); k -= 1 }
                    guard k >= 0 else { continue }
                    var depth = 0, start = k
                    repeat {
                        let l = lines[start]
                        depth += l.filter { $0 == "}" || $0 == ")" }.count - l.filter { $0 == "{" || $0 == "(" }.count
                        if depth > 0 { start -= 1 }
                    } while depth > 0 && start >= 0
                    guard start >= 0 else { continue }
                    let root = lines[start].trimmingCharacters(in: .whitespaces)
                    let isContainer = containers.contains { root.hasPrefix($0 + "(") || root.hasPrefix($0 + " {") || root.hasPrefix($0 + "{") || root.hasPrefix($0 + "<") }
                    // a one-line view with its own id, e.g. `GeneralSettings(model: model).accessibilityIdentifier(…)`
                    if isContainer && !chain.contains(where: { $0.contains(".accessibilityElement(children:") }) {
                        offenders.append("\(dir)/\(f):\(n + 1)")
                    }
                }
                for (n, line) in lines.enumerated() where containers.contains(where: { line.contains($0 + "(model: model).accessibilityIdentifier(") }) {
                    offenders.append("\(dir)/\(f):\(n + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "container identifiers without .accessibilityElement(children: .contain): \(offenders)")
    }

    /// Mac re-test of ba30fae: Options couldn't be opened with AXPress (a DisclosureGroup with a text
    /// label), and Escape didn't close Set Up Seafile. Options is now driven by a binding and a Button
    /// label; the onboarding window handles the exit command and stops its work on cancel.
    @Test func onboardingOptionsAndEscape() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: apple.appendingPathComponent("App/OnboardingView.swift"), encoding: .utf8)
        #expect(src.contains("DisclosureGroup(isExpanded: $showOptions)"))
        #expect(src.contains("Button(\"Options\")"))
        #expect(src.contains(".onExitCommand"))
        #expect(src.contains("work?.cancel()"))
        #expect(!src.contains("Task { await check() }") && !src.contains("Task { await signIn("))
    }

    /// Finding 145: Settings controls use Settings ids (Restore Deleted Files had the menu's), and the
    /// Accounts list rows have their own (144).
    @Test func settingsUsesSettingsIdentifiers() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: apple.appendingPathComponent("App/SettingsView.swift"), encoding: .utf8)
        #expect(!src.contains("A11yID.Menu."))
        #expect(src.contains("A11yID.Settings.accountRow(a.id)"))
        #expect(A11yID.Settings.restoreDeleted("acct-1") == "seafile.settings.account.acct-1.restoreDeleted")
        #expect(A11yID.Settings.accountRow("acct-1") == "seafile.settings.accounts.row.acct-1")
    }
}
