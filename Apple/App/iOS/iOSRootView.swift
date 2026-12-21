/// Adaptive root UI for iPhone and iPad.
struct iOSRootView: View {
    @Bindable var model: AppModel

    var body: some View {
        let activity = ActivityModel.build(
            accounts: model.accounts,
            status: model.status,
            uploadLines: model.uploads.lines,
            freeingSpace: model.freeingSpace
        )
        TabView(selection: $model.selectedTab) {
            Tab("Accounts", systemImage: "externaldrive", value: AppModel.iOSTab.accounts) {
                iOSAccountsTab(model: model)
            }
            Tab("Activity", systemImage: "arrow.up.arrow.down.circle", value: AppModel.iOSTab.activity) {
                iOSActivityView(model: model)
            }
            .badge(activity.activeCount)
            Tab("Needs a Look", systemImage: "exclamationmark.triangle", value: AppModel.iOSTab.needsALook) {
                NavigationStack {
                    NeedsALookView(model: model)
                        .refreshable { model.syncNow() }
                        .navigationTitle("Needs a Look")
                }
            }
            .badge(model.needsALookCount)
            Tab("Settings", systemImage: "gearshape", value: AppModel.iOSTab.settings) {
                iOSSettingsTab(model: model)
            }
        }
        .sheet(isPresented: $model.showOnboardingSheet) {
            NavigationStack {
                OnboardingView(model: model)
                    .navigationTitle(model.signInAccount == nil ? "Add Account" : "Sign In")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .alert("Account Removed", isPresented: Binding(get: { model.removed != nil }, set: { if !$0 { model.removed = nil } })) {
            Button("OK", role: .cancel) { model.removed = nil }
        } message: {
            Text(model.removed?.message ?? "")
        }
    }
}

private struct iOSAccountsTab: View {
    let model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var accountToRemove: AccountConfig?
    @State private var selectedAccountID: String?

    var body: some View {
        Group {
            if horizontalSizeClass == .regular && !model.accounts.isEmpty {
                splitLayout
            } else {
                compactLayout
            }
        }
        .confirmationDialog(
            RemoveAccountText.title(accountToRemove?.displayName ?? ""),
            isPresented: Binding(get: { accountToRemove != nil }, set: { if !$0 { accountToRemove = nil } }),
            titleVisibility: .visible,
            presenting: accountToRemove
        ) { account in
            Button("Remove", role: .destructive) {
                Task {
                    await model.remove(account)
                    if selectedAccountID == account.id { selectedAccountID = model.accounts.first?.id }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            Text(RemoveAccountText.message(pending: model.pendingChanges(account), notUploaded: model.notUploaded(account)))
        }
    }

    private var compactLayout: some View {
        NavigationStack {
            accountsList(selection: nil)
                .navigationTitle("Seafile")
                .toolbar { addAccountToolbarItem }
        }
    }

    private var splitLayout: some View {
        NavigationSplitView {
            accountsList(selection: $selectedAccountID)
                .navigationTitle("Seafile")
                .toolbar { addAccountToolbarItem }
        } detail: {
            if let account = model.accounts.first(where: { $0.id == selectedAccountID }) ?? model.accounts.first {
                NavigationStack {
                    AccountDetail(model: model, account: account, remove: { accountToRemove = account })
                        .navigationTitle(account.displayName)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItemGroup(placement: .primaryAction) {
                                Button("Free Up Space") { model.freeUpSpace(account) }
                                    .disabled(model.freeingSpace[account.id] != nil)
                                Button("Open in Files") { model.openInFinder(account) }
                            }
                        }
                }
            } else {
                ContentUnavailableView {
                    Label("No Accounts", systemImage: "person.crop.circle")
                } description: {
                    Text("Add a Seafile server to browse and sync your libraries in the Files app.")
                } actions: {
                    Button("Add Account") { model.showSignIn(nil) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task(id: model.accounts.map(\.id)) {
            if selectedAccountID == nil || !model.accounts.contains(where: { $0.id == selectedAccountID }) {
                selectedAccountID = model.accounts.first?.id
            }
        }
    }

    private var addAccountToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showSignIn(nil)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("Add Account")
        }
    }

    @ViewBuilder
    private func accountsList(selection: Binding<String?>?) -> some View {
        List(selection: selection) {
            if let p = model.problem {
                Section {
                    Label(p.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                    if let action = p.action, let title = p.button, let first = model.accounts.first {
                        Button(title) { model.perform(action, account: first) }
                    }
                    Button("Dismiss") { model.clearProblem() }
                }
            }
            if let r = model.spaceResult {
                Section {
                    Label {
                        Text(r.text).font(.callout)
                    } icon: {
                        Image(systemName: r.level == .success ? "checkmark.circle.fill" : "info.circle.fill")
                            .tinted(r.level == .success ? .ok : .active)
                    }
                    Button("Dismiss") { model.spaceResult = nil }
                }
            }
            if model.accounts.isEmpty {
                ContentUnavailableView {
                    Label("No Accounts", systemImage: "person.crop.circle")
                } description: {
                    Text("Add a Seafile server to browse and sync your libraries in the Files app.")
                } actions: {
                    Button("Add Account") { model.showSignIn(nil) }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                Section {
                    let header = iOSStatusHeader(
                        state: model.menuBarState,
                        needsALook: model.needsALookCount,
                        detail: StatusPresentation.headerDetail(Array(model.status.values)),
                        showChevron: model.needsALookCount > 0
                    )
                    if model.needsALookCount > 0 {
                        Button {
                            model.selectedTab = .needsALook
                        } label: {
                            header
                        }
                        .tint(.primary)
                        .accessibilityHint("Opens Needs a Look")
                    } else {
                        header
                    }
                }
                Section {
                    Button {
                        model.setPaused(!model.paused)
                    } label: {
                        Label(model.paused ? "Resume Syncing" : "Pause Syncing",
                              systemImage: model.paused ? "play.circle" : "pause.circle")
                    }
                    Button {
                        model.syncNow()
                    } label: {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        PlatformOpen.filesApp()
                    } label: {
                        Label("Open in Files", systemImage: "folder")
                    }
                }
                Section("Accounts") {
                    ForEach(model.accounts) { account in
                        Group {
                            if selection != nil {
                                iOSAccountRow(model: model, account: account)
                                    .tag(account.id)
                            } else {
                                NavigationLink {
                                    AccountDetail(model: model, account: account, remove: { accountToRemove = account })
                                        .navigationTitle(account.displayName)
                                        .navigationBarTitleDisplayMode(.inline)
                                        .toolbar(.hidden, for: .tabBar)
                                        .toolbar {
                                            ToolbarItemGroup(placement: .bottomBar) {
                                                Button("Free Up Space") { model.freeUpSpace(account) }
                                                    .disabled(model.freeingSpace[account.id] != nil)
                                                Spacer()
                                                Button("Open in Files") { model.openInFinder(account) }
                                            }
                                        }
                                } label: {
                                    iOSAccountRow(model: model, account: account)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                model.post(.syncNow, to: account)
                            } label: {
                                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .tint(.accentColor)
                        }
                        .contextMenu {
                            Button {
                                model.post(.syncNow, to: account)
                            } label: {
                                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                            }
                            Button {
                                model.openInFinder(account)
                            } label: {
                                Label("Open in Files", systemImage: "folder")
                            }
                            Button {
                                model.freeUpSpace(account)
                            } label: {
                                Label("Free Up Space", systemImage: "externaldrive.badge.minus")
                            }
                            .disabled(model.freeingSpace[account.id] != nil)
                        }
                    }
                }
            }
        }
        .refreshable {
            model.syncNow()
            await model.checkSetup()
        }
    }
}

private struct iOSStatusHeader: View {
    let state: MenuBarState
    let needsALook: Int
    let detail: String?
    var showChevron = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: state.panelSymbol)
                .font(.title2)
                .tinted(state.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.title(needsALook: needsALook))
                    .font(.headline)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .secondaryText()
                }
            }
            if showChevron {
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct iOSAccountRow: View {
    let model: AppModel
    let account: AccountConfig

    private var isBusy: Bool {
        StatusPresentation.accountState(model.status[account.id], signedOut: model.isSignedOut(account)) == .syncing
            || model.freeingSpace[account.id] != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: StatusPresentation.rowSymbol(model.status[account.id], signedOut: model.isSignedOut(account)))
                    .tinted(StatusPresentation.rowTint(model.status[account.id], signedOut: model.isSignedOut(account)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName).font(.headline).lineLimit(1)
                    Text(AccountRowText.caption(account)).font(.caption).secondaryText().lineLimit(1)
                    Text(model.freeingSpace[account.id] ?? model.line(account))
                        .font(.caption).secondaryText().lineLimit(2)
                }
                if isBusy {
                    Spacer(minLength: 4)
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Syncing")
                }
            }
            ForEach(model.notices[account.id] ?? [], id: \.message) { notice in
                Text(notice.message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct iOSSettingsTab: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Files App") {
                    Button {
                        PlatformOpen.filesApp()
                    } label: {
                        Label("Open Files App", systemImage: "folder")
                    }
                    Text("Turn on Seafile under Browse › ⋯ › Edit in the Files app.")
                        .font(.callout)
                        .secondaryText()
                }
                Section("Troubleshooting") {
                    NavigationLink("Diagnostics") {
                        DiagnosticsView(model: model)
                            .navigationTitle("Diagnostics")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: BuildInfo.current.line)
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(isPresented: $model.showDiagnosticsSheet) {
                DiagnosticsView(model: model)
                    .navigationTitle("Diagnostics")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("iOS – typical") { iOSRootView(model: PreviewData.typical()) }
#Preview("iOS – empty") { iOSRootView(model: PreviewData.empty()) }
#Preview("iOS – trouble") { iOSRootView(model: PreviewData.trouble()) }
#endif
