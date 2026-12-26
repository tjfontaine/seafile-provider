/// The sheet Finder shows for the extension's actions: a title, a message, Sign In… when signed out, Close.
/// Also compiled into the app target (project.yml) for SwiftUI previews only: Xcode can't host previews in
/// a File Provider actions extension.
@MainActor @Observable
final class SheetModel {
    enum Mode {
        case message
        case shareLink
        case versionHistory
    }

    var mode: Mode = .message
    var title = "Seafile"
    var message = ""
    var working = false
    var failed = false
    /// Opens the app at the sign-in form (finding 132).
    var signInURL: URL?
    /// Link to open in Safari from the iOS action sheet.
    var browserURL: URL?

    // Share Link & Share with User state
    var itemName = ""
    var isDirectory = false
    var shareLinks: [ShareLinkInfo] = []
    var sharePassword = ""
    var useSharePassword = false
    var expireDays: Int? = 7
    var allowDownload = true
    var copiedToken: String?
    var createShareLink: (@MainActor () async -> Void)?
    var deleteShareLink: (@MainActor (ShareLinkInfo) async -> Void)?
    var shareUserEmail = ""
    var shareUserPermission: SharePermission = .readOnly
    var shareWithUser: (@MainActor () async -> Void)?

    // Version History state
    var revisions: [FileRevision] = []
    var restoredCommit: String?
    var restoreRevision: (@MainActor (FileRevision) async -> Void)?

    func show(_ title: String, _ message: String, failed: Bool, working: Bool = false, signInURL: URL? = nil, browserURL: URL? = nil) {
        self.mode = .message
        self.title = title; self.message = message; self.failed = failed; self.working = working
        self.signInURL = signInURL; self.browserURL = browserURL
    }
}

enum PlatformClipboard {
    static func copy(_ text: String) {
        #if os(macOS) || os(Linux)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }
}

struct SheetView: View {
    nonisolated static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "actions")
    @Bindable var model: SheetModel
    let close: @MainActor () -> Void
    #if os(iOS)
    @Environment(\.openURL) private var openURL
    #endif
    @State private var confirmRestore: FileRevision?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if model.working { ProgressView().controlSize(.small) }
                Text(model.title).font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(A11yID.Action.title)
                Spacer()
            }
            if !model.message.isEmpty {
                // wraps onto as many lines as it needs (finding 95: "…wait fo…")
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Action.message)
            }
            switch model.mode {
            case .message:
                EmptyView()
            case .shareLink:
                shareLinkBody
            case .versionHistory:
                versionHistoryBody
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
        .frame(minWidth: 380, idealWidth: 440) // finding 136
        #endif
        .confirmationDialog(
            "Restore this version?",
            isPresented: Binding(get: { confirmRestore != nil }, set: { if !$0 { confirmRestore = nil } }),
            titleVisibility: .visible,
            presenting: confirmRestore
        ) { rev in
            Button("Restore") {
                if let action = model.restoreRevision {
                    Task { await action(rev) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { rev in
            Text("The current version of “\(model.itemName)” will be saved in history and replaced with the \(rev.formattedSize) version from \(rev.displayAuthor).")
        }
    }

    @ViewBuilder
    private var shareLinkBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.shareLinks.isEmpty {
                ForEach(model.shareLinks) { info in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info.link.absoluteString)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            Button {
                                PlatformClipboard.copy(info.link.absoluteString)
                                model.copiedToken = info.token
                            } label: {
                                Label(model.copiedToken == info.token ? "Copied" : "Copy Link",
                                      systemImage: model.copiedToken == info.token ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            if let del = model.deleteShareLink {
                                Button("Delete", role: .destructive) {
                                    Task { await del(info) }
                                }
                                .buttonStyle(.bordered)
                            }
                            if let pwd = info.password {
                                Text("Password: \(pwd)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            if model.shareLinks.isEmpty && !model.working {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Require password", isOn: $model.useSharePassword)
                    if model.useSharePassword {
                        SecureField("Password", text: $model.sharePassword)
                            .textFieldStyle(.roundedBorder)
                    }
                    Picker("Expires", selection: $model.expireDays) {
                        Text("Never").tag(Optional<Int>.none)
                        Text("1 day").tag(Optional<Int>.some(1))
                        Text("7 days").tag(Optional<Int>.some(7))
                        Text("30 days").tag(Optional<Int>.some(30))
                    }
                    Toggle("Allow download", isOn: $model.allowDownload)
                    if let create = model.createShareLink {
                        Button {
                            Task { await create() }
                        } label: {
                            Label("Create Share Link", systemImage: "link.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.working || (model.useSharePassword && model.sharePassword.isEmpty))
                    }
                }
            }
            if model.isDirectory, let shareUser = model.shareWithUser {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Share with Seafile User")
                        .font(.subheadline.weight(.semibold))
                    TextField("User email", text: $model.shareUserEmail)
                        .textFieldStyle(.roundedBorder)
                    Picker("Permission", selection: $model.shareUserPermission) {
                        ForEach(SharePermission.allCases, id: \.self) { perm in
                            Text(perm.displayName).tag(perm)
                        }
                    }
                    Button {
                        Task { await shareUser() }
                    } label: {
                        Label("Share with User", systemImage: "person.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.working || !model.shareUserEmail.trimmingCharacters(in: .whitespacesAndNewlines).contains("@"))
                }
            }
        }
    }

    @ViewBuilder
    private var versionHistoryBody: some View {
        if model.revisions.isEmpty && !model.working {
            Text("No previous versions found for this file.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(model.revisions.enumerated()), id: \.element.id) { index, rev in
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(index == 0 ? "Current version" : rev.displayAuthor)
                                        .font(.subheadline.weight(.semibold))
                                    Text(rev.formattedSize)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let d = rev.date {
                                    Text(d.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if !rev.summary.isEmpty {
                                    Text(rev.summary)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if model.restoredCommit == rev.commitID {
                                Label("Restored", systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            } else if index > 0 {
                                Button("Restore") { confirmRestore = rev }
                                    .buttonStyle(.bordered)
                                    .disabled(model.working)
                            }
                        }
                        .padding(10)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 280)
        }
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
