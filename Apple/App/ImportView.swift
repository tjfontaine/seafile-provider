/// Picks where an import goes: account, library, and a folder chosen from a pop-up (finding 127).
struct ImportView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var accountID: String?
    @State private var libraries: [Library] = []
    @State private var libraryID: String?
    @State private var folders: [String] = []
    /// "/" is the library's top level.
    @State private var destination = "/"

    var body: some View {
        Form {
            Section {
                Text(ImportText.explanation(folder: model.pendingImportFolder?.lastPathComponent ?? "the folder"))
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Account", selection: $accountID) {
                    ForEach(model.accounts) { a in Text(a.displayName).tag(Optional(a.id)) }
                }
                .accessibilityIdentifier(A11yID.Import.account)
                Picker("Library", selection: $libraryID) {
                    ForEach(libraries, id: \.id.value) { l in Text(l.name).tag(Optional(l.id.value)) }
                }
                .accessibilityIdentifier(A11yID.Import.library)
                Picker("Put it in", selection: $destination) {
                    Text(ImportText.topLevel).tag("/")
                    ForEach(folders, id: \.self) { f in Text(f).tag("/" + f) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier(A11yID.Import.destination)
            } footer: {
                // Finder's Services menu is hard to find (finding 128)
                Text(ImportText.tip).font(.callout).secondaryText().fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Import.tip)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.pendingImportFolder = nil; dismissWindow(id: WindowID.importFolder) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(A11yID.Import.cancel)
                Button("Import") {
                    if let a = model.accounts.first(where: { $0.id == accountID }), let l = libraries.first(where: { $0.id.value == libraryID }) {
                        model.startImport(account: a, library: l, destination: destination)
                    }
                    dismissWindow(id: WindowID.importFolder)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(accountID == nil || libraryID == nil || model.pendingImportFolder == nil)
                .accessibilityIdentifier(A11yID.Import.start)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, idealWidth: 480) // finding 136
        .task(id: accountID) {
            if accountID == nil { accountID = model.accounts.first?.id }
            if let a = model.accounts.first(where: { $0.id == accountID }) {
                libraries = await model.libraries(for: a)
                libraryID = libraries.first?.id.value
            }
        }
        .task(id: libraryID) {
            destination = "/"
            folders = []
            if let a = model.accounts.first(where: { $0.id == accountID }), let l = libraries.first(where: { $0.id.value == libraryID }) {
                folders = await model.topFolders(l, account: a)
            }
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Import") {
    let model = PreviewData.typical()
    model.pendingImportFolder = URL(fileURLWithPath: "/Users/pat/Pictures/Camera Roll 2026", isDirectory: true)
    return ImportView(model: model)
}
#endif
