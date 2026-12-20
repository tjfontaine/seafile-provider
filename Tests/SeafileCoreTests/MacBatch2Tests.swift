import Foundation
import Testing
@testable import SeafileCore

/// Findings 160-166: the Mac's results on 71bf1aa.
@Suite struct MacBatch2Tests {
    static func src(_ path: String) throws -> String {
        try String(contentsOf: MacBatchTests.apple.appendingPathComponent(path), encoding: .utf8)
    }
    static let repo = RepoID("6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c")!

    static func trashed(_ raw: String) -> ProviderItem {
        ProviderItem(id: ItemID(raw: raw), parent: .trash, filename: raw, kind: .file, size: 1, mtime: Date(),
                     contentVersion: Data("v".utf8), metadataVersion: Data("m".utf8), readOnly: false, pinned: false,
                     hasLocalChanges: false, repo: repo, path: "/\(raw)", fileID: nil)
    }

    // MARK: 160

    /// Finding 160: trashed items never showed in Finder's Trash. The trash container is an item, its
    /// enumerator reports changes (what came in, what left), it is signalled, and the upgrade logs what it
    /// did where the Mac can read it.
    @Test func f160_finderTrashIsAnItemWithChanges() throws {
        let a = Self.trashed("i:a"), b = Self.trashed("i:b")
        let first = TrashChanges.since(Data("old".utf8), current: [a])
        #expect(first.updated.map(\.id) == [a.id] && first.deleted.isEmpty)
        let second = TrashChanges.since(first.anchor, current: [b])
        #expect(second.updated.map(\.id) == [b.id])
        #expect(second.deleted == [a.id]) // put back or emptied: reported gone from the trash
        #expect(TrashChanges.since(second.anchor, current: []).deleted == [b.id])
        #expect(TrashChanges.ids(TrashChanges.anchor([])) == [])

        let ext = try Self.src("Extension/FileProviderExtension.swift")
        #expect(ext.contains("if id == .trash {") && ext.contains("done.value(TrashContainerItem(), nil); return"))
        #expect(ext.contains("case .trashContainer:") && ext.contains("return TrashEnumerator(runtime: runtime)"))
        let enums = try Self.src("Extension/Enumerators.swift")
        let te = MacBatchTests.slice(enums, from: "final class TrashEnumerator", to: "func currentSyncAnchor")
        #expect(te.contains("trashChanges(since:") && te.contains("didDeleteItems"))
        #expect(try Self.src("Extension/ExtensionRuntime.swift").contains("signalEnumerator(for: .trashContainer)"))
        let dc = try Self.src("App/DomainController.swift")
        let up = MacBatchTests.slice(dc, from: "static func upgrade(", to: "defaults.set(ok ?")
        #expect(!up.contains("log.info("))
        #expect(up.contains("syncsTrash="))
    }

    // MARK: 161

    /// Finding 161: Finder offered "deleted immediately" for an item it had from before format 3. Every
    /// writable file and folder can be trashed, and format 4 makes the system read every item afresh once,
    /// without waiting for pending uploads (a rescan removes nothing). Trash and delete requests are logged.
    @Test func f161_everyItemIsTrashableAndReReadOnce() throws {
        for kind in [ProviderItem.Kind.file, .folder] {
            #expect(MacBringUpTests.item(kind).capabilities.contains(.trash))
        }
        #expect(DomainFormat.current >= 4)
        // the plan for format 3 domains is now format 6's re-registration (finding 181, MacRetestTests.f82)
        let dc = try Self.src("App/DomainController.swift")
        #expect(MacBatchTests.slice(dc, from: "case .rescan:", to: "log.notice").contains("post(.resetChangeLog)"))
        let ext = try Self.src("Extension/FileProviderExtension.swift")
        #expect(ext.contains("move to trash requested") && ext.contains("delete requested"))
    }

    // MARK: 162

