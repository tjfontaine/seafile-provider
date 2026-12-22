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
                                    NeedsALookRow(item: item, accountName: account.displayName) { action in model.perform(action, on: item, account: account) }
                                }
                            }
                        }
                    }
                }
            }
        }
        #if os(macOS) || os(Linux)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 300)
        #endif
    }
}

struct NeedsALookRow: View {
    let item: NeedsALookItem
    let accountName: String
    let act: (NeedsALookItem.Action) -> Void
    @State private var confirming: NeedsALookItem.Action?

    init(item: NeedsALookItem, accountName: String, act: @escaping (NeedsALookItem.Action) -> Void,
         confirming: NeedsALookItem.Action? = nil) {
        self.item = item
        self.accountName = accountName
        self.act = act
        _confirming = State(initialValue: confirming)
    }

    /// The bold title: the file's name, or for an account- or library-level item (path "/") the account or library.
    var title: String { StatusPresentation.lookTitle(item, accountName: accountName) }

    /// What a button or menu item does: ask first when the action needs it, else act (finding 123).
    private func choose(_ a: NeedsALookItem.Action) {
        if item.confirmation(for: a) != nil { confirming = a } else { act(a) }
    }

    private func actionButton(_ a: NeedsALookItem.Action) -> some View {
        Button(a.title, role: a.isDestructive ? .destructive : nil) { choose(a) }
            .accessibilityLabel(AccountSpeech.itemAction(a.title, file: item.speechSubject(accountName: accountName))) // finding 158
            .accessibilityIdentifier(A11yID.NeedsALook.itemAction(item.id, action: a.rawValue))
    }

    private func isProminent(_ a: NeedsALookItem.Action) -> Bool {
        a == .retry || a == .signIn
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StatusIconBadge(
                symbol: StatusPresentation.kindSymbol(item.kind),
                tint: item.kind == .uploadFailed || item.kind == .deleteRefused ? .attention : .quiet,
                size: 34
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                // library and parent folder; none when it would repeat the title. The full path is the tooltip.
                if let location = StatusPresentation.lookLocation(item, accountName: accountName) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder").font(.caption2).accessibilityHidden(true)
                        Text(location).font(.caption)
                            .accessibilityIdentifier(A11yID.NeedsALook.itemLocation(item.id))
                    }
                    .secondaryText()
                    .help(item.locationLine(accountName: accountName))
                }
                Text(item.headline).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.NeedsALook.itemHeadline(item.id))
                // the kept copy's name, or what happens next (finding 122), at a readable size (finding 124)
                if let d = item.detailLine { // never the raw server text (it stays in Diagnostics)
                    Text(d).font(.callout).secondaryText().fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(A11yID.NeedsALook.itemDetail(item.id))
                }
                HStack {
                    if let first = item.actions.first {
                        if isProminent(first) {
                            actionButton(first).buttonStyle(.borderedProminent)
                        } else {
                            actionButton(first).buttonStyle(.bordered)
                        }
                    }
                    // one action: no empty "⋯" menu (Review Focus 4)
                    if item.actions.count > 1 {
                        Menu {
                            ForEach(Array(item.actions.dropFirst()), id: \.self) { a in
                                Button(a.title, role: a.isDestructive ? .destructive : nil) { choose(a) }
                                    .accessibilityLabel(AccountSpeech.itemAction(a.title, file: item.speechSubject(accountName: accountName)))
                                    .accessibilityIdentifier(A11yID.NeedsALook.itemAction(item.id, action: a.rawValue))
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .accessibilityLabel(StatusPresentation.moreActions(title))
                        .help(StatusPresentation.moreActions(title))
                    }
                }
            }
        }
        .padding(.vertical, 4)
        // a container, so each button stays its own element (finding 159a: in the List the row read as
        // one element and its Sign In… button couldn't be reached); the actions are also on the row
        .accessibilityElement(children: .contain)
        .modifier(RowActions(item: item, accountName: accountName, run: choose))
        .accessibilityIdentifier(A11yID.NeedsALook.item(item.id))
        // The action is the dialog's `presenting` data (finding 267, Mac VERIFY 136: the first real click on
        // Don't Upload closed the dialog without acting). Apple: the data "should not change after the
        // presentation occurs", and "all actions in a confirmation dialog will dismiss the dialog after the
        // action runs", so the buttons no longer clear the state their own content is built from.
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { a in
            Button(item.confirmation(for: a)?.confirm ?? a.title, role: .destructive) { act(a) }
                .accessibilityIdentifier(A11yID.NeedsALook.confirmDontUpload)
            Button("Cancel", role: .cancel) {}
        } message: { a in
            Text(item.confirmation(for: a)?.message ?? "")
        }
    }

    var confirmation: Confirmation? { confirming.flatMap { item.confirmation(for: $0) } }
}

/// Each of a row's buttons as a named VoiceOver action on the row too (finding 159a).
struct RowActions: ViewModifier {
    let item: NeedsALookItem
    let accountName: String
    let run: (NeedsALookItem.Action) -> Void

    func body(content: Content) -> some View {
        content.accessibilityActions {
            ForEach(item.actions, id: \.self) { a in
                Button(AccountSpeech.itemAction(a.title, file: item.speechSubject(accountName: accountName))) { run(a) }
            }
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Needs a Look – every kind") { NeedsALookView(model: PreviewData.trouble()) }
#Preview("Needs a Look – nothing") { NeedsALookView(model: PreviewData.typical()) }
#Preview("Needs a Look – 30 rows") { NeedsALookView(model: PreviewData.crowded()) }
#Preview("Row", traits: .sizeThatFitsLayout) {
    NeedsALookRow(item: PreviewData.everyLook[0], accountName: "Home") { _ in }.padding()
}
// encryptedLibrary has two actions, so the one-action item is the sign-in row
#Preview("Row – one action", traits: .sizeThatFitsLayout) {
    NeedsALookRow(item: .signIn(), accountName: "Home") { _ in }.padding()
}
// the confirmation dialog needs a window, so check it in the running app (the preview host crashes)
#endif
