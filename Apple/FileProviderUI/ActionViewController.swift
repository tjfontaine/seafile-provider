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

    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "actions")
    let model = SheetModel()

    override func loadView() {
        let host = NSHostingView(rootView: SheetView(model: model, close: { [weak self] in self?.close() }))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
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
            model.show("Can't do that here", "This item isn't in a Seafile folder.", failed: true)
            return
        }
        let ids = itemIdentifiers.map(ItemID.init)
        switch actionIdentifier {
        case Action.openInBrowser:
            model.show("Opening in Seafile…", "", failed: false, working: true)
            let account: AccountConfig?
            do { account = try AppGroup.extensionAccounts.account(accountID) } catch {
                Self.log.error("action: accounts unreadable: \(Redact.code(error), privacy: .public)")
                account = nil
            }
            Self.log.info("action: account \(account == nil ? "not found" : "loaded", privacy: .public)")
            let db = AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path
            switch ActionLink.webURL(server: account?.primaryURL, stateDB: db, id: ids.first) {
            case .success(let url):
                let opened = NSWorkspace.shared.open(url)
                Self.log.info("action: link built, browser \(opened ? "opened" : "did not open", privacy: .public)")
                if opened { extensionContext.completeRequest() }
                else { model.show("Couldn't open the browser", url.absoluteString, failed: true) } // the link, to copy
            case .failure(let f):
                Self.log.error("action: no link: \(f.rawValue, privacy: .public)")
                model.show("Can't open this item", Self.message(f), failed: true)
            }
        case Action.explainCopy:
            let look = AppGroup.status(accountID).read()?.needsALook.first { $0.itemID == ids.first?.raw }
            model.show(look?.headline ?? "Kept both versions",
                       "This copy holds the changes made on this Mac. The original name has the version from the server. Keep whichever you want and delete the other.",
                       failed: false)
        default:
            Self.log.error("action: unknown action")
            model.show("Can't do that", "This action isn't available.", failed: true)
        }
    }

    static func message(_ f: ActionLink.Failure) -> String {
        switch f {
        case .noItem: "No item was selected."
        case .noAccount: "The Seafile account for this folder couldn't be read. Open the Seafile menu bar app and try again."
        case .noState, .notFound: "Its location isn't known yet. Open the folder in Finder, wait for it to sync, and try again."
        case .noURL: "Its web address couldn't be made."
        }
    }

    override func prepare(forError error: any Error) {
        let ns = error as NSError
        let signIn = ns.domain == NSFileProviderErrorDomain && ns.code == NSFileProviderError.Code.notAuthenticated.rawValue
        Self.log.info("action: error sheet \(Redact.code(error), privacy: .public)")
        model.show(signIn ? "Sign in to Seafile" : "Seafile can't sync right now",
                   signIn ? "Open the Seafile menu bar app to sign in again." : ns.localizedDescription, failed: false)
    }
}

@MainActor @Observable
final class SheetModel {
    var title = "Seafile"
    var message = ""
    var working = false
    var failed = false

    func show(_ title: String, _ message: String, failed: Bool, working: Bool = false) {
        self.title = title; self.message = message; self.failed = failed; self.working = working
    }
}

struct SheetView: View {
    let model: SheetModel
    let close: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.title).font(.headline).accessibilityIdentifier(A11yID.Action.title)
            if !model.message.isEmpty {
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier(A11yID.Action.message)
            }
            HStack {
                Spacer()
                // Escape closes it too: the sheet can never trap the person (finding 88)
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(A11yID.Action.close)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
