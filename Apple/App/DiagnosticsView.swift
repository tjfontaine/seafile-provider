/// What the extension last reported, the route in use, and a report to copy into a bug report.
/// The report has host names but no tokens, passwords or file contents.
struct DiagnosticsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                Text(model.diagnosticsReport())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier(A11yID.Diagnostics.report)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Copy report") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.diagnosticsReport(), forType: .string)
                }
                .accessibilityIdentifier(A11yID.Diagnostics.copyReport)
                Button("Sync now") { model.syncNow() }
                    .accessibilityIdentifier(A11yID.Diagnostics.syncNow)
                Spacer()
                ForEach(model.accounts) { a in
                    Button("Re-scan \(a.displayName)") { model.post(.resetChangeLog, to: a) }
                        .help("Makes Finder re-read everything from this account. Nothing is uploaded or deleted.")
                        .accessibilityIdentifier(A11yID.Diagnostics.rescan(a.id))
                }
            }
        }
        .padding()
        .frame(minWidth: 560, minHeight: 360)
    }
}