    /// Finding 162a: one conflict, one Needs a Look item; a dismiss doesn't wait for the server.
    @Test func f162a_oneItemPerConflict() async throws {
        let store = try StateStore(path: nil)
        let id = ItemID.mint()
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: nil, reason: .editedOnBoth))
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: nil, reason: .editedOnBoth))
        #expect(try await store.openConflicts().count == 1)
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: "/Docs/nconf3 (Mac).txt", reason: .editedOnBoth))
        let open = try await store.openConflicts()
        #expect(open.count == 1 && open.first?.copyPath == "/Docs/nconf3 (Mac).txt")
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: "/Docs/nconf3 (Mac).txt", reason: .savedElsewhere))
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: nil, reason: .editedOnBoth))
        #expect(try await store.openConflicts().count == 1)
        // a second, real conflict on the same file keeps its own item
        try await store.addConflict(ConflictRecord(itemID: id, repo: Self.repo, path: "/Docs/nconf3.txt", copyPath: "/Docs/nconf3 (Mac 2).txt", reason: .editedOnBoth))
        #expect(try await store.openConflicts().count == 2)

        let (local, network) = AppCommand.ordered([.syncNow, .dismiss(needsALookID: "c4"), .refreshLibraries, .resetChangeLog])
        #expect(local == [.dismiss(needsALookID: "c4"), .resetChangeLog])
        #expect(network == [.syncNow, .refreshLibraries])
        let rt = try Self.src("Extension/ExtensionRuntime.swift")
        #expect(rt.contains("AppCommand.ordered(commands)"))
    }

    /// Finding 162b: a conflict copy the server made is where our edit went.
    @Test func f162b_serverConflictCopyIsYourVersion() async throws {
        #expect(SFConflictName.originals(of: "nconf4 (SFConflict scratch-admin 2026-Dec-18-13-52-39).txt") == ["nconf4.txt"])
        #expect(SFConflictName.originals(of: "nconf4.txt (SFConflict scratch-admin 2026-Dec-18-13-52-39).txt").contains("nconf4.txt"))
        #expect(SFConflictName.originals(of: "Makefile (SFConflict a b)") == ["Makefile"])
        #expect(SFConflictName.originals(of: "nconf4.txt").isEmpty)
        let store = try StateStore(path: nil)
        try await store.addConflict(ConflictRecord(itemID: .mint(), repo: Self.repo, path: "/nconf4.txt", copyPath: nil, reason: .editedOnBoth))
        let row = try #require(try await store.openConflicts().first?.rowID)
        try await store.setConflictCopy(rowID: row, copyPath: "/nconf4 (SFConflict scratch-admin x).txt")
        let c = try #require(try await store.openConflicts().first)
        let look = NeedsALookItem(id: "c\(row)", kind: .keptBoth, library: "PhaseC", path: c.path, copyPath: c.copyPath, date: Date())
        #expect(look.detailLine == "Your version: “nconf4 (SFConflict scratch-admin x).txt”")
        #expect(try Self.src("../Sources/SeafileCore/SyncEngine.swift").contains("SFConflictName.originals(of: name)"))
    }

    // MARK: 163

    /// Finding 163: a kept-both batch was only sent with the next status change after its window; with
    /// nothing after it, never. It is due on its own, and the app sets a timer for it.
    @Test func f163_keptCopiesAreAnnouncedWithoutAnotherChange() throws {
        var p = NotificationPolicy()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = p.update(accountID: "a", accountName: "A", snapshot: StatusSnapshot(accountID: "a", state: .upToDate), now: t0)
        var s = StatusSnapshot(accountID: "a", state: .upToDate)
        s.needsALook = [NeedsALookItem(id: "c1", kind: .keptBoth, library: "L", path: "/nconf3.txt", copyPath: "/nconf3 (Mac).txt", date: t0)]
        #expect(p.update(accountID: "a", accountName: "A", snapshot: s, now: t0).isEmpty)
        #expect(p.nextDue == t0.addingTimeInterval(NotificationPolicy.batchWindow))
        #expect(p.due(now: t0.addingTimeInterval(10)).isEmpty)
        let sent = p.due(now: t0.addingTimeInterval(NotificationPolicy.batchWindow + 1))
        #expect(sent.count == 1 && sent.first?.kind == .keptBoth)
        #expect(p.nextDue == nil && p.due(now: t0.addingTimeInterval(1000)).isEmpty)
        let n = try Self.src("App/Notifier.swift")
        #expect(n.contains("policy.due()") && n.contains("policy.nextDue"))
    }

    // MARK: 164

    /// Finding 164: an item turned back on showed only after a relaunch. Reopen with the item reading
    /// hidden starts the app again (never within a minute of starting), and the new process opens Settings.
    @Test func f164_reopenWithAHiddenItemRelaunches() throws {
        #expect(MenuBarVisibility.relaunchesOnReopen(.hidden, runningFor: 300))
        #expect(!MenuBarVisibility.relaunchesOnReopen(.hidden, runningFor: 10))
        #expect(!MenuBarVisibility.relaunchesOnReopen(.visible, runningFor: 300))
        #expect(!MenuBarVisibility.relaunchesOnReopen(.unknown, runningFor: 300))
        // the Mac's readings
        #expect(MenuBarVisibility.judge(statusWindows: [true && !true]) == .hidden)
        let m = try Self.src("App/AppModel.swift")
        let reopen = MacBatchTests.slice(m, from: "func reopen()", to: "/// VERIFY-ON-MAC")
        #expect(reopen.contains("relaunch()"))
        #expect(m.contains("createsNewApplicationInstance = true"))
        #expect(m.contains("MenuBarVisibility.settingsAtNextLaunchKey"))
    }

    // MARK: 165

    /// Finding 165: the panel wasn't key, and Settings opened behind Finder. The panel is made key with
    /// the app active; a window opened from the menu is made key once it is up.
    @Test func f165_windowsOpenInFront() throws {
        #expect(MenuBarVisibility.isWindow(for: "settings", identifier: "com_apple_SwiftUI_Settings_window"))
        #expect(MenuBarVisibility.isWindow(for: "import", identifier: "import-AppWindow-1"))
        #expect(!MenuBarVisibility.isWindow(for: "import", identifier: "importx-AppWindow-1"))
        #expect(!MenuBarVisibility.isWindow(for: "settings", identifier: nil))
        #expect(MenuBarVisibility.isMenuPanel(typeName: "MenuBarExtraWindow<AnyView>"))
        let menu = try Self.src("App/MenuView.swift")
        let key = MacBatchTests.slice(menu, from: "static func makeKey()", to: "/// Secondary text")
        #expect(key.contains("NSApplication.shared.activate()") && key.contains("makeKeyAndOrderFront"))
        let app = try Self.src("App/SeafileProviderApp.swift")
        #expect(app.contains("MenuBarVisibility.isWindow(for: request"))
    }

    // MARK: 166

    /// Finding 166: nits. Signed out no longer shows after a new sign-in; the last sync survives a
    /// restart; the status item has no help; the account group says its status; Diagnostics' picker is
    /// labelled once.
    @Test func f166_nits() throws {
        let t = Date()
        let old = StatusSnapshot(accountID: "a", state: .signedOut, updated: t.addingTimeInterval(-5))
        #expect(old.shown(serverUnreachable: false, signedInAt: t).state != .signedOut)
        let fresh = StatusSnapshot(accountID: "a", state: .signedOut, updated: t.addingTimeInterval(5))
        #expect(fresh.shown(serverUnreachable: false, signedInAt: t).state == .signedOut)
        #expect(try Self.src("Extension/ExtensionRuntime.swift").contains("lastSync = LastSyncSeed.seed(status: AppGroup.status(domainID.rawValue).read()?.lastSync"))
        let rows = try Self.src("App/MenuRows.swift")
        let block = MacBatchTests.slice(rows, from: "struct AccountRow", to: "/// Running:")
        #expect(block.contains(".accessibilityElement(children: .contain)\n        // heard without entering the group (finding 166)\n        .accessibilityLabel(AccountSpeech.summary("))
        let diag = try Self.src("App/DiagnosticsView.swift")
        #expect(!MacBatchTests.slice(diag, from: "Picker(\"Account\"", to: ".frame(maxWidth").contains(".accessibilityLabel("))
    }

    // MARK: 167-169

    /// Finding 167: Finder's Trash window doesn't list our trash; the app points to Restore Deleted Files
    /// and no longer promises Put Back. The server trash behaviour stays.
    @Test func f167_restoreDeletedFilesIsTheWayBack() throws {
        #expect(!WebLinks.deletedFilesNote.contains("Put Back"))
        #expect(WebLinks.deletedFilesNote.contains("Restore Deleted Files"))
        #expect(SettingsText.librariesFooter.contains("Restore Deleted Files"))
        #expect(ProviderContainers.syncsTrash)
        let arch = try String(contentsOf: MacBatchTests.apple.deletingLastPathComponent().appendingPathComponent("docs/ARCHITECTURE.md"), encoding: .utf8)
        #expect(arch.contains("**Finder's Trash**") && arch.contains("**Keep-both copy names carry the device name**"))
    }

    /// Finding 168: a window opened from the menu opens after the panel has closed, and the app logs
    /// whether it is really active and which window is key.
    @Test func f168_panelClosesBeforeTheWindowOpens() throws {
        let menu = try Self.src("App/MenuView.swift")
        let from = MacBatchTests.slice(menu, from: "func fromMenu(", to: "/// Makes the menu bar extra")
        #expect(from.contains("dismiss()"))
        let d = from.range(of: "dismiss()"), o = from.range(of: "open()")
        #expect(d != nil && o != nil && d!.lowerBound < o!.lowerBound)
        // the footer's windows go through it too, the "⋯" items and their hidden shortcuts alike
        let rows = try Self.src("App/MenuRows.swift")
        #expect(rows.contains("MenuView.fromMenu(dismiss: close, open)"))
        #expect(rows.contains("Button { fromMenu { model.show(WindowID.settings) } }"))
        for title in ["Add Account…", "Import Folder…"] {
            let uses = rows.components(separatedBy: "Button(\"\(title)\") { fromMenu {").count - 1
            #expect(uses == 2, "\(title)")
        }
        let app = try Self.src("App/SeafileProviderApp.swift")
        // the truth is logged (moved into ActivationPlan.logLine with finding 172)
        #expect(app.contains("ActivationPlan.logLine(request, path: path, active: app.isActive"))
    }

    /// Finding 169: (a) the status item's label doesn't repeat the app's name; (b) "Last synced" is
    /// seeded from the state database when the status file has none.
    @Test func f169_labelAndLastSyncSeed() throws {
        #expect(MenuBarState.upToDate.title(needsALook: 0) == "Up to date")
        #expect(MenuBarState.allCases.allSatisfy { !$0.title(needsALook: 1).contains("Seafile") })
        let dir = SecurityFixTests.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = LastSyncSeed.stateFiles(in: dir)
        #expect(LastSyncSeed.seed(status: nil, stateFiles: files) == nil)
        try Data("x".utf8).write(to: files[0])
        let then = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: files[0].path)
        #expect(LastSyncSeed.seed(status: nil, stateFiles: files, now: then.addingTimeInterval(60)) == then)
        let known = then.addingTimeInterval(-3600)
        #expect(LastSyncSeed.seed(status: known, stateFiles: files) == known)
        #expect(LastSyncSeed.seed(status: nil, stateFiles: files, now: then.addingTimeInterval(-60)) == nil) // never in the future
    }

    /// Mac check 2026-12-19: Open in Finder raised Finder's "does not have permission to open" alert.
    /// The domain root from getUserVisibleURL is security-scoped, so the open starts access first.
    @Test func openInFinderStartsSecurityScopedAccess() throws {
        let m = try MacBatchTests.app("AppModel.swift")
        let open = MacBatchTests.slice(m, from: "static func openFolder", to: "log.notice")
        #expect(open.contains("startAccessingSecurityScopedResource()"))
        #expect(open.contains("stopAccessingSecurityScopedResource()"))
        #expect(MacBatchTests.slice(m, from: "func openInFinder", to: "static func openFolder").contains("Self.openFolder(u)"))
    }
}
