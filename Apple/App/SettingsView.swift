/// Accounts: names, addresses, hidden libraries, sign out, remove.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section("General") {
                Toggle("Open Seafile at login (notices server changes)", isOn: Binding(
                    get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
            }
            ForEach(model.accounts) { account in
                AccountSettings(model: model, account: account)
            }
            if model.accounts.isEmpty { Text("No accounts yet.") }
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
            HStack {
                TextField("Alternate address", text: $alternate)
                Button("Save") {
                    var a = account
                    a.alternateURL = alternate.isEmpty ? nil : try? AccountConfig.normalize(alternate, allowInsecureHTTP: a.allowInsecureHTTPAlternate)
                    model.update(a)
                }
            }
            ForEach(libraries, id: \.id.value) { l in
                Toggle(l.name, isOn: Binding(
                    get: { !account.hiddenLibraries.contains(l.id.value) },
                    set: { show in
                        var a = account
                        if show { a.hiddenLibraries.remove(l.id.value) } else { a.hiddenLibraries.insert(l.id.value) }
                        model.update(a)
                    }))
            }
            HStack {
                Button("Sign out") { Task { await model.signOut(account) } }
                Spacer()
                Button("Remove account…") { confirmRemove = true }
            }
            if confirmRemove {
                HStack {
                    Text("Removes this account from Finder. Files already on the server stay there.").font(.caption)
                    Button("Remove") { Task { await model.remove(account) } }
                    Button("Cancel") { confirmRemove = false }
                }
            }
        }
        .task {
            alternate = account.alternateURL?.absoluteString ?? ""
            libraries = await model.libraries(for: account, writableOnly: false)
        }
    }
}
