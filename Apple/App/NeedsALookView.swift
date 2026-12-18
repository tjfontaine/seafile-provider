/// Everything that needs a person: kept-both copies, refused deletes, uploads that keep failing,
/// encrypted libraries, sign-in. Each row offers only the actions that make sense for it; an action that
/// stops a change from reaching the server is destructive and confirmed first (finding 123).
struct NeedsALookView: View {
    let model: AppModel

    var body: some View {
        VStack {
            if model.needsALookCount == 0 {
                ContentUnavailableView("Nothing Needs a Look", systemImage: "checkmark.circle",
                                       description: Text("Conflicts and files that couldn't sync appear here."))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(A11yID.NeedsALook.empty)
            } else {
                List {
                    ForEach(model.accounts) { account in
                        let items = model.status[account.id]?.needsALook ?? []
                        if !items.isEmpty {
                            Section(account.displayName) {
                                ForEach(items) { item in
                                    NeedsALookRow(item: item) { action in model.perform(action, on: item, account: account) }
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 300)
    }
}

struct NeedsALookRow: View {
    let item: NeedsALookItem
    let act: (NeedsALookItem.Action) -> Void
    @State private var confirming: NeedsALookItem.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.NeedsALook.itemHeadline(item.id))
            Text("\(item.library) · \(item.path)").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.NeedsALook.itemLocation(item.id))
            // the kept copy's name, or what happens next (finding 122), at a readable size (finding 124)
            if let d = item.detailLine { // never the raw server text (it stays in Diagnostics)
                Text(d).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.NeedsALook.itemDetail(item.id))
            }
            HStack {
                ForEach(item.actions, id: \.self) { a in
                    Button(a.title, role: a.isDestructive ? .destructive : nil) {
                        if item.confirmation(for: a) != nil { confirming = a } else { act(a) }
                    }
                    .accessibilityIdentifier(A11yID.NeedsALook.itemAction(item.id, action: a.rawValue))
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.NeedsALook.item(item.id))
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible) {
            if let a = confirming, let c = confirmation {
                Button(c.confirm, role: .destructive) { confirming = nil; act(a) }
                    .accessibilityIdentifier(A11yID.NeedsALook.confirmDontUpload)
                Button("Cancel", role: .cancel) { confirming = nil }
            }
        } message: {
            Text(confirmation?.message ?? "")
        }
    }

    var confirmation: Confirmation? { confirming.flatMap { item.confirmation(for: $0) } }
}
