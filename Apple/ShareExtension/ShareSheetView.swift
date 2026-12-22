import FileProvider
import Foundation
import OSLog
import ProviderShared
import SeafileCore
import SwiftUI

struct StagedShareItem: Identifiable, Sendable {
    let id: String
    let name: String
    let url: URL
    let size: Int64
}

@MainActor @Observable
final class ShareModel {
    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "share")
    private let credentials = KeychainCredentialStore()

    var items: [StagedShareItem] = []
    var staging = true
    var accounts: [AccountConfig] = []
    var selectedAccountID: String?
    var libraries: [Library] = []
    var loadingLibraries = false
    var errorMessage: String?

    var uploading = false
    var uploadedCount = 0
    var currentFileName: String?

    var selectedAccount: AccountConfig? {
        accounts.first { $0.id == selectedAccountID }
    }

    var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }

    func setStagedItems(_ staged: [StagedShareItem]) {
        items = staged
        staging = false
    }

    func loadAccounts() async {
        let all = (try? AppGroup.accounts.loadIfPresent()) ?? []
        accounts = all.filter { (try? credentials.read($0.credentialKey)) != nil }
        selectedAccountID = accounts.first?.id
        await loadLibraries()
    }

    func selectAccount(_ id: String) async {
        guard selectedAccountID != id else { return }
        selectedAccountID = id
        await loadLibraries()
    }

    func makeClient(for account: AccountConfig) -> SeafileClient? {
        guard let token = try? credentials.read(account.credentialKey) else { return nil }
        return account.makeClient(transport: URLSessionTransport(), token: token, credentials: credentials)
    }

    func loadLibraries() async {
        guard let account = selectedAccount, let client = makeClient(for: account) else {
            libraries = []
            return
        }
        loadingLibraries = true
        errorMessage = nil
        defer { loadingLibraries = false }
        do {
            let list = try await client.libraries()
            libraries = list
                .filter { !$0.encrypted && !$0.isReadOnly }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            Self.log.error("share: libraries failed: \(Redact.code(error), privacy: .public)")
            errorMessage = "Couldn't load libraries. Check your connection and try again."
            libraries = []
        }
    }

    func uploadAll(to library: Library, directory: String) async -> Bool {
        guard let account = selectedAccount, let client = makeClient(for: account) else {
            errorMessage = "Sign in to Seafile first."
            return false
        }
        uploading = true
        uploadedCount = 0
        errorMessage = nil
        defer {
            uploading = false
            currentFileName = nil
        }

        for item in items {
            currentFileName = item.name
            do {
                let source = try FileSource(url: item.url)
                let savedName = try await uploadWithUniqueName(client: client, repo: library.id, dir: directory, name: item.name, source: source)
                Self.log.info("share: uploaded \(savedName.count, privacy: .public)-char file to \(library.id.value, privacy: .public)")
                uploadedCount += 1
            } catch {
                Self.log.error("share: upload failed: \(Redact.code(error), privacy: .public)")
                errorMessage = "Couldn't upload “\(item.name)”. Try again."
                return false
            }
        }

        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(account.id), displayName: account.displayName)
        if let manager = NSFileProviderManager(for: domain) {
            try? await manager.signalEnumerator(for: .workingSet)
        }
        return true
    }

    private func uploadWithUniqueName(
        client: SeafileClient,
        repo: RepoID,
        dir: String,
        name: String,
        source: FileSource
    ) async throws -> String {
        let existing = Set((try? await client.listDirectory(repo, path: dir).map(\.name)) ?? [])
        var candidate = name
        var attempt = 2
        let url = URL(fileURLWithPath: name)
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        while existing.contains(candidate) {
            candidate = ext.isEmpty ? "\(stem) (\(attempt))" : "\(stem) (\(attempt)).\(ext)"
            attempt += 1
        }
        while attempt < 100 {
            do {
                _ = try await client.upload(repo, parentDir: dir, name: candidate, source: source, precondition: .mustNotExist)
                return candidate
            } catch SeafileError.conflict {
                candidate = ext.isEmpty ? "\(stem) (\(attempt))" : "\(stem) (\(attempt)).\(ext)"
                attempt += 1
            }
        }
        _ = try await client.upload(repo, parentDir: dir, name: candidate, source: source, precondition: .mustNotExist)
        return candidate
    }
}

