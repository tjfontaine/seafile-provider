#if os(macOS) || os(Linux)
/// Settings, in two panes (finding 117): General, and Accounts (a list with + and − and the selected
/// account's detail, like Internet Accounts).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettings(model: model)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(A11yID.Settings.general)
            }
            Tab("Accounts", systemImage: "person.crop.circle") {
                AccountsSettings(model: model)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(A11yID.Settings.accounts)
            }
        }
        .frame(minWidth: 620, idealWidth: 680, minHeight: 620, idealHeight: 640) // Restore Deleted Files in view (findings 179, 182)
        // where an account's unsynced changes went (finding 119)
        // a folder is named only if it exists and holds something (finding 142)
        .alert("Account Removed", isPresented: Binding(get: { model.removed != nil }, set: { if !$0 { model.removed = nil } })) {
            if let u = model.removed?.folder {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([u])
                    model.removed = nil
                }
                .accessibilityIdentifier(A11yID.Settings.removedFolderShow)
            }
            Button("OK", role: .cancel) { model.removed = nil }
        } message: {
            Text(model.removed?.message ?? "")
        }
    }
}

struct GeneralSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                // a checkbox for a single setting, with the reason in a footer (finding 110)
                Toggle(SettingsText.openAtLogin, isOn: Binding(get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier(A11yID.Settings.startAtLogin)
            } footer: {
                Text(SettingsText.openAtLoginFooter).font(.callout).secondaryText()
            }
            Section("Troubleshooting") {
                Button("Diagnostics…") { model.show(WindowID.diagnostics) }
                    .accessibilityIdentifier(A11yID.Settings.diagnostics)
            }
            UpdatesSection() // version and Check for Updates… (Apple/App/UpdatesSettings.swift)
        }
        .formStyle(.grouped)
    }
}

struct AccountsSettings: View {
    let model: AppModel
    @State private var selected: String?
    @State private var confirmRemove = false

    /// `selected` seeds the selection (previews open on an account); the `.task` still defaults to the first.
    init(model: AppModel, selected: String? = nil) {
        self.model = model
        _selected = State(initialValue: selected)
    }

    var account: AccountConfig? { model.accounts.first { $0.id == selected } }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: $selected) {
                    ForEach(model.accounts) { a in
                        // the name cut at its end so its start stays (finding 152: "Emil…ndon" lost the user
                        // part), then user and server, then the status; the tooltip adds the full address
                        // instead of repeating the name (finding 144: names wrapped mid-token)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            // the state's symbol, tinted; the combined label below already says the state, and a check means synced
                            Image(systemName: StatusPresentation.rowSymbol(model.status[a.id], signedOut: model.isSignedOut(a)))
                                .tinted(StatusPresentation.rowTint(model.status[a.id], signedOut: model.isSignedOut(a)))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading) {
                                // the tooltip on one view only: on the stack each child repeated it (finding 166)
                                Text(a.displayName).lineLimit(1).truncationMode(.tail).help(AccountRowText.help(a))
                                Text(AccountRowText.caption(a)).font(.caption).secondaryText().lineLimit(1).truncationMode(.tail)
                                Text(model.line(a)).font(.caption).secondaryText().lineLimit(1).truncationMode(.tail)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(AccountSpeech.summary(a.displayName, status: model.line(a)))
                        .accessibilityIdentifier(A11yID.Settings.accountRow(a.id))
                        .tag(a.id)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(A11yID.Settings.accountList)
                HStack(spacing: 0) {
                    Button { model.showSignIn(nil) } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Add Account…")
                        .help("Add Account…")
                        .accessibilityIdentifier(A11yID.Settings.addAccount)
                    Button { confirmRemove = true } label: { Image(systemName: "minus") }
                        .buttonStyle(.borderless)
                        .disabled(account == nil)
                        // names the selected account, so it isn't a second "Remove Account…" (finding 159c)
                        .accessibilityLabel(account.map { AccountSpeech.remove($0.displayName) } ?? "Remove Account…")
                        .help(account.map { AccountSpeech.remove($0.displayName) } ?? "Remove Account…")
                        .accessibilityIdentifier(A11yID.Settings.removeSelected)
                    Spacer()
                }
                .padding(6)
            }
            .frame(minWidth: 200, idealWidth: 220, maxWidth: 260)
            .focusSection() // Tab moves between the list and the account's controls (finding 150)
            Divider()
            if let a = account {
                AccountDetail(model: model, account: a, remove: { confirmRemove = true })
                    .focusSection()
            } else {
                ContentUnavailableView(model.accounts.isEmpty ? "No Accounts" : "No Account Selected", systemImage: "person.crop.circle",
                                       description: Text(model.accounts.isEmpty ? "Choose + to add a Seafile account." : "Choose an account on the left."))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(A11yID.Settings.noAccounts)
            }
        }
        .task { if selected == nil { selected = model.accounts.first?.id } }
        // a real destructive confirmation that says what happens (finding 119)
        .confirmationDialog(RemoveAccountText.title(account?.displayName ?? ""), isPresented: $confirmRemove, titleVisibility: .visible) {
            if let a = account {
                Button("Remove", role: .destructive) {
                    Task { await model.remove(a); selected = model.accounts.first?.id }
                }
                .accessibilityIdentifier(A11yID.Settings.removeConfirm(a.id))
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier(A11yID.Settings.removeCancel(a.id))
            }
        } message: {
            Text(RemoveAccountText.message(pending: account.flatMap { model.pendingChanges($0) }, notUploaded: account.map { model.notUploaded($0) } ?? 0))
        }
    }
}
#endif

