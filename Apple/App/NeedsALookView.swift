/// Everything that needs a person: kept-both copies, refused deletes, uploads that keep failing,
/// encrypted libraries, sign-in. Each row offers only the actions that make sense for it.
struct NeedsALookView: View {
    let model: AppModel

    var body: some View {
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
            if model.needsALookCount == 0 {
                Text("Nothing needs a look.").foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.NeedsALook.empty)
            }
        }
        .frame(minWidth: 520, minHeight: 300)
    }
}

struct NeedsALookRow: View {
    let item: NeedsALookItem
    let act: (NeedsALookItem.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.headline)
                .accessibilityIdentifier(A11yID.NeedsALook.itemHeadline(item.id))
            Text("\(item.library) · \(item.path)").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.NeedsALook.itemLocation(item.id))
            if let d = item.detail { Text(d).font(.caption2).foregroundStyle(.secondary) }
            HStack {
                ForEach(item.actions, id: \.self) { a in
                    Button(Self.title(a)) { act(a) }
                        .accessibilityIdentifier(A11yID.NeedsALook.itemAction(item.id, action: a.rawValue))
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.NeedsALook.item(item.id))
    }

    static func title(_ a: NeedsALookItem.Action) -> String {
        switch a {
        case .openInBrowser: "Open in browser"
        case .revealInFinder: "Show in Finder"
        case .retry: "Try again"
        case .dismiss: "Dismiss"
        case .signIn: "Sign in…"
        }
    }
}
