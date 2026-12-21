/// Recent server activity across connected accounts (macOS window; iOS embeds the same feed in Activity).
struct RecentChangesView: View {
    let model: AppModel
    @State private var events: [(account: AccountConfig, event: ServerActivityEvent)] = []
    @State private var loading = false

    var body: some View {
        Group {
            if model.accounts.isEmpty {
                ContentUnavailableView(
                    "No Accounts",
                    systemImage: "clock",
                    description: Text("Add a Seafile account to see recent file changes here.")
                )
            } else if loading && events.isEmpty {
                ProgressView("Loading activity…")
            } else if events.isEmpty {
                ContentUnavailableView {
                    Label("No Recent Changes", systemImage: "clock")
                } description: {
                    Text("File edits, uploads, and renames reported by your server appear here.")
                } actions: {
                    Button("Refresh") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List(events, id: \.event.id) { entry in
                    HStack(spacing: 12) {
                        StatusIconBadge(symbol: symbol(for: entry.event.opType), tint: .active, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.event.displayTitle).font(.subheadline.weight(.semibold))
                            Text("\(entry.event.displayAction) by \(entry.event.displayAuthor) · \(entry.event.repoName)")
                                .font(.caption)
                                .secondaryText()
                        }
                        Spacer()
                        if let t = entry.event.time {
                            Text(RelativeTime.ago(t))
                                .font(.caption)
                                .secondaryText()
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 340, idealHeight: 460)
        #endif
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await load() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(loading || model.accounts.isEmpty)
            }
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        var all: [(account: AccountConfig, event: ServerActivityEvent)] = []
        for account in model.accounts where !model.isSignedOut(account) {
            let items = await model.fetchActivities(for: account)
            all.append(contentsOf: items.map { (account, $0) })
        }
        events = all.sorted { ($0.event.time ?? .distantPast) > ($1.event.time ?? .distantPast) }
    }

    private func symbol(for opType: String) -> String {
        switch opType.lowercased() {
        case "create": return "doc.badge.plus"
        case "edit": return "pencil"
        case "delete": return "trash"
        case "rename", "move": return "arrow.right.doc.on.clipboard"
        default: return "clock"
        }
    }
}
