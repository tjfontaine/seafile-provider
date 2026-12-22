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
    @State private var showSearch = false
    @State private var showScanner = false

    var body: some View {
        Group {
            if horizontalSizeClass == .regular && !model.accounts.isEmpty {
                splitLayout
            } else {
                compactLayout
            }
        }
        .sheet(isPresented: $showSearch) {
            NavigationStack {
                SearchView(model: model)
                    .navigationTitle("Search")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showSearch = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showScanner) {
            DocumentScannerSheet(model: model)
        }
        .confirmationDialog(
            RemoveAccountText.title(accountToRemove?.displayName ?? ""),
            isPresented: Binding(get: { accountToRemove != nil }, set: { if !$0 { accountToRemove = nil } }),
            titleVisibility: .visible,
            presenting: accountToRemove
        ) { account in
            Button("Remove and Discard Unsynced Changes", role: .destructive) {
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
                iOSWelcomeEmptyView { model.showSignIn(nil) }
            }
        }
        .task(id: model.accounts.map(\.id)) {
            if selectedAccountID == nil || !model.accounts.contains(where: { $0.id == selectedAccountID }) {
                selectedAccountID = model.accounts.first?.id
            }
        }
    }

    private var addAccountToolbarItem: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !model.accounts.isEmpty {
                Button {
                    showSearch = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search")
                Button {
                    showScanner = true
                } label: {
                    Image(systemName: "doc.viewfinder")
                }
                .accessibilityLabel("Scan Document")
            }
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
                Section {
                    iOSWelcomeEmptyView { model.showSignIn(nil) }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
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
                    HStack(spacing: 10) {
                        iOSQuickActionTile(
                            title: "Open Files",
                            systemImage: "folder.fill",
                            prominent: true
                        ) {
                            PlatformOpen.filesApp()
                        }
                        iOSQuickActionTile(
                            title: "Sync Now",
                            systemImage: "arrow.triangle.2.circlepath",
                            prominent: false
                        ) {
                            model.syncNow()
                        }
                        iOSQuickActionTile(
                            title: model.paused ? "Resume" : "Pause",
                            systemImage: model.paused ? "play.fill" : "pause.fill",
                            prominent: false
                        ) {
                            model.setPaused(!model.paused)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
                }
                Section("Accounts") {
                    ForEach(model.accounts) { account in
                        Group {
                            if let selection {
                                iOSAccountRow(
                                    model: model,
                                    account: account,
                                    isSelected: selection.wrappedValue == account.id
                                )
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

private struct iOSWelcomeEmptyView: View {
    let addAccount: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 12) {
                BrandBadge(size: 68)
                Text("Welcome to Seafile")
                    .font(.title2.bold())
                Text("Keep your self-hosted libraries synced natively across iPhone, iPad, and Mac.")
                    .font(.subheadline)
                    .secondaryText()
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            VStack(alignment: .leading, spacing: 14) {
                featureRow(
                    symbol: "folder.fill",
                    tint: .active,
                    title: "Native Files Integration",
                    detail: "Browse, edit, and pin files right inside the Files app."
                )
                featureRow(
                    symbol: "square.and.arrow.up",
                    tint: .ok,
                    title: "Save from Anywhere",
                    detail: "Send photos, PDFs, and links straight to any library."
                )
                featureRow(
                    symbol: "arrow.triangle.2.circlepath",
                    tint: .active,
                    title: "Live Background Sync",
                    detail: "See active transfers and stay up to date automatically."
                )
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Button(action: addAccount) {
                Text("Add Account")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 20)
    }

    private func featureRow(symbol: String, tint: StatusTint, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            StatusIconBadge(symbol: symbol, tint: tint, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).secondaryText().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct iOSQuickActionTile: View {
    let title: String
    let systemImage: String
    let prominent: Bool
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(prominent ? Color.accentColor : Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(prominent ? Color.clear : Color.primary.opacity(contrast == .increased ? 0.25 : 0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct iOSStatusHeader: View {
    let state: MenuBarState
    let needsALook: Int
    let detail: String?
    var showChevron = false

    var body: some View {
        HStack(spacing: 14) {
            StatusIconBadge(symbol: state.panelSymbol, tint: state.tint, size: 42, rotating: state == .syncing)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.title(needsALook: needsALook))
                    .font(.headline)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .secondaryText()
                }
            }
            Spacer(minLength: 0)
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct iOSAccountRow: View {
    let model: AppModel
    let account: AccountConfig
    var isSelected: Bool = false
    @Environment(\.colorSchemeContrast) private var contrast

    private var snap: StatusSnapshot? { model.status[account.id] }
    private var signedOut: Bool { model.isSignedOut(account) }
    private var rowTint: StatusTint { StatusPresentation.rowTint(snap, signedOut: signedOut) }
    private var rowSymbol: String { StatusPresentation.rowSymbol(snap, signedOut: signedOut) }

    private var isBusy: Bool {
        StatusPresentation.accountState(snap, signedOut: signedOut) == .syncing
            || model.freeingSpace[account.id] != nil
    }

    private var statusBadgeText: String {
        if model.freeingSpace[account.id] != nil { return "Freeing…" }
        return StatusPresentation.shortLine(snap, signedOut: signedOut)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                AccountAvatar(name: account.displayName, symbol: rowSymbol, tint: rowTint, size: 40, selected: isSelected)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(account.displayName)
                        .font(.headline)
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .lineLimit(1)
                    Text(AccountRowText.caption(account))
                        .font(.caption)
                        .foregroundStyle(isSelected ? Color.white.mix(with: .clear, by: 0.16) : (contrast == .increased ? Color.primary : Color.secondary))
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(isSelected ? .white : nil)
                                .accessibilityLabel("Syncing")
                        }
                        Text(statusBadgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isSelected ? .white : rowTint.color(contrast))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        isSelected
                            ? Color.white.mix(with: .clear, by: 0.78)
                            : rowTint.color(contrast).mix(with: .clear, by: contrast == .increased ? 0.78 : 0.88),
                        in: Capsule()
                    )
                    if let freeing = model.freeingSpace[account.id] {
                        Text(freeing)
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white.mix(with: .clear, by: 0.16) : (contrast == .increased ? Color.primary : Color.secondary))
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            ForEach(model.notices[account.id] ?? [], id: \.message) { notice in
                Label(notice.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(isSelected ? .white : .orange)
            }
        }
        .padding(.vertical, 3)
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
