/// The app finishes large writes the extension answered early (UploadAgent; "Uploads run by the app" in
/// ARCHITECTURE.md). The system ends the File Provider extension a few seconds after each launch, a
/// registered background transfer or not (a trial Mac, macOS 27.4); the app runs for the whole session as
/// a login item, so it sends those uploads at the link's speed and the extension only finishes them.
///
/// Per signed-in account: an agent on the account's journal in the App Group container (the extension's
/// own state.db, opened by this process too: SQLite in WAL mode, a lease per write). `tick` every 2 s from
/// the app's refresher: heartbeat, start what is waiting (two at a time), and the menu's progress. A
/// landing signals the working set, so the extension reports the item uploaded.
@MainActor
@Observable
final class AppUploads {
    @ObservationIgnored private var agents: [String: UploadAgent] = [:]
    @ObservationIgnored private var configs: [String: AccountConfig] = [:]
    /// The menu's line per account ("Uploading 2 files, 1.4 GB left"), nil when nothing is waiting.
    private(set) var lines: [String: String] = [:]
    @ObservationIgnored let log = Logger(subsystem: AppGroup.bundlePrefix, category: "upload")
    /// Pause in the menu: every agent stops its runs and starts none (new agents start paused too).
    @ObservationIgnored private var paused = false

    func setPaused(_ on: Bool) async {
        paused = on
        for a in agents.values { await a.setPaused(on) }
    }

    /// Runs uploads for exactly these accounts (signed-in ones; called after every change to the list).
    func update(_ accounts: [AccountConfig], credentials: any CredentialStore) {
        let want = Set(accounts.map(\.id))
        for (id, a) in agents where !want.contains(id) { Task { await a.stop() }; agents[id] = nil; configs[id] = nil; lines[id] = nil }
        addMissing(accounts, credentials: credentials)
    }

    /// Starts agents for accounts that have none yet (the extension made the store since); every 2 s.
    func addMissing(_ accounts: [AccountConfig], credentials: any CredentialStore) {
        for a in accounts where agents[a.id] == nil {
            // the extension makes the store on its first start; until then there is nothing to upload
            let db = AppGroup.stateDirectory(a.id).appendingPathComponent("state.db")
            guard FileManager.default.fileExists(atPath: db.path) else { continue }
            guard let token = try? credentials.read(a.credentialKey) else { continue }
            let store: StateStore
            do { store = try StateStore(path: db.path) } catch {
                log.error("uploads: store not opened: \(Redact.code(error), privacy: .public)") // a newer build's store: left to it
                continue
            }
            let log = self.log
            let diagnostics = Diagnostics(sink: { e in
                if let p = e.publicText { log.notice("\(e.category, privacy: .public): \(p, privacy: .public)") }
                else { log.debug("\(e.category, privacy: .public): \(e.message, privacy: .private)") }
            })
            let client = a.makeClient(transport: URLSessionTransport(), token: token, credentials: credentials)
            let agent = UploadAgent(client: client, store: store, deviceName: a.deviceName, diagnostics: diagnostics)
            let account = a
            let paused = self.paused
            Task { await agent.setPaused(paused); await agent.setOnLanded { _ = await DomainController.signal(account) } }
            agents[a.id] = agent
            configs[a.id] = a
        }
    }

    /// One round for every account: heartbeat, new runs, the menu's progress.
    func tick() {
        for (id, agent) in agents {
            Task { [weak self] in
                await agent.tick()
                let line = await agent.progress().line
                guard let self else { return }
                // the menu's line, in the log too (Mac results for 3a1786e, item 5): counts and sizes only
                if self.lines[id] != line { self.log.notice("menu line: \(line ?? "nothing to upload", privacy: .public)") }
                self.lines[id] = line
            }
        }
    }

    /// The app is quitting: runs stop and their leases go, so the extension can take them over at once.
    /// Each extension that had a write here is woken (its working set signalled): the system starts it,
    /// and it finishes the write itself, the heartbeat being gone.
    func stopAll() async {
        for (id, a) in agents {
            let had = await !a.progress().files.isEmpty
            await a.stop()
            if had, let c = configs[id] { _ = await DomainController.signal(c) }
        }
    }
}
