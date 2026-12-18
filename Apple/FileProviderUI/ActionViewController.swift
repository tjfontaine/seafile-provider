/// Finder actions that need UI or must leave the sandboxed extension: "Open in Seafile (browser)" and
/// "Why is this here?" for keep-both copies. Declared in this target's Info.plist (NSExtensionFileProviderActions).
///
/// The override points match Apple's declarations (Stubs/APPLE-DECLARATIONS.md).
/// VERIFY-ON-MAC: whether NSWorkspace.open works from this extension (fallback: show the link).
final class ActionViewController: FPUIActionExtensionViewController {
    enum Action {
        static var openInBrowser: String { AppGroup.bundlePrefix + ".action.open-in-browser" }
        static var explainCopy: String { AppGroup.bundlePrefix + ".action.explain-copy" }
    }

    override func prepare(forAction actionIdentifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {
        guard let accountID = extensionContext.domainIdentifier?.rawValue else {
            extensionContext.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            return
        }
        let ids = itemIdentifiers.map(ItemID.init)
        switch actionIdentifier {
        case Action.openInBrowser:
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let url = await Self.webURL(accountID: accountID, id: ids.first) {
                    NSWorkspace.shared.open(url)
                    extensionContext.completeRequest()
                } else {
                    show(MessageView(title: "Can't open this item", message: "Its location isn't known yet. Try again after it syncs.") { [weak self] in
                        self?.extensionContext.completeRequest()
                    })
                }
            }
        case Action.explainCopy:
            let look = AppGroup.status(accountID).read()?.needsALook.first { $0.itemID == ids.first?.raw }
            show(MessageView(title: look?.headline ?? "Kept both versions",
                             message: "This copy holds the changes made on this Mac. The original name has the version from the server. Keep whichever you want and delete the other.") { [weak self] in
                self?.extensionContext.completeRequest()
            })
        default:
            extensionContext.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
        }
    }

    override func prepare(forError error: any Error) {
        let ns = error as NSError
        let signIn = ns.domain == NSFileProviderErrorDomain && ns.code == NSFileProviderError.Code.notAuthenticated.rawValue
        show(MessageView(title: signIn ? "Sign in to Seafile" : "Seafile can't sync right now",
                         message: signIn ? "Open the Seafile menu bar app to sign in again." : ns.localizedDescription) { [weak self] in
            self?.extensionContext.completeRequest()
        })
    }

    func show(_ v: MessageView) {
        let host = NSHostingView(rootView: v)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
        view = host
    }

    static func webURL(accountID: String, id: ItemID?) async -> URL? {
        guard let id, let account = try? AppGroup.extensionAccounts.account(accountID),
              let store = try? StateStore(path: AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path),
              let loc = try? await store.locate(id) else { return nil }
        return WebLinks.url(server: account.primaryURL, repo: loc.repo, libraryName: loc.library, path: loc.path, kind: loc.kind)
    }
}

struct MessageView: View {
    let title: String
    let message: String
    let done: @MainActor @Sendable () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(message).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("OK", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
