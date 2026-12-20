/// "Import into Seafile": the person picks a folder (open panel, Finder Services menu or drag onto the
/// menu), and a library folder to put it in. The folder is remembered with a security-scoped bookmark
/// so an interrupted import resumes after a restart. Job state is SeafileCore's `ImportJob`.

@MainActor @Observable
final class ImportController {
    var jobs: [ImportJob] = []
    private var running: [String: Task<Void, Never>] = [:]
    /// A job finished, stopped or was cancelled (for its notification, finding 109).
    @ObservationIgnored var onEnd: ((ImportJob) -> Void)?
    @ObservationIgnored private var clients: [String: SeafileClient] = [:]
    // The app's own container, not the shared one: the extension (or anything else writing the App Group)
    // cannot swap a job's destination under its bookmark (review finding 22).
    private let file: URL

    init() {
        file = AppGroup.appPrivateDirectory.appendingPathComponent("imports.json")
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

    #if DEBUG
    /// Previews: these jobs, saved to a temporary file that nothing else reads.
    init(preview jobs: [ImportJob]) {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("seafile-preview-imports.json")
        self.jobs = jobs
    }
    #endif

    func save() { try? JSONEncoder().encode(jobs).write(to: file, options: .atomic) }

    /// Progress ticks write the file at most once a second; state changes at once (finding 69).
    private var throttle = SaveThrottle()

    private func saveSoon(stateChanged: Bool) {
        switch throttle.decide(stateChanged: stateChanged) {
        case .now: save()
        case .alreadyScheduled: break
        case .later(let d):
            Task { [weak self] in
                try? await Task.sleep(for: d)
                guard let self else { return }
                self.throttle.flushed()
                self.save()
            }
        }
    }

    /// Asks for a folder with the open panel.
    func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = "Import"
        p.message = "Choose a folder to copy into Seafile. Nothing on this Mac is changed or deleted."
        // the open panel is not a window of our scenes (finding 183), and while it is modal the main queue
        // doesn't run (finding 185: the 183 checks never fired). Timers in the modal-panel run-loop mode
        // ("the mode set when waiting for input from a modal panel, such as a save or open panel") do: once
        // the panel is up, activate and make it key.
        for wait in ImportPanelKey.checksMS {
            let t = Timer(timeInterval: Double(wait) / 1000, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard p.isVisible, !(p.isKeyWindow && NSApplication.shared.isActive) else { return }
                    NSApplication.shared.activate()
                    p.makeKeyAndOrderFront(nil)
                    AppModel.log.notice("import panel: made key=\(p.isKeyWindow) active=\(NSApplication.shared.isActive) after \(wait) ms")
                }
            }
            for mode in ImportPanelKey.modes { RunLoop.main.add(t, forMode: mode) }
        }
        return p.runModal() == .OK ? p.url : nil
    }

    func start(folder: URL, account: AccountConfig, client: SeafileClient, library: Library, destination: String) throws {
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let job = ImportJob(accountID: account.id, repo: library.id.value, libraryName: library.name,
                            destination: destination, bookmark: bookmark, displayName: folder.lastPathComponent)
        jobs.append(job)
        save()
        clients[job.id] = client
        run(job, client: client)
    }

    func resumeUnfinished(clientFor: (String) -> SeafileClient?) {
        for j in jobs where j.needsResume && running[j.id] == nil {
            if let c = clientFor(j.accountID) { clients[j.id] = c; run(j, client: c) }
        }
    }

    /// Stops a job for good: it is marked cancelled, so the next launch does not restart it (finding 36).
    func cancel(_ id: String) {
        running[id]?.cancel(); running[id] = nil
        update(id) { $0.cancel() }
    }

    /// Try Again on a stopped import (finding 125): files already done are skipped (the manifest).
    func retry(_ id: String, clientFor: (String) -> SeafileClient?) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].outcome == .failed,
              let c = clients[id] ?? clientFor(jobs[i].accountID) else { return }
        jobs[i].restart()
        save()
        clients[id] = c
        run(jobs[i], client: c)
    }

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
                self?.finish(job.id) { $0.fail(ImportText.folderGone) }
                return
            }
            let ok = folder.startAccessingSecurityScopedResource()
            defer { if ok { folder.stopAccessingSecurityScopedResource() } }
            do {
                let plan = try await ImportPlan.scanInBackground(folder) // off the main actor (finding 36)
                let dest = (job.destination == "/" ? "" : job.destination) + "/" + nfc(folder.lastPathComponent)
                let runner = ImportRunner(client: client, repo: repo, destination: dest, root: folder, manifest: manifest)
                let id = job.id
                let p = try await runner.run(plan) { p in
                    Task { @MainActor in
                        self?.update(id) { $0.record(p) }
                    }
                }
                // what was left out, publicly by kind (finding 255): the names stay private
                if let s = ImportJob.summary(p.skippedLocal) { AppModel.log.notice("import finished: \(s, privacy: .public)") }
                self?.finish(job.id) { $0.complete(p) }
            } catch is CancellationError {
                self?.finish(job.id) { $0.cancel() }
            } catch {
                // failed: shown as such, no longer "in progress", not restarted at launch (finding 50)
                AppModel.log.error("import failed: \(Redact.code(error), privacy: .public)")
                self?.finish(job.id) { $0.fail(ImportText.reason(error)) }
            }
        }
    }

    private func finish(_ id: String, _ f: (inout ImportJob) -> Void) {
        running[id] = nil
        update(id, f)
        if let j = jobs.first(where: { $0.id == id }) { onEnd?(j) }
    }

    private func update(_ id: String, _ f: (inout ImportJob) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let before = (jobs[i].outcome, jobs[i].isRunning)
        f(&jobs[i])
        saveSoon(stateChanged: before.0 != jobs[i].outcome || before.1 != jobs[i].isRunning)
    }
}

/// When and in which run-loop modes the open panel is made key (findings 183, 185).
enum ImportPanelKey {
    static let checksMS = [50, 300]
    static let modes: [RunLoop.Mode] = [.modalPanel, .common]
}