struct AccountDetail: View {
    let model: AppModel
    let account: AccountConfig
    let remove: () -> Void
    @State private var alternate = ""
    @State private var alternateProblem: AlternateAddress.Problem?
    @FocusState private var alternateFocused: Bool
    @State private var libraries: [Library] = []
    @State private var load: LoadState
    @State private var naming = false
    private struct UnlockSheetItem: Identifiable {
        let library: Library
        var id: String { library.id.value }
    }
    @State private var unlockingLibrary: UnlockSheetItem?
    @State private var unlockedRepoIDs: Set<String> = []
    @State private var storageInfo: SeafileClient.AccountStorageInfo?
    @State private var deviceDisk: DiskReading?
    @State private var localCacheBytes: Int64?

    enum LoadState: Equatable { case loading, loaded, signedOut, failed }

    /// `load` seeds the state (previews show each); the `.task` still reloads the libraries.
    init(model: AppModel, account: AccountConfig, remove: @escaping () -> Void, load: LoadState = .loading) {
        self.model = model
        self.account = account
        self.remove = remove
        _load = State(initialValue: load)
    }

    var body: some View {
        Form {
            #if os(iOS)
            if let freeing = model.freeingSpace[account.id] {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(freeing).font(.callout)
                    }
                }
            } else if let r = model.spaceResult, r.accountID == account.id {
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
            #endif
            Section {
                let snap = model.status[account.id]
                let signedOut = model.isSignedOut(account)
                HStack(spacing: 12) {
                    AccountAvatar(
                        name: account.displayName,
                        symbol: StatusPresentation.rowSymbol(snap, signedOut: signedOut),
                        tint: StatusPresentation.rowTint(snap, signedOut: signedOut),
                        size: 44
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.displayName).font(.headline)
                        // the host, with the full address in the tooltip (finding 121)
                        Text(account.serverHost).font(.subheadline).secondaryText()
                            .help(account.primaryURL.absoluteString)
                            .accessibilityIdentifier(A11yID.Settings.server(account.id))
                        Text(signedOut ? "Signed out" : account.signedInAs).font(.caption).secondaryText()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                HStack {
                    if signedOut {
                        Button("Sign In…") { model.showSignIn(account) } // pre-filled for this account (finding 90)
                            .accessibilityLabel(AccountSpeech.signIn(account.displayName)) // finding 158
                            .accessibilityIdentifier(A11yID.Settings.signIn(account.id))
                    } else {
                        Button("Sign Out") { Task { await model.signOut(account) } }
                            .accessibilityLabel(AccountSpeech.signOut(account.displayName))
                            .accessibilityIdentifier(A11yID.Settings.signOut(account.id))
                    }
                    Spacer()
                    Button("Remove Account…", role: .destructive) { remove() }
                        .accessibilityLabel(AccountSpeech.remove(account.displayName))
                        .accessibilityIdentifier(A11yID.Settings.remove(account.id))
                }
            }
            if storageInfo != nil || deviceDisk != nil || localCacheBytes != nil {
                Section("Storage") {
                    if let s = storageInfo {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.fill")
                                    .foregroundStyle(s.isCritical ? Color.red : (s.isNearFull ? Color.orange : Color.accentColor))
                                    .accessibilityHidden(true)
                                Text(s.summaryLine)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                if let avail = s.available {
                                    Text("\(DiskReading.formattedByteCount(avail)) free")
                                        .font(.caption)
                                        .secondaryText()
                                } else {
                                    Text("Unlimited")
                                        .font(.caption)
                                        .secondaryText()
                                }
                            }
                            if let fraction = s.fractionUsed {
                                ProgressView(value: fraction)
                                    .tint(s.isCritical ? .red : (s.isNearFull ? .orange : .accentColor))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    if let cacheBytes = localCacheBytes {
                        HStack(spacing: 8) {
                            Image(systemName: "archivebox")
                                .secondaryText()
                                .accessibilityHidden(true)
                            Text("Local cache: \(DiskReading.formattedByteCount(cacheBytes))")
                                .font(.callout)
                                .secondaryText()
                            Spacer()
                            if let freeing = model.freeingSpace[account.id] {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(freeing).font(.caption).secondaryText()
                                }
                            } else {
                                Button("Free Up Space") { model.freeUpSpace(account) }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                    if let disk = deviceDisk {
                        HStack(spacing: 8) {
                            Image(systemName: "internaldrive")
                                .secondaryText()
                                .accessibilityHidden(true)
                            Text("\(DiskReading.formattedByteCount(disk.available)) free on \(HostPlatform.current.devicePhrase)")
                                .font(.callout)
                                .secondaryText()
                            if localCacheBytes == nil {
                                Spacer()
                                if model.freeingSpace[account.id] != nil {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Free Up Space") { model.freeUpSpace(account) }
                                        .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                    if let r = model.spaceResult, r.accountID == account.id {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: r.level == .success ? "checkmark.circle.fill" : "info.circle.fill")
                                .tinted(r.level == .success ? .ok : .active)
                                .accessibilityHidden(true)
                            Text(r.level == .success ? "\(r.text) Files remain safely on Seafile." : r.text)
                                .font(.callout)
                                .secondaryText()
                            Spacer()
                            Button("Dismiss") { model.spaceResult = nil }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }
            }
            Section {
                // applied on Return or on leaving the field; an invalid entry keeps the old address (finding 118)
                TextField("Other address", text: $alternate, prompt: Text("Optional"))
                    .urlInputIfIOS()
                    .focused($alternateFocused)
                    .onSubmit { applyAlternate() }
                    .onChange(of: alternateFocused) { _, focused in if !focused { applyAlternate() } }
                    .accessibilityIdentifier(A11yID.Settings.alternate(account.id))
                if let p = alternateProblem {
                    Label(p.description, systemImage: "exclamationmark.triangle.fill").font(.callout)
                        .accessibilityIdentifier(A11yID.Settings.alternateProblem(account.id))
                }
            } header: {
                #if os(iOS)
                Text("Other address")
                #endif
            } footer: {
                Text(AlternateAddress.footer).font(.callout).secondaryText()
            }
            Section {
                switch load {
                case .loading:
                    ProgressView().controlSize(.small).accessibilityIdentifier(A11yID.Settings.librariesState(account.id))
                case .signedOut:
                    Text(SettingsText.librariesSignedOut).accessibilityIdentifier(A11yID.Settings.librariesState(account.id))
                case .failed:
                    HStack {
                        Label(SettingsText.librariesFailed, systemImage: "exclamationmark.triangle.fill")
                            .accessibilityIdentifier(A11yID.Settings.librariesState(account.id))
                        Spacer()
                        Button("Try Again") { Task { await reload() } }
                            .accessibilityIdentifier(A11yID.Settings.librariesRetry(account.id))
                    }
                case .loaded:
                    if libraries.isEmpty {
                        Text(SettingsText.librariesEmpty).accessibilityIdentifier(A11yID.Settings.librariesState(account.id))
                    }
                    let groups = StatusPresentation.groupedLibraries(libraries)
                    ForEach(groups) { group in
                        if groups.count > 1 || group.kind == .shared {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .secondaryText()
                                .padding(.vertical, 2)
                        }
                        ForEach(group.libraries, id: \.id.value) { l in
                            libraryRow(l)
                        }
                    }
                    Button {
                        naming = true
                    } label: {
                        Label(SettingsText.newLibrary, systemImage: "plus")
                    }
                    .accessibilityIdentifier(A11yID.Settings.newLibrary(account.id))
                    if !libraries.isEmpty {
                        // deleted files are in each library's trash on the website (finding 133)
                        Menu("Restore Deleted Files") { // labelled with the account (finding 158)
                            ForEach(libraries, id: \.id.value) { l in
                                Button(l.name) { model.openTrash(l, account: account) }
                            }
                        }
                        // a pull-down button: its menu opens at the button, not near the Dock (finding 174)
                        .menuStyle(.button)
                        .fixedSize()
                        .accessibilityLabel(AccountSpeech.restoreDeleted(account.displayName))
                        .accessibilityIdentifier(A11yID.Settings.restoreDeleted(account.id))
                    }
                }
            } header: {
                Text(SettingsText.librariesHeading)
            } footer: {
                Text(SettingsText.librariesFooter).font(.callout).secondaryText()
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $naming) {
            NewLibrarySheet(model: model, account: account, existingNames: libraries.map(\.name)) {
                Task { await reload() }
            }
        }
        .sheet(item: $unlockingLibrary) { item in
            EncryptedLibraryUnlockView(model: model, account: account, library: item.library)
                .onDisappear {
                    if model.isLibraryUnlocked(item.library.id) {
                        unlockedRepoIDs.insert(item.library.id.value)
                    }
                }
        }
        .accessibilityElement(children: .contain) // the id stays on the form, not its fields (Mac re-test of ba30fae)
        .accessibilityIdentifier(A11yID.Settings.account(account.id))
        .task(id: account.id) {
            alternate = account.alternateURL?.absoluteString ?? ""
            alternateProblem = nil
            await reload()
        }
        .onChange(of: model.freeingSpace[account.id]) { oldValue, newValue in
            if oldValue != nil && newValue == nil {
                Task {
                    localCacheBytes = await model.localCacheBytes(for: account)
                    deviceDisk = DiskReading.of(AppGroup.container)
                }
            }
        }
    }

    func applyAlternate() {
        switch AlternateAddress.parse(alternate, primary: account.primaryURL, allowInsecureHTTP: account.allowInsecureHTTPAlternate) {
        case .success(let u):
            alternateProblem = nil
            guard u != account.alternateURL else { return }
            var a = account
            a.alternateURL = u
            model.update(a)
        case .failure(let p):
            alternateProblem = p // the saved address is unchanged
        }
    }

    @ViewBuilder
    private func libraryRow(_ l: Library) -> some View {
        Toggle(isOn: Binding(
            get: { !account.hiddenLibraries.contains(l.id.value) },
            set: { show in
                var a = account
                if show { a.hiddenLibraries.remove(l.id.value) } else { a.hiddenLibraries.insert(l.id.value) }
                model.update(a)
            })) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(l.name)
                        if !l.isOwned {
                            Text(StatusPresentation.libraryPermissionBadge(l))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(l.isReadOnly ? Color.secondary : Color.accentColor)
                        }
                    }
                    if let ownerLine = StatusPresentation.libraryOwnerLine(l) {
                        Text(ownerLine).font(.caption).secondaryText()
                    } else if l.isReadOnly {
                        // read-only has no row below, so its kind is said here, not by the lock alone
                        Text(StatusPresentation.libraryKind(l)).font(.caption).secondaryText()
                    }
                }
            } icon: {
                // one column for every symbol, so the names line up
                Image(systemName: StatusPresentation.librarySymbol(l)).frame(width: 20, alignment: .center)
            }
            .help(StatusPresentation.libraryKind(l))
        }
        .checkboxStyleIfMac() // a list of choices, not settings that switch modes (finding 120)
        // the icon's meaning in words; the value stays the checkbox's on or off
        .accessibilityLabel("\(l.name), \(StatusPresentation.libraryKind(l))")
        .accessibilityIdentifier(A11yID.Settings.library(account.id, repoID: l.id.value))
        // a library the person doesn't own is read-only in Finder unless they allow changes (P0)
        // read-only libraries get no row: the caption and the label say so
        if l.encrypted {
            let isUnlocked = unlockedRepoIDs.contains(l.id.value) || model.isLibraryUnlocked(l.id)
            HStack(spacing: 8) {
                Label(
                    isUnlocked ? "Decryption key saved locally" : "Locked",
                    systemImage: isUnlocked ? "lock.open.fill" : "lock.fill"
                )
                .font(.caption)
                .secondaryText()
                Spacer()
                if isUnlocked {
                    Button("Lock") {
                        model.lockEncryptedLibrary(l.id, account: account)
                        unlockedRepoIDs.remove(l.id.value)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                } else {
                    Button("Unlock…") {
                        unlockingLibrary = UnlockSheetItem(library: l)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
            .padding(.leading, 28)
        }
        if !l.isOwned && !l.isReadOnly {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(SettingsText.allowChanges, isOn: Binding(
                    get: { account.writableSharedLibraries.contains(l.id.value) },
                    set: { on in
                        var a = account
                        if on { a.writableSharedLibraries.insert(l.id.value) } else { a.writableSharedLibraries.remove(l.id.value) }
                        model.update(a)
                    }))
                .checkboxStyleIfMac()
                .accessibilityIdentifier(A11yID.Settings.allowChanges(account.id, repoID: l.id.value))
                Text(SettingsText.sharedFooter).font(.callout).secondaryText()
            }
        }
    }

    func reload() async {
        load = .loading
        #if DEBUG
        if model.isPreview {
            deviceDisk = DiskReading(available: 128_500_000_000, total: 512_000_000_000)
        } else {
            deviceDisk = DiskReading.of(AppGroup.container)
        }
        #else
        deviceDisk = DiskReading.of(AppGroup.container)
        #endif
        async let storage = model.fetchStorage(for: account)
        async let cacheSize = model.localCacheBytes(for: account)
        do {
            libraries = try await model.loadLibraries(for: account, writableOnly: false)
            load = .loaded
        } catch is AppModel.NotSignedIn {
            load = .signedOut
        } catch {
            load = model.isSignedOut(account) ? .signedOut : .failed
        }
        storageInfo = await storage
        localCacheBytes = await cacheSize
    }
}

struct NewLibrarySheet: View {
    let model: AppModel
    let account: AccountConfig
    let existingNames: [String]
    let onCreated: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    @State private var encrypted = false
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var creating = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(SettingsText.newLibraryTitle).font(.headline)
            Text(SettingsText.newLibraryMessage).font(.callout).secondaryText()
            Form {
                TextField("Name", text: $name)
                TextField("Description", text: $description, prompt: Text("Optional"))
                Toggle("Encrypted library", isOn: $encrypted)
                if encrypted {
                    SecureField("Password (at least 8 characters)", text: $password)
                    SecureField("Confirm password", text: $confirmPassword)
                    Text("Encrypted libraries are protected with a password that isn't stored on the server.")
                        .font(.caption)
                        .secondaryText()
                }
            }
            .formStyle(.grouped)
            if let p = problem {
                Label(p, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .disabled(creating)
                Button("Create") { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        #if os(macOS) || os(Linux)
        .frame(minWidth: 380, idealWidth: 420)
        #endif
    }

    private func submit() {
        if let p = SettingsText.newLibraryProblem(name, existing: existingNames) {
            problem = p
            return
        }
        if let p = SettingsText.newLibraryPasswordProblem(password, confirm: confirmPassword, encrypted: encrypted) {
            problem = p
            return
        }
        problem = nil
        creating = true
        let libName = name
        let libDesc = description
        let libPassword = encrypted ? password : nil
        Task {
            do {
                try await model.createLibrary(named: libName, description: libDesc, password: libPassword, for: account)
                creating = false
                onCreated()
                dismiss()
            } catch {
                creating = false
                problem = SettingsText.newLibraryFailed
            }
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#if os(macOS) || os(Linux)
// SettingsView opens on General; the Accounts previews show that tab's pane on its own.
#Preview("Settings – General") { SettingsView(model: PreviewData.typical()) }
#Preview("Accounts – typical") { AccountsSettings(model: PreviewData.typical()).frame(width: 680, height: 640) }
#Preview("Accounts – none") { AccountsSettings(model: PreviewData.empty()).frame(width: 680, height: 640) }
#Preview("Accounts – long name, many libraries") { AccountsSettings(model: PreviewData.crowded()).frame(width: 680, height: 640) }
#Preview("Accounts – second selected") {
    AccountsSettings(model: PreviewData.typical(), selected: PreviewData.work.id).frame(width: 680, height: 640)
}
#endif
#Preview("Account detail") {
    AccountDetail(model: PreviewData.typical(), account: PreviewData.home, remove: {}).frame(width: 460, height: 600)
}
#Preview("Account detail – libraries failed") {
    let m = PreviewData.typical()
    m.previewLibraryFailure = [PreviewData.home.id]
    return AccountDetail(model: m, account: PreviewData.home, remove: {}, load: .failed).frame(width: 460, height: 600)
}
#Preview("Account detail – loading") {
    let m = PreviewData.typical()
    m.previewLibrarySlow = [PreviewData.home.id]
    return AccountDetail(model: m, account: PreviewData.home, remove: {}, load: .loading).frame(width: 460, height: 600)
}
#Preview("Account detail – signed out") {
    AccountDetail(model: PreviewData.trouble(), account: PreviewData.lapsed, remove: {}).frame(width: 460, height: 600)
}
#endif
