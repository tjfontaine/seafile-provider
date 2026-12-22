/// Client-side unlock sheet for an encrypted Seafile library.
/// Verifies the password locally against the library's `magic` and `random_key` (never sent to the server),
/// then saves the derived AES key and IV in the shared Keychain.
struct EncryptedLibraryUnlockView: View {
    let model: AppModel
    let account: AccountConfig
    let library: Library
    @Environment(\.dismiss) private var dismiss

    @State private var password = ""
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        StatusIconBadge(symbol: "lock.fill", tint: .quiet, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(library.name).font(.headline)
                            Text("Encrypted library").font(.caption).secondaryText()
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    SecureField("Library password", text: $password)
                        .submitLabel(.done)
                        .onSubmit { unlock() }
                        .disabled(busy)
                } header: {
                    Text("Password")
                } footer: {
                    Text("Your password is verified on this device and never sent to the server. Only the derived decryption key is saved in your Keychain.")
                        .font(.callout)
                        .secondaryText()
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Unlock Library")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Unlock") { unlock() }
                        .disabled(password.isEmpty || busy)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 420, minHeight: 250)
        #endif
    }

    private func unlock() {
        let pw = password
        guard !pw.isEmpty, !busy else { return }
        busy = true
        errorMessage = nil
        Task {
            do {
                try await model.unlockEncryptedLibrary(library, account: account, password: pw)
                dismiss()
            } catch SeafileCryptError.wrongPassword {
                errorMessage = "That password doesn't match this library."
            } catch let err as SeafileCryptError {
                switch err {
                case .unsupportedVersion(let v):
                    errorMessage = "Encryption version \(v) isn't supported yet."
                default:
                    errorMessage = "Couldn't unlock this library. Try again."
                }
            } catch {
                errorMessage = "Couldn't reach the server to verify the encryption key."
            }
            busy = false
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Unlock Encrypted Library") {
    EncryptedLibraryUnlockView(
        model: PreviewData.typical(),
        account: PreviewData.home,
        library: Library(id: RepoID("6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c")!, name: "Tax Records", type: "repo", permission: "rw", encrypted: true)
    )
}
#endif
