/// "Import into Seafile": the person picks a folder (open panel, Finder Services menu or drag onto the
/// menu), and a library folder to put it in. The folder is remembered with a security-scoped bookmark
/// so an interrupted import resumes after a restart.
struct ImportJob: Codable, Identifiable, Sendable, Equatable {
    var id = UUID().uuidString.lowercased()
    var accountID: String
    var repo: String
    var libraryName: String
    var destination: String
    var bookmark: Data
    var displayName: String
    var started = Date()
    var finished: Date?
    var filesDone = 0, filesTotal = 0, failed = 0
    var bytesDone: Int64 = 0, bytesTotal: Int64 = 0
    var lastError: String?
}

@MainActor @Observable
final class ImportController {
    var jobs: [ImportJob] = []
    private var running: [String: Task<Void, Never>] = [:]
    // The app's own container, not the shared one: the extension (or anything else writing the App Group)
    // cannot swap a job's destination under its bookmark (review finding 22).
    private let file = AppGroup.appPrivateDirectory.appendingPathComponent("imports.json")

    init() {
        let old = AppGroup.container.appendingPathComponent("imports.json")
        if !FileManager.default.fileExists(atPath: file.path), FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.moveItem(at: old, to: file)
            let shared = AppGroup.container
            for f in (try? FileManager.default.contentsOfDirectory(atPath: shared.path)) ?? [] where f.hasPrefix("import-") && f.hasSuffix(".json") {
                try? FileManager.default.moveItem(at: shared.appendingPathComponent(f), to: AppGroup.appPrivateDirectory.appendingPathComponent(f))
            }
        }
        if let d = try? Data(contentsOf: file), let j = try? JSONDecoder().decode([ImportJob].self, from: d) { jobs = j }
    }

    func save() { try? JSONEncoder().encode(jobs).write(to: file, options: .atomic) }

    /// Asks for a folder with the open panel.
    func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = "Import"
        p.message = "Choose a folder to copy into Seafile. Nothing on this Mac is changed or deleted."
        return p.runModal() == .OK ? p.url : nil
    }

    func start(folder: URL, account: AccountConfig, client: SeafileClient, library: Library, destination: String) throws {
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let job = ImportJob(accountID: account.id, repo: library.id.value, libraryName: library.name,
                            destination: destination, bookmark: bookmark, displayName: folder.lastPathComponent)
        jobs.append(job)
        save()
        run(job, client: client)
    }

    func resumeUnfinished(clientFor: (String) -> SeafileClient?) {
        for j in jobs where j.finished == nil && running[j.id] == nil {
            if let c = clientFor(j.accountID) { run(j, client: c) }
        }
    }

    func cancel(_ id: String) { running[id]?.cancel(); running[id] = nil }

    func remove(_ id: String) {
        cancel(id)
        jobs.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: manifest(id))
        save()
    }

    func manifest(_ id: String) -> URL { AppGroup.appPrivateDirectory.appendingPathComponent("import-\(AccountID.pathComponent(id)).json") }

    private func run(_ job: ImportJob, client: SeafileClient) {
        let manifest = manifest(job.id)
        running[job.id] = Task { [weak self] in
            var stale = false
            guard let folder = try? URL(resolvingBookmarkData: job.bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale),
                  let repo = RepoID(job.repo) else {
                self?.update(job.id) { $0.lastError = "The folder can't be found any more."; $0.finished = Date() }
                return
            }
            let ok = folder.startAccessingSecurityScopedResource()
            defer { if ok { folder.stopAccessingSecurityScopedResource() } }
            do {
                let plan = try ImportPlan.scan(folder)
                let dest = (job.destination == "/" ? "" : job.destination) + "/" + nfc(folder.lastPathComponent)
                let runner = ImportRunner(client: client, repo: repo, destination: dest, root: folder, manifest: manifest)
                let id = job.id
                let p = try await runner.run(plan) { p in
                    Task { @MainActor in
                        self?.update(id) { $0.filesDone = p.filesDone; $0.filesTotal = p.filesTotal; $0.bytesDone = p.bytesDone; $0.bytesTotal = p.bytesTotal; $0.failed = p.failed }
                    }
                }
                self?.update(job.id) { $0.filesDone = p.filesDone; $0.filesTotal = p.filesTotal; $0.failed = p.failed; $0.finished = Date() }
            } catch is CancellationError {
                return
            } catch {
                self?.update(job.id) { $0.lastError = Redact.error(error) }
            }
        }
    }

    private func update(_ id: String, _ f: (inout ImportJob) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        f(&jobs[i])
        save()
    }
}
