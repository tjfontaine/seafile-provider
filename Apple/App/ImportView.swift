/// Picks where an import goes: account, library, folder inside it.
struct ImportView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var accountID: String?
    @State private var libraries: [Library] = []
    @State private var libraryID: String?
    @State private var destination = "/"

    var body: some View {
        Form {
            Text("Copy “\(model.pendingImportFolder?.lastPathComponent ?? "folder")” into Seafile. Files on this Mac are not changed. Files already in the library with the same content are skipped; a different file with the same name is kept alongside, never overwritten.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Account", selection: $accountID) {
                ForEach(model.accounts) { a in Text(a.displayName).tag(Optional(a.id)) }
            }
            .accessibilityIdentifier(A11yID.Import.account)
            Picker("Library", selection: $libraryID) {
                ForEach(libraries, id: \.id.value) { l in Text(l.name).tag(Optional(l.id.value)) }
            }
            .accessibilityIdentifier(A11yID.Import.library)
            TextField("Folder in the library", text: $destination)
                .accessibilityIdentifier(A11yID.Import.destination)
            HStack {
                Spacer()
                Button("Cancel") { model.pendingImportFolder = nil; dismissWindow(id: WindowID.importFolder) }
                    .accessibilityIdentifier(A11yID.Import.cancel)
                Button("Import") {
                    if let a = model.accounts.first(where: { $0.id == accountID }), let l = libraries.first(where: { $0.id.value == libraryID }) {
                        model.startImport(account: a, library: l, destination: destination.isEmpty ? "/" : destination)
                    }
                    dismissWindow(id: WindowID.importFolder)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(accountID == nil || libraryID == nil || model.pendingImportFolder == nil)
                .accessibilityIdentifier(A11yID.Import.start)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding()
        .task(id: accountID) {
            if accountID == nil { accountID = model.accounts.first?.id }
            if let a = model.accounts.first(where: { $0.id == accountID }) {
                libraries = await model.libraries(for: a)
                libraryID = libraries.first?.id.value
            }
        }
    }
}
