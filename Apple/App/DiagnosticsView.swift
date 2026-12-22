/// What the extension last reported, the route in use, and a report to copy into a bug report.
/// The report has host names but no tokens, passwords or file contents.
/// Opened from Settings › General (finding 129: it sat beside Settings in the menu).
struct DiagnosticsView: View {
    let model: AppModel
    @State private var accountID: String?
    #if os(iOS)
    @State private var copied = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                Text(model.diagnosticsReport())
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("Diagnostics report") // finding 159f
                    .accessibilityValue(model.diagnosticsReport())
                    .accessibilityIdentifier(A11yID.Diagnostics.report)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                #if os(macOS) || os(Linux)
                Button("Copy Report") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.diagnosticsReport(), forType: .string)
                }
                .accessibilityIdentifier(A11yID.Diagnostics.copyReport)
                // a file to attach to a report (finding 204)
                Button("Save Diagnostics…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "Seafile diagnostics.txt"
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    try? model.diagnosticsReport().write(to: url, atomically: true, encoding: .utf8)
                }
                .accessibilityIdentifier(A11yID.Diagnostics.saveReport)
                Spacer()
                #endif
                // one picker and one button, however many accounts (finding 129: a row per account overflowed)
                if !model.accounts.isEmpty {
                    Picker("Account", selection: $accountID) {
                        ForEach(model.accounts) { a in Text(a.displayName).tag(Optional(a.id)) }
                    }
                    .labelsHidden() // the picker's own title is its label (finding 166: it was read twice)
                    .frame(maxWidth: 260)
                    .accessibilityIdentifier(A11yID.Diagnostics.account)
                    #if os(iOS)
                    Spacer()
                    #endif
                    Button("Rescan") {
                        if let a = model.accounts.first(where: { $0.id == accountID }) { model.post(.resetChangeLog, to: a) }
                    }
                    .disabled(accountID == nil)
                    .accessibilityLabel(AccountSpeech.rescan(model.accounts.first(where: { $0.id == accountID })?.displayName ?? "Account")) // finding 158
                    .help("Makes \(HostPlatform.current.fileAppName) read everything from this account again. Nothing is uploaded or deleted.")
                    .accessibilityIdentifier(A11yID.Diagnostics.rescan)
                }
            }
        }
        .padding()
        #if os(iOS)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    UIPasteboard.general.string = model.diagnosticsReport()
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy Report", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .accessibilityIdentifier(A11yID.Diagnostics.copyReport)
                ShareLink(item: model.diagnosticsReport()) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier(A11yID.Diagnostics.saveReport)
            }
        }
        #endif
        #if os(macOS) || os(Linux)
        .frame(minWidth: 560, minHeight: 360)
        #endif
        .task { if accountID == nil { accountID = model.accounts.first?.id } }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Diagnostics") { DiagnosticsView(model: PreviewData.trouble()) }
#endif
