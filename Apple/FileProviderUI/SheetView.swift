/// The sheet Finder shows for the extension's actions: a title, a message, Sign In… when signed out, Close.
/// Also compiled into the app target (project.yml) for SwiftUI previews only: Xcode can't host previews in
/// a File Provider actions extension.
@MainActor @Observable
final class SheetModel {
    var title = "Seafile"
    var message = ""
    var working = false
    var failed = false
    /// Opens the app at the sign-in form (finding 132).
    var signInURL: URL?
    /// Link to open in Safari from the iOS action sheet.
    var browserURL: URL?

    func show(_ title: String, _ message: String, failed: Bool, working: Bool = false, signInURL: URL? = nil, browserURL: URL? = nil) {
        self.title = title; self.message = message; self.failed = failed; self.working = working
        self.signInURL = signInURL; self.browserURL = browserURL
    }
}

struct SheetView: View {
    nonisolated static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "actions")
    let model: SheetModel
    let close: @MainActor () -> Void
    #if os(iOS)
    @Environment(\.openURL) private var openURL
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if model.working { ProgressView().controlSize(.small) }
                Text(model.title).font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(A11yID.Action.title)
            }
            if !model.message.isEmpty {
                // wraps onto as many lines as it needs (finding 95: "…wait fo…")
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Action.message)
            }
            HStack {
                Spacer()
                if let u = model.browserURL {
                    #if os(iOS)
                    Button("Open Link") {
                        openURL(u) { opened in
                            SheetView.log.info("action: open link pressed, browser \(opened ? "opened" : "did not open", privacy: .public)")
                            if opened { Task { @MainActor in close() } }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    #endif
                }
                if let u = model.signInURL {
                    #if os(macOS) || os(Linux)
                    Button(ActionSheetText.signInButton) {
                        // public, so a press that does nothing can be told apart from one Finder's banner
                        // never passed on (Mac VERIFY 147: the first AX press did nothing)
                        let opened = NSWorkspace.shared.open(u)
                        SheetView.log.info("action: sign in pressed, app \(opened ? "opened" : "did not open", privacy: .public)")
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(A11yID.Action.signIn)
                    #elseif os(iOS)
                    Button(ActionSheetText.signInButton) {
                        openURL(u) { opened in
                            SheetView.log.info("action: sign in pressed, app \(opened ? "opened" : "did not open", privacy: .public)")
                            Task { @MainActor in close() }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(A11yID.Action.signIn)
                    #endif
                }
                // Escape closes it too: the sheet can never trap the person (finding 88)
                #if os(iOS)
                Button("Close", action: close)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(A11yID.Action.close)
                #else
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(A11yID.Action.close)
                #endif
            }
        }
        .padding(20)
        #if os(macOS) || os(Linux)
        .frame(minWidth: 380, idealWidth: 420) // finding 136
        #endif
    }
}

#if DEBUG && canImport(SwiftUI)
@MainActor private func sheet(_ configure: (SheetModel) -> Void) -> SheetView {
    let m = SheetModel()
    configure(m)
    return SheetView(model: m, close: {})
}
#Preview("Sheet – working") { sheet { $0.show("Opening in Web Browser…", "", failed: false, working: true) } }
#Preview("Sheet – kept both") {
    sheet { $0.show("Kept both versions", KeptCopies.explanation(copyName: "Budget 2027 (Pat's MacBook Air).numbers",
                                                                 originalName: "Budget 2027.numbers"), failed: false) }
}
#Preview("Sheet – signed out") {
    sheet { $0.show(ActionSheetText.signedOutTitle, ActionSheetText.signedOutMessage, failed: false,
                    signInURL: ActionSheetText.signInURL(accountID: "preview")) }
}
#Preview("Sheet – can't sync") { sheet { $0.show(ActionSheetText.cantSyncTitle, ActionSheetText.cantSyncMessage, failed: false) } }
#Preview("Sheet – not here") { sheet { $0.show("Can't do that here", ActionSheetText.noDomain, failed: true) } }
#endif
