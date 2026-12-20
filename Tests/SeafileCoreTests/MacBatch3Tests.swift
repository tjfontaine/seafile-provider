import Foundation
import Testing
@testable import SeafileCore

/// Findings 170 and 171: the Mac's results on 6da4958 (the scratch halves are in TrashScratchTests).
@Suite struct MacBatch3Tests {
    static let repo = MacBatch2Tests.repo
    static let fid = ObjectID("0123456789abcdef0123456789abcdef01234567")!
    static let other = ObjectID("89abcdef0123456789abcdef0123456789abcdef")!

    static func record(_ raw: String, _ path: String, dir: Bool, file: ObjectID? = nil) -> TrashRecord {
        TrashRecord(id: ItemID(raw: raw), repo: repo, path: path, isDirectory: dir, size: 1, mtime: 1, fileID: file)
    }
    static func dirent(_ name: String, dir: Bool, id: ObjectID = fid) -> Dirent {
        Dirent(id: id, mode: dir ? 0o40000 : 0o100644, mtime: 1, name: name, size: dir ? nil : 1)
    }

    /// Finding 170: an item a sync adds at a trashed item's path gets the trashed item's identifier (a
    /// file only when it is the same content); what is inside a restored folder gets the identifier the
    /// trash listed it under.
    @Test func f170_restoredItemKeepsItsIdentifier() {
        let file = Self.record("i:f", "/Docs/Smith, J (draft).txt", dir: false, file: Self.fid)
        let folder = Self.record("i:d", "/t81dir", dir: true)
        let restoring = [nfc(file.path): file, nfc(folder.path): folder]
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: false), restoring) == file.id)
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: false, id: Self.other), restoring) == nil) // someone else's new file
        #expect(SyncEngine.reusedID(file.path, Self.dirent("x", dir: true), restoring) == nil)
        #expect(SyncEngine.reusedID("/t81dir", Self.dirent("t81dir", dir: true), restoring) == folder.id)
        #expect(SyncEngine.reusedID("/t81dir/sub/deep.txt", Self.dirent("deep.txt", dir: false), restoring)
                == TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt"))
        #expect(SyncEngine.reusedID("/t81dirx/a", Self.dirent("a", dir: false), restoring) == nil)
        #expect(SyncEngine.reusedID("/Other.txt", Self.dirent("Other.txt", dir: false), restoring) == nil)

        // the identity map takes the reused identifiers, and parents follow them
        var map = IdentityMap()
        let u = map.apply([.added(path: "/t81dir", entry: Self.dirent("t81dir", dir: true)),
                           .added(path: "/t81dir/sub", entry: Self.dirent("sub", dir: true)),
                           .added(path: "/t81dir/sub/deep.txt", entry: Self.dirent("deep.txt", dir: false))],
                          repo: Self.repo, reuse: { SyncEngine.reusedID($0, $1, restoring) })
        let sub = TrashChild.id(in: folder.id, path: "/t81dir/sub")
        #expect(Set(u.updated.map(\.id)) == [folder.id, sub, TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt")])
        #expect(map.record(sub)?.parent == folder.id)
        #expect(map.record(TrashChild.id(in: folder.id, path: "/t81dir/sub/deep.txt"))?.parent == sub)

        // the trash enumerator reports what came back as updated, through the engine
        let enums = try? String(contentsOf: MacBatchTests.apple.appendingPathComponent("Extension/Enumerators.swift"), encoding: .utf8)
        #expect(enums?.contains("engine.trashChanges(since:") == true)
    }

    /// Finding 171: identifiers of what a trashed folder held are derived, not minted: the same after a
    /// restart, distinct per folder and path, NFC-insensitive.
    @Test func f171_trashChildIdentifiersAreStable() {
        let d = ItemID(raw: "i:d")
        let a = TrashChild.id(in: d, path: "/t81dir/sub/deep.txt")
        #expect(a == TrashChild.id(in: d, path: "/t81dir/sub/deep.txt"))
        #expect(a != TrashChild.id(in: ItemID(raw: "i:e"), path: "/t81dir/sub/deep.txt"))
        #expect(a != TrashChild.id(in: d, path: "/t81dir/sub"))
        #expect(TrashChild.id(in: d, path: "/Cafe\u{301}") == TrashChild.id(in: d, path: "/Caf\u{e9}"))
        #expect(a.raw.hasPrefix("i:t") && a.raw.count == 43)
    }

    static func src(_ path: String) throws -> String { try MacBatch2Tests.src(path) }

    /// Finding 172: our windows opened behind Finder (activation refused). The request rides the
    /// person's click, before the panel closes; a refused activation switches to the regular policy
    /// (Dock icon) once and asks again; the Dock icon goes with the last window; the open panel goes the
    /// same way; each check logs which path ran.
    @Test func f172_windowsComeToTheFront() throws {
        #expect(ActivationPlan.next(active: true, windowIsKey: true, regular: false) == .done)
        #expect(ActivationPlan.next(active: false, windowIsKey: false, regular: false) == .promote)
        #expect(ActivationPlan.next(active: false, windowIsKey: false, regular: true) == .retry)
        #expect(ActivationPlan.next(active: true, windowIsKey: false, regular: true) == .retry)
        #expect(ActivationPlan.demotesAfterClosing("SwiftUI.AppKitWindow", remainingVisible: ["NSStatusBarWindow"], regular: true))
        #expect(!ActivationPlan.demotesAfterClosing("SwiftUI.AppKitWindow", remainingVisible: ["NSStatusBarWindow"], regular: false))
        #expect(!ActivationPlan.demotesAfterClosing("SwiftUI.AppKitWindow", remainingVisible: ["SwiftUI.AppKitWindow"], regular: true))
        #expect(ActivationPlan.logLine("settings", path: "regular", active: true, key: "settings", afterMS: 150)
                == "activation settings: path=regular active=true key=settings after 150 ms")

        let menu = try Self.src("App/MenuView.swift")
        let from = MacBatchTests.slice(menu, from: "func fromMenu(", to: "Task { @MainActor in")
        let click = try #require(from.range(of: "Activation.duringClick("))
        let dismiss = try #require(from.range(of: "dismiss()"))
        #expect(click.lowerBound < dismiss.lowerBound)
        let app = try Self.src("App/SeafileProviderApp.swift")
        #expect(app.contains("Activation.bringForward(request)"))
        #expect(app.contains("setActivationPolicy(.regular)") && app.contains("setActivationPolicy(.accessory)"))
        #expect(app.contains("ActivationPlan.demotesAfterClosing("))
        #expect(!app.contains("ignoringOtherApps"))
        let model = try Self.src("App/AppModel.swift")
        let imp = MacBatchTests.slice(model, from: "func beginImport(", to: "func libraries(")
        let fwd = try #require(imp.range(of: "Activation.bringForward(\"import-panel\")"))
        let choose = try #require(imp.range(of: "imports.chooseFolder()"))
        #expect(fwd.lowerBound < choose.lowerBound)
        #expect(imp.contains("import panel:"))
    }

    /// Finding 173: accounts with nothing to transfer never showed "Last synced". A check that reached
    /// the server (start-up catch-up, the catch-up before a change enumeration, the 5-minute library
    /// list) now counts as a sync.
    @Test func f173_upToDateCountsAsSynced() throws {
        let rt = try Self.src("Extension/ExtensionRuntime.swift")
        #expect(rt.contains("if try await engine.catchUp(minInterval: .zero) > 0 { self?.signalWorkingSetSoon() }; await self?.noteSynced()"))
        #expect(rt.contains("let n = try await engine.catchUp(); self.noteSynced(); return n"))
        let refresh = MacBatchTests.slice(rt, from: "if ContinuousClock.now - lastRefresh", to: "await self.writeStatus(engine)")
        #expect(refresh.contains("try await engine.refreshLibraries()") && refresh.contains("await self.noteSynced()"))
        #expect(!refresh.contains("try? await engine.refreshLibraries()"))
    }

    /// Finding 174: the Restore Deleted Files menu opened near the Dock. It is a pull-down button now,
    /// so its menu opens at the button.
    @Test func f174_restoreMenuIsAPullDown() throws {
        let settings = try Self.src("App/SettingsView.swift")
        let m = MacBatchTests.slice(settings, from: "Menu(\"Restore Deleted Files\")", to: ".accessibilityIdentifier(A11yID.Settings.restoreDeleted")
        #expect(m.contains(".menuStyle(.button)"))
    }

    /// Findings 175 and 176: the trash container has Nextcloud's capabilities plus adding items, and is
    /// owner-writable (a read-only .Trash made Finder ask for Touch ID on Move to Trash); trashed items
    /// can still be trashed, deleted and put back; the system's requests for the container and its
    /// enumerator are logged publicly with the domain; a rename or write of the container changes nothing
    /// and deleting it empties it but keeps it.
    @Test func f175_176_trashContainerIsWritable() throws {
        let c = TrashContainer.capabilities
        for cap: ItemCapabilities in [.enumerate, .delete, .rename, .reparent, .write, .trash, .addSubItems] { #expect(c.contains(cap)) }
        #expect(TrashContainer.fileSystemFlags.contains(.userWritable) && TrashContainer.fileSystemFlags.contains(.userReadable))
        for kind: ProviderItem.Kind in [.file, .folder] {
            var i = MacBatch2Tests.trashed("i:x"); i.kind = kind
            for cap: ItemCapabilities in [.trash, .delete, .reparent] { #expect(i.capabilities.contains(cap), "\(kind)") }
        }
        let ext = try Self.src("Extension/FileProviderExtension.swift")
        let item = MacBatchTests.slice(ext, from: "final class TrashContainerItem", to: "func flatten")
        #expect(item.contains("TrashContainer.capabilities.fileProvider") && item.contains("var fileSystemFlags"))
        #expect(ext.contains("trash container item requested: domain="))
        #expect(ext.contains("trash enumerator created: domain="))
        let modify = MacBatchTests.slice(ext, from: "func modifyItem(", to: "let staged: String?")
        #expect(modify.contains("if id == .trash {") && modify.contains("completionHandler(TrashContainerItem(), [], false, nil)"))
        let delete = MacBatchTests.slice(ext, from: "func deleteItem(", to: "guard await engine.item(id) != nil")
        #expect(delete.contains("engine.emptyTrash()") && delete.contains(".deletionRejected"))
    }

    /// Finding 177: what a folder held is kept at the trash under the same identifiers, and survives a
    /// restart (stored); the system's listing of a trashed folder is logged.
    @Test func f177_trashChildRoundTrips() throws {
        let k = TrashChild(id: ItemID(raw: "i:kid"), parent: ItemID(raw: "i:sub"), trashID: ItemID(raw: "i:d"), repo: Self.repo,
                           path: "/t101dir/sub/deep.txt", entry: Self.dirent("deep.txt", dir: false))
        let back = try JSONDecoder().decode(TrashChild.self, from: JSONEncoder().encode(k))
        #expect(back == k)
        let restoring = [nfc("/t101dir"): Self.record("i:d", "/t101dir", dir: true)]
        #expect(SyncEngine.reusedID("/t101dir/sub/deep.txt", Self.dirent("deep.txt", dir: false), restoring,
                                    kids: [nfc("/t101dir/sub/deep.txt"): k.id]) == k.id)
        let enums = try Self.src("Extension/Enumerators.swift")
        #expect(enums.contains("trashed folder enumerated:"))
    }

    /// Finding 179 (nit): Restore Deleted Files sat below the fold of a 508 pt Settings window. The
    /// window's ideal height now fits it; findings 178: the activation log names the policy.
    @Test func f178_179_settingsHeightAndPolicyLog() throws {
        #expect(try Self.src("App/SettingsView.swift").contains("idealHeight: 640"))
        #expect(try Self.src("App/SeafileProviderApp.swift").contains("policy=\\(app.activationPolicy() == .regular"))
    }

    /// Finding 180: existing domains kept a read-only .Trash after 176, and the system never asked for
    /// the trash container again. Format 5: the non-destructive rescan plus a trash container signal, for
    /// every domain at format 3 or 4, with work pending too; no remove and add, no re-import.
    @Test func f180_format5SignalsTheTrashContainer() throws {
        // format 6 (181) keeps the signal after its re-registration
        #expect(DomainFormat.plan(registered: true, stored: 5, escalated: false, registeredSyncsTrash: true, pending: 0).steps.last == .signalTrash)
        let dc = try Self.src("App/DomainController.swift")
        #expect(MacBatchTests.slice(dc, from: "case .signalTrash:", to: "}").contains("signalTrash(a)"))
        #expect(MacBatchTests.slice(dc, from: "static func signalTrash(", to: "/// After signing in").contains("signalEnumerator(for: .trashContainer)"))
        #expect(dc.contains("signal trash: trash container signalled"))
    }

    /// Finding 181: older domains are registered again once, under the registered identifier and name
    /// (never today's naming), only with nothing pending, then re-imported and the trash signalled; each
    /// step is logged publicly.
    @Test func f181_reRegistrationKeepsNameAndWaits() throws {
        let a = AccountConfig(id: "dom-1", displayName: "scratch-user2@example.invalid (127.0.0.1:8090)",
                              primaryURL: URL(string: "http://127.0.0.1:8090")!, username: "scratch-user2@example.invalid", deviceName: "Mac")
        let r = DomainFormat.reRegistration(registeredID: "dom-1", registeredName: "scratch-user2@example.invalid@127.0.0.1:8090", account: a)
        #expect(r.id == "dom-1" && r.name == "scratch-user2@example.invalid@127.0.0.1:8090")
        #expect(DomainFormat.reRegistration(registeredID: "dom-1", registeredName: "", account: a).name == a.displayName)
        #expect(DomainFormat.current == 6)
        #expect(DomainFormat.plan(registered: true, stored: 5, escalated: false, registeredSyncsTrash: true, pending: 0)
                == .init([.removeAndAdd, .reimport, .signalTrash]))
        #expect(DomainFormat.plan(registered: true, stored: 5, escalated: false, registeredSyncsTrash: true, pending: 2) == .init([], deferred: true))
        #expect(DomainFormat.plan(registered: true, stored: 5, escalated: false, registeredSyncsTrash: true, pending: nil) == .init([], deferred: true))
        let dc = try Self.src("App/DomainController.swift")
        let step = MacBatchTests.slice(dc, from: "case .removeAndAdd:", to: "log.notice(\"domain upgrade: removeAndAdd added\")")
        #expect(step.contains("DomainFormat.reRegistration(registeredID: registered.identifier.rawValue, registeredName: registered.displayName"))
        #expect(step.contains("NSFileProviderManager.remove(registered, mode: .preserveDirtyUserData)"))
        #expect(!step.contains("add(a)") && !step.contains("a.domain"))
        #expect(dc.contains("domain upgrade: removeAndAdd deferred"))
    }

    /// Finding 182: a saved 508 pt Settings frame hid Restore Deleted Files; the content's minimum height
    /// is the window's minimum. Finding 183: the Import open panel is found and made key itself.
    @Test func f182_183_settingsMinimumAndPanelKey() throws {
        #expect(try Self.src("App/SettingsView.swift").contains("minHeight: 620"))
        let app = try Self.src("App/SeafileProviderApp.swift")
        #expect(MacBatchTests.slice(app, from: "Settings {", to: "}\n    }").contains(".windowResizability(.contentMinSize)"))
        let imp = MacBatchTests.slice(try Self.src("App/ImportController.swift"), from: "func chooseFolder()", to: "p.runModal()")
        #expect(imp.contains("p.makeKeyAndOrderFront(nil)") && imp.contains("import panel: made key="))
    }

    /// Finding 184: every re-registration's remove returned a folder although nothing was pending. An
    /// empty one (only folders or .DS_Store) is removed and logged; one with files is left alone and shown
    /// in the menu with Show in Finder; the log names it publicly (name and parent), the path privately.
    @Test func f184_preservedFolderOnUpgrade() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("f184-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let empty = base.appendingPathComponent("Seafile-user2 (Preserved)")
        try fm.createDirectory(at: empty.appendingPathComponent("Docs/sub"), withIntermediateDirectories: true)
        try Data().write(to: empty.appendingPathComponent(".DS_Store"))
        let r = PreservedOnUpgrade.handle(empty)
        #expect(r == .emptyRemoved(empty))
        #expect(!fm.fileExists(atPath: empty.path))
        #expect(r.logLine == "preserved=empty-removed name=Seafile-user2 (Preserved) in=\(base.lastPathComponent)")
        #expect(r.problem(account: "user2") == nil)

        let full = base.appendingPathComponent("Seafile-admin (Preserved)")
        try fm.createDirectory(at: full.appendingPathComponent("Docs"), withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: full.appendingPathComponent("Docs/draft.txt"))
        let k = PreservedOnUpgrade.handle(full)
        #expect(k == .kept(full, files: 1))
        #expect(fm.fileExists(atPath: full.appendingPathComponent("Docs/draft.txt").path)) // never deleted
        #expect(k.logLine.hasPrefix("preserved=kept files=1 name=Seafile-admin (Preserved)"))
        let p = try #require(k.problem(account: "admin"))
        #expect(p.action == .reveal(full) && p.button == "Show in Finder")

        #expect(PreservedOnUpgrade.handle(nil) == .none && PreservedOnUpgrade.none.logLine == "preserved=none")
        let gone = base.appendingPathComponent("gone")
        #expect(PreservedOnUpgrade.handle(gone) == .missing(gone))

        let dc = try Self.src("App/DomainController.swift")
        let step = MacBatchTests.slice(dc, from: "case .removeAndAdd:", to: "log.notice(\"domain upgrade: removeAndAdd added\")")
        #expect(step.contains("PreservedOnUpgrade.handle(kept)") && step.contains("\\(outcome.logLine, privacy: .public)"))
        #expect(step.contains("path=\\(kept?.path ?? \"\", privacy: .private)"))
        #expect(try Self.src("App/AppModel.swift").contains("case .reveal(let u): PlatformOpen.reveal(u)"))
        #expect(try Self.src("App/ViewHelpers.swift").contains("NSWorkspace.shared.activateFileViewerSelecting([url])"))
    }

    /// Finding 185: the open panel's checks never ran (the main queue doesn't run while it is modal);
    /// they are timers in the modal-panel run-loop mode now.
    @Test func f185_panelChecksRunWhileModal() throws {
        let imp = try Self.src("App/ImportController.swift")
        let choose = MacBatchTests.slice(imp, from: "func chooseFolder()", to: "p.runModal()")
        #expect(choose.contains("RunLoop.main.add(t, forMode: mode)") && !choose.contains("Task.sleep"))
        #expect(imp.contains("static let modes: [RunLoop.Mode] = [.modalPanel, .common]"))
    }
}

