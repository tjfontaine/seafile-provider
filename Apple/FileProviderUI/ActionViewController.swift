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
    }

    nonisolated static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "actions")
    let model = SheetModel()

    override func loadView() {
        let host = NSHostingView(rootView: SheetView(model: model, close: { [weak self] in self?.close() }))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
        // the sheet follows the content's height: a long message wraps instead of being cut (finding 95)
        host.sizingOptions = [.preferredContentSize]
        view = host
    }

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
            let opened = NSWorkspace.shared.open(url)
            Self.log.info("action: link built, browser \(opened ? "opened" : "did not open", privacy: .public)")
            if opened { extensionContext.completeRequest() }
            else { model.show("Couldn't open the browser", url.absoluteString, failed: true) } // the link, to copy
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

@MainActor @Observable
final class SheetModel {
    var title = "Seafile"
    var message = ""
    var working = false
    var failed = false
    /// Opens the app at the sign-in form (finding 132).
    var signInURL: URL?

    func show(_ title: String, _ message: String, failed: Bool, working: Bool = false, signInURL: URL? = nil) {
        self.title = title; self.message = message; self.failed = failed; self.working = working; self.signInURL = signInURL
    }
}

struct SheetView: View {
    let model: SheetModel
    let close: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.title).font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(A11yID.Action.title)
            if !model.message.isEmpty {
                // wraps onto as many lines as it needs (finding 95: "…wait fo…")
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Action.message)
            }
            HStack {
                Spacer()
                if let u = model.signInURL {
                    Button(ActionSheetText.signInButton) {
                        // public, so a press that does nothing can be told apart from one Finder's banner
                        // never passed on (Mac VERIFY 147: the first AX press did nothing)
                        let opened = NSWorkspace.shared.open(u)
                        ActionViewController.log.info("action: sign in pressed, app \(opened ? "opened" : "did not open", privacy: .public)")
                        close()
                    }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier(A11yID.Action.signIn)
                }
                // Escape closes it too: the sheet can never trap the person (finding 88)
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(A11yID.Action.close)
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 420) // finding 136
    }
}