struct ShareSheetView: View {
    @Bindable var model: ShareModel
    let finish: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.staging {
                    ProgressView("Preparing files…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.items.isEmpty {
                    ContentUnavailableView("Nothing to Save", systemImage: "doc.questionmark",
                                           description: Text("Seafile couldn't read the shared items."))
                } else if model.accounts.isEmpty {
                    ContentUnavailableView("Sign in to Seafile", systemImage: "person.crop.circle.badge.exclamationmark",
                                           description: Text("Open Seafile and sign in to save items to your libraries."))
                } else {
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Wording.count(model.items.count, "item"))
                                    .font(.headline)
                                Text(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if model.items.count <= 3 {
                                ForEach(model.items) { item in
                                    Text(item.name).font(.callout).lineLimit(1)
                                }
                            }
                        } header: {
                            Text("Ready to Save")
                        }

                        if model.accounts.count > 1 {
                            Section("Account") {
                                Picker("Account", selection: Binding(
                                    get: { model.selectedAccountID ?? "" },
                                    set: { id in Task { await model.selectAccount(id) } }
                                )) {
                                    ForEach(model.accounts) { account in
                                        Text(account.displayName).tag(account.id)
                                    }
                                }
                            }
                        }

                        if let err = model.errorMessage {
                            Section {
                                Label(err, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.callout)
                            }
                        }

                        Section("Choose Library") {
                            if model.loadingLibraries {
                                HStack(spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading libraries…").foregroundStyle(.secondary)
                                }
                            } else if model.libraries.isEmpty {
                                Text("No writable libraries available.")
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(model.libraries, id: \.id.value) { library in
                                    NavigationLink {
                                        ShareFolderPickerView(model: model, library: library, path: "/", finish: finish)
                                    } label: {
                                        Label(library.name, systemImage: StatusPresentation.librarySymbol(library))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Save to Seafile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.accounts.isEmpty ? "Close" : "Cancel", action: cancel)
                        .disabled(model.uploading)
                }
            }
        }
    }
}

private struct ShareFolderPickerView: View {
    @Bindable var model: ShareModel
    let library: Library
    let path: String
    let finish: () -> Void

    @State private var folders: [Dirent] = []
    @State private var loading = true
    @State private var loadError: String?
    @State private var showingNewFolder = false
    @State private var newFolderName = ""

    private var title: String {
        path == "/" ? library.name : (path as NSString).lastPathComponent
    }

    var body: some View {
        List {
            if let err = model.errorMessage ?? loadError {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            }
            if model.uploading {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Uploading \(model.uploadedCount + 1) of \(model.items.count)…")
                                .font(.callout.weight(.medium))
                            if let name = model.currentFileName {
                                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            Section("Folders") {
                if loading {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Loading folders…").foregroundStyle(.secondary)
                    }
                } else if folders.isEmpty {
                    Text("No subfolders here.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(folders, id: \.name) { folder in
                        let nextPath = (path == "/" ? "" : path) + "/" + folder.name
                        NavigationLink {
                            ShareFolderPickerView(model: model, library: library, path: nextPath, finish: finish)
                        } label: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    newFolderName = ""
                    showingNewFolder = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("New Folder")
                .disabled(model.uploading)

                Button("Save") {
                    Task {
                        if await model.uploadAll(to: library, directory: path) {
                            finish()
                        }
                    }
                }
                .fontWeight(.semibold)
                .disabled(model.uploading)
            }
        }
        .alert("New Folder", isPresented: $showingNewFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                Task { await createFolder() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: path) {
            await loadFolders()
        }
    }

    private func loadFolders() async {
        guard let account = model.selectedAccount, let client = model.makeClient(for: account) else {
            loading = false
            return
        }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let entries = try await client.listDirectory(library.id, path: path)
            folders = entries
                .filter(\.isDirectory)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            loadError = "Couldn't load folders."
        }
    }

    private func createFolder() async {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"),
              let account = model.selectedAccount, let client = model.makeClient(for: account) else { return }
        let target = (path == "/" ? "" : path) + "/" + trimmed
        do {
            try await client.makeDirectory(library.id, path: target)
            await loadFolders()
        } catch {
            loadError = "Couldn't create “\(trimmed)”."
        }
    }
}
