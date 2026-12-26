/// Finder actions that need UI or must leave the sandboxed extension: "Open in Seafile (browser)" and
/// "Why is this here?" for keep-both copies. Declared in this target's Info.plist (NSExtensionFileProviderActions).
///
/// The override points match Apple's declarations (Stubs/APPLE-DECLARATIONS.md).
///
/// Finding 88: the sheet was blank and could not be closed. The controller had no view of its own (no
/// loadView), and `show` replaced `view` after the sheet was up, so nothing rendered. Now the view is
/// built in `loadView` and observes a model; it always has a Close button and says what happened, and
/// every step is logged publicly (never the item's name or the link).
/// VERIFY-ON-MAC (handoff VERIFY 42): NSWorkspace.open from this extension, and the sheet's messages.
final class ActionViewController: FPUIActionExtensionViewController {
    enum Action {
        static var openInBrowser: String { AppGroup.bundlePrefix + ".action.open-in-browser" }
        static var explainCopy: String { AppGroup.bundlePrefix + ".action.explain-copy" }
        static var shareLink: String { AppGroup.bundlePrefix + ".action.share-link" }
        static var versionHistory: String { AppGroup.bundlePrefix + ".action.version-history" }
    }

    nonisolated static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "actions")
    let model = SheetModel()

    #if os(macOS) || os(Linux)
    override func loadView() {
        let host = NSHostingView(rootView: SheetView(model: model, close: { [weak self] in self?.close() }))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
        // the sheet follows the content's height: a long message wraps instead of being cut (finding 95)
        host.sizingOptions = [.preferredContentSize]
        view = host
    }
    #elseif os(iOS)
    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: SheetView(model: model, close: { [weak self] in self?.close() }))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
    }
    #endif

    /// Done or dismissed: the request ends either way, so the sheet always goes away.
    func close() {
        if model.failed { extensionContext.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)) }
        else { extensionContext.completeRequest() }
    }

    override func prepare(forAction actionIdentifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {
        let domain = extensionContext.domainIdentifier?.rawValue
        Self.log.info("action: domain \(domain ?? "none", privacy: .public), \(itemIdentifiers.count, privacy: .public) items")
        guard let accountID = domain else {
            model.show("Can't do that here", ActionSheetText.noDomain, failed: true)
            return
        }
        let ids = itemIdentifiers.map(ItemID.init)
        switch actionIdentifier {
        case Action.openInBrowser:
            model.show("Opening in Web Browser…", "", failed: false, working: true)
            // the id's shape, never its value (finding 94: Finder hands this extension the system's ids)
            if let raw = itemIdentifiers.first?.rawValue {
                Self.log.info("action: item id \(ActionIdentifier.shape(raw), privacy: .public)")
                Self.log.debug("action: item id value \(raw, privacy: .private)")
            }
            let account: AccountConfig?
            do { account = try AppGroup.extensionAccounts.account(accountID) } catch {
                Self.log.error("action: accounts unreadable: \(Redact.code(error), privacy: .public)")
                account = nil
            }
            Self.log.info("action: account \(account == nil ? "not found" : "loaded", privacy: .public)")
            let first = itemIdentifiers.first
            Task { @MainActor in
                let id = await Self.ourID(first, domain: accountID)
                self.openInBrowser(account: account, accountID: accountID, id: id)
            }
        case Action.explainCopy:
            // shown only on kept copies (userInfo.keptCopy, finding 130); the words name both files
            let first = itemIdentifiers.first
            Task { @MainActor in
                let id = await Self.ourID(first, domain: accountID) ?? ids.first
                self.explainCopy(accountID: accountID, id: id)
            }
        case Action.shareLink:
            let first = itemIdentifiers.first
            model.mode = .shareLink
            model.show("Share Link", "", failed: false, working: true)
            model.mode = .shareLink
            Task { @MainActor in
                let id = await Self.ourID(first, domain: accountID) ?? ids.first
                await self.loadShareLinks(accountID: accountID, id: id)
            }
        case Action.versionHistory:
            let first = itemIdentifiers.first
            model.mode = .versionHistory
            model.show("Version History", "", failed: false, working: true)
            model.mode = .versionHistory
            Task { @MainActor in
                let id = await Self.ourID(first, domain: accountID) ?? ids.first
                await self.loadVersionHistory(accountID: accountID, id: id)
            }
        default:
            Self.log.error("action: unknown action")
            model.show("Can't do that", ActionSheetText.unknownAction, failed: true)
        }
    }

    /// Our item id for what Finder handed us (finding 94). Ours and the root are used as they are. A
    /// system id ("__fp/fs/docID(…)") is mapped back through the system: its user-visible URL
    /// (getUserVisibleURL on the domain's manager), then that URL's identifier
    /// (identifierForUserVisibleFile), which is the one our enumeration gave. Each step is logged publicly.
    /// VERIFY-ON-MAC (handoff VERIFY 50).
    nonisolated static func ourID(_ given: NSFileProviderItemIdentifier?, domain: String) async -> ItemID? {
        guard let given else { return nil }
        switch ActionIdentifier.classify(given.rawValue) {
        case .ours(let id): return id
        case .root: return .root
        case .system, .unknown:
            let domains = (try? await NSFileProviderManager.domains()) ?? []
            guard let d = domains.first(where: { $0.identifier.rawValue == domain }), let m = NSFileProviderManager(for: d) else {
                log.error("action: map id: no manager for the domain")
                return ItemID(given)
            }
            let url: URL
            do { url = try await m.getUserVisibleURL(for: given) } catch {
                log.error("action: map id: getUserVisibleURL failed: \(Redact.code(error), privacy: .public)")
                return ItemID(given)
            }
            do {
                let (mapped, mappedDomain) = try await NSFileProviderManager.identifierForUserVisibleFile(at: url)
                let same = mappedDomain.rawValue == domain
                log.info("action: map id: \(ActionIdentifier.shape(mapped.rawValue), privacy: .public), same domain \(same, privacy: .public)")
                return same ? ItemID(mapped) : ItemID(given)
            } catch {
                log.error("action: map id: identifierForUserVisibleFile failed: \(Redact.code(error), privacy: .public)")
                return ItemID(given)
            }
        }
    }

    func openInBrowser(account: AccountConfig?, accountID: String, id: ItemID?) {
        let db = AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path
        var code: Int32?
        switch ActionLink.webURL(server: account?.primaryURL, stateDB: db, id: id, dbCode: &code) {
        case .success(let url):
            #if os(macOS) || os(Linux)
            let opened = NSWorkspace.shared.open(url)
            Self.log.info("action: link built, browser \(opened ? "opened" : "did not open", privacy: .public)")
            if opened { extensionContext.completeRequest() }
            else { model.show("Couldn't open the browser", url.absoluteString, failed: true) } // the link, to copy
            #elseif os(iOS)
            Self.log.info("action: link built for iOS sheet")
            model.show("Open in Web Browser", url.absoluteString, failed: false, browserURL: url)
            #endif
        case .failure(let f):
            Self.log.error("action: no link: \(f.rawValue, privacy: .public)\(code.map { " (sqlite \($0))" } ?? "", privacy: .public)")
            model.show("Can't open this item", Self.message(f), failed: true)
        }
    }

    static func message(_ f: ActionLink.Failure) -> String { ActionSheetText.linkFailure(f) }

    /// The Needs-a-look row whose kept copy this is (matched by the copy's item), or the unmatched text.
    func explainCopy(accountID: String, id: ItemID?) {
        let looks = AppGroup.status(accountID).read()?.needsALook ?? []
        let db = AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path
        let look = KeptCopies.match(looks, stateDB: db, copy: id)
        Self.log.info("action: kept copy \(look == nil ? "not matched" : "matched", privacy: .public)")
        if let look, let copy = look.copyPath {
            model.show("Kept both versions", KeptCopies.explanation(copyName: (copy as NSString).lastPathComponent, originalName: look.fileName), failed: false)
        } else {
            model.show("Kept both versions", KeptCopies.unmatched, failed: false)
        }
    }

    private func authenticatedClient(accountID: String) -> (AccountConfig, SeafileClient)? {
        guard let account = try? AppGroup.extensionAccounts.account(accountID) else { return nil }
        let credentials = KeychainCredentialStore()
        guard let token = try? credentials.read(account.credentialKey), !token.isEmpty else { return nil }
        return (account, account.makeClient(transport: URLSessionTransport(), token: token, credentials: credentials))
    }

    private func loadShareLinks(accountID: String, id: ItemID?) async {
        let db = AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path
        guard case .success(let target) = ActionLink.resolveTarget(stateDB: db, id: id) else {
            model.show("Can't share this item", ActionSheetText.linkFailure(.notFound), failed: true)
            return
        }
        guard let (_, client) = authenticatedClient(accountID: accountID) else {
            model.show(ActionSheetText.signedOutTitle, ActionSheetText.signedOutMessage, failed: false,
                       signInURL: ActionSheetText.signInURL(accountID: accountID))
            return
        }
        model.mode = .shareLink
        model.title = "Share “\(target.name)”"
        model.itemName = target.name
        model.isDirectory = target.isDirectory
        model.shareUserEmail = ""
        model.message = ""
        model.working = true
        if target.isDirectory {
            model.shareWithUser = { [weak self] in
                guard let self else { return }
                let email = self.model.shareUserEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                let perm = self.model.shareUserPermission
                self.model.working = true
                self.model.message = ""
                do {
                    try await client.shareWithUser(repo: target.repo, path: target.path, email: email, permission: perm)
                    self.model.shareUserEmail = ""
                    self.model.message = "Shared with \(email) (\(perm.displayName))."
                } catch {
                    self.model.message = "Couldn't share with user: \(Redact.code(error))"
                }
                self.model.working = false
            }
        } else {
            model.shareWithUser = nil
        }
        model.createShareLink = { [weak self] in
            guard let self else { return }
            self.model.working = true
            self.model.message = ""
            do {
                let opts = ShareLinkOptions(
                    password: self.model.useSharePassword ? self.model.sharePassword : nil,
                    expireDays: self.model.expireDays,
                    permissions: ShareLinkPermissions(canEdit: false, canDownload: self.model.allowDownload, canUpload: false)
                )
                let info = try await client.createShareLink(repo: target.repo, path: target.path, options: opts)
                self.model.shareLinks = [info]
                PlatformClipboard.copy(info.link.absoluteString)
                self.model.copiedToken = info.token
                self.model.message = "Share link created and copied to the clipboard."
            } catch {
                self.model.message = "Couldn't create share link: \(Redact.code(error))"
            }
            self.model.working = false
        }
        model.deleteShareLink = { [weak self] info in
            guard let self else { return }
            self.model.working = true
            do {
                try await client.deleteShareLink(token: info.token)
                self.model.shareLinks.removeAll { $0.token == info.token }
                self.model.message = "Share link deleted."
            } catch {
                self.model.message = "Couldn't delete share link: \(Redact.code(error))"
            }
            self.model.working = false
        }
        do {
            model.shareLinks = try await client.listShareLinks(repo: target.repo, path: target.path)
            model.working = false
        } catch {
            model.working = false
            model.message = "Couldn't load share links: \(Redact.code(error))"
        }
    }

    private nonisolated static func signalRestoredFile(accountID: String) async {
        guard let domain = (try? await NSFileProviderManager.domains())?.first(where: { $0.identifier.rawValue == accountID }),
              let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    private func loadVersionHistory(accountID: String, id: ItemID?) async {
        let db = AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path
        guard case .success(let target) = ActionLink.resolveTarget(stateDB: db, id: id), !target.isDirectory else {
            model.show("Can't view history", "Version history is available for synced files.", failed: true)
            return
        }
        guard let (_, client) = authenticatedClient(accountID: accountID) else {
            model.show(ActionSheetText.signedOutTitle, ActionSheetText.signedOutMessage, failed: false,
                       signInURL: ActionSheetText.signInURL(accountID: accountID))
            return
        }
        model.mode = .versionHistory
        model.title = "Versions of “\(target.name)”"
        model.itemName = target.name
        model.message = ""
        model.working = true
        model.restoreRevision = { [weak self] rev in
            guard let self else { return }
            self.model.working = true
            do {
                try await client.revertFile(target.repo, path: target.path, commitID: rev.commitID)
                self.model.restoredCommit = rev.commitID
                self.model.message = "Restored. Sync will update the file shortly."
                await Self.signalRestoredFile(accountID: accountID)
            } catch {
                self.model.message = "Couldn't restore version: \(Redact.code(error))"
            }
            self.model.working = false
        }
        do {
            model.revisions = try await client.fileRevisions(target.repo, path: target.path)
            model.working = false
        } catch {
            model.working = false
            model.message = "Couldn't load version history: \(Redact.code(error))"
        }
    }

    override func prepare(forError error: any Error) {
        let ns = error as NSError
        let signIn = ns.domain == NSFileProviderErrorDomain && ns.code == NSFileProviderError.Code.notAuthenticated.rawValue
        Self.log.info("action: error sheet \(Redact.code(error), privacy: .public)")
        // our words, never the system's description; signed out offers Sign In… (finding 132)
        model.show(signIn ? ActionSheetText.signedOutTitle : ActionSheetText.cantSyncTitle,
                   signIn ? ActionSheetText.signedOutMessage : ActionSheetText.cantSyncMessage, failed: false,
                   signInURL: signIn ? extensionContext.domainIdentifier.flatMap { ActionSheetText.signInURL(accountID: $0.rawValue) } : nil)
    }
}
