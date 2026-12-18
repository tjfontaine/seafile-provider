/// Accounts: names, addresses, hidden libraries, sign out, remove.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section("General") {
                Toggle("Open Seafile at login (notices server changes)", isOn: Binding(
                    get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
                .accessibilityIdentifier(A11yID.Settings.startAtLogin)
            }
            ForEach(model.accounts) { account in
                AccountSettings(model: model, account: account)
            }
            if model.accounts.isEmpty { Text("No accounts yet.").accessibilityIdentifier(A11yID.Settings.noAccounts) }
            Section { // finding 89
                Button("Add account…") { model.showSignIn(nil) }
                    .accessibilityIdentifier(A11yID.Settings.addAccount)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding()
    }
}

struct AccountSettings: View {
    let model: AppModel
    let account: AccountConfig
    @State private var alternate = ""
    @State private var libraries: [Library] = []
    @State private var confirmRemove = false

    var body: some View {
        Section(account.displayName) {
            LabeledContent("Server", value: account.primaryURL.absoluteString)
                .accessibilityIdentifier(A11yID.Settings.server(account.id))
            HStack {
                TextField("Alternate address", text: $alternate)
                    .accessibilityIdentifier(A11yID.Settings.alternate(account.id))
                Button("Save") {
                    var a = account
                    a.alternateURL = alternate.isEmpty ? nil : try? AccountConfig.normalize(alternate, allowInsecureHTTP: a.allowInsecureHTTPAlternate)
                    model.update(a)
                }
                .accessibilityIdentifier(A11yID.Settings.alternateSave(account.id))
            }
            ForEach(libraries, id: \.id.value) { l in
                Toggle(l.name, isOn: Binding(
                    get: { !account.hiddenLibraries.contains(l.id.value) },
                    set: { show in
                        var a = account
                        if show { a.hiddenLibraries.remove(l.id.value) } else { a.hiddenLibraries.insert(l.id.value) }
                        model.update(a)
                    }))
                .accessibilityIdentifier(A11yID.Settings.library(account.id, repoID: l.id.value))
            }
            HStack {
                if model.isSignedOut(account) {
                    Button("Sign in…") { model.showSignIn(account) } // pre-filled for this account (finding 90)
                        .accessibilityIdentifier(A11yID.Settings.signIn(account.id))
                } else {
                    Button("Sign out") { Task { await model.signOut(account) } }
                        .accessibilityIdentifier(A11yID.Settings.signOut(account.id))
                }
                Spacer()
                Button("Remove account…") { confirmRemove = true }
                    .accessibilityIdentifier(A11yID.Settings.remove(account.id))
            }
            if confirmRemove {
                HStack {
                    Text("Removes this account from Finder. Files already on the server stay there.").font(.caption)
                    Button("Remove") { Task { await model.remove(account) } }
                        .accessibilityIdentifier(A11yID.Settings.removeConfirm(account.id))
                    Button("Cancel") { confirmRemove = false }
                        .accessibilityIdentifier(A11yID.Settings.removeCancel(account.id))
                }
            }
        }
        .task {
            alternate = account.alternateURL?.absoluteString ?? ""
            libraries = await model.libraries(for: account, writableOnly: false)
        }
    }
}
