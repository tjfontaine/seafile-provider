/// Everything one domain's extension instance keeps alive: the engine (built on first use), the change
/// watcher, the staging area, the status file and the app's command inbox.
actor ExtensionRuntime {
    // NSFileProviderDomain is not Sendable (Apple docs): keep its identity and make domain objects on demand.
    let domainID: NSFileProviderDomainIdentifier
    let displayName: String
    let accountID: String
    let staging: StagingArea
    let log = Logger(subsystem: AppGroup.bundlePrefix, category: "extension")

    private var engineTask: Task<SyncEngine, any Error>?
    private var watcher: ChangeWatcher?
    /// Bursts of writes and synced libraries become one working-set signal (review finding 45).
    nonisolated let workingSetSignal: SignalDebouncer
    private var background: [Task<Void, Never>] = []
    private var lastSync: Date?
    private var online = true
    /// serverUnreachable went to the system: it pauses the domain until told the error is resolved.
    private var unreachable = UnreachableLatch()
    private var pushConnected = false
    private var active = 0
    private var account: AccountConfig?
    /// Closed after a 401 the keychain could not fix; opened by a different token (finding 91).
    private var gate = AuthGate()
    /// Set once the engine is built: only a server's 401 closes the gate, not a missing account or token
    /// at start (the engine is then retried on the next request).
    private var engineReady = false
    /// Writes the status file half a second after a journal transition or the end of a request (finding 203).
    private var statusSoon: SignalDebouncer?
    /// The person's Pause in the app's menu (SyncPause), read at every request and every second.
    nonisolated let pause = SyncPause(directory: AppGroup.container)

    /// One runtime per domain in the process, shared by overlapping extension instances (finding 213).
    static let shared = SharedByKey<ExtensionRuntime>()
    /// The previous runtime's teardown for this domain, still running when this one was made: the engine
    /// is built only after it (one engine per state database).
    private let previousClose: Task<Void, Never>?

    init(domainID: NSFileProviderDomainIdentifier, displayName: String, previousClose: Task<Void, Never>? = nil) {
        self.previousClose = previousClose
        self.domainID = domainID
        self.displayName = displayName
        accountID = domainID.rawValue
        // the last sync survives a restart of the extension (finding 166: "Last synced" showed only for
        // accounts synced since launch)
        lastSync = LastSyncSeed.seed(status: AppGroup.status(domainID.rawValue).read()?.lastSync,
                                     stateFiles: LastSyncSeed.stateFiles(in: AppGroup.stateDirectory(domainID.rawValue)))
        staging = StagingArea(directory: AppGroup.stateDirectory(domainID.rawValue).appendingPathComponent("staging", isDirectory: true))
        workingSetSignal = SignalDebouncer { [domainID, displayName] in
            let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
            try? await m?.signalEnumerator(for: .workingSet)
            try? await m?.signalEnumerator(for: .trashContainer) // Finder's Trash window (finding 160)
        }
    }

    /// Tells the system the working set changed. Nonisolated: the manager is not Sendable and stays local.
    nonisolated func signalManager() async throws {
        let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
        try await m?.signalEnumerator(for: .workingSet)
        try? await m?.signalEnumerator(for: .trashContainer)
    }

    /// Tells the system the domain root's children changed (e.g. after creating a library at root).
    nonisolated func signalRootContainer() async {
        let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
        try? await m?.signalEnumerator(for: .rootContainer)
    }

    /// Tells the system an error it was given is resolved, so it retries what failed with it (Apple:
    /// signalErrorResolved). Logged publicly.
    nonisolated func signalResolved(_ error: NSError) async {
        let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
        do { try await m?.signalErrorResolved(error); AppGroup.log.notice("error resolved signalled: \(error.code, privacy: .public)") }
        catch { AppGroup.log.error("signalErrorResolved failed: \(Redact.code(error), privacy: .public)") }
    }

    /// Where fetched contents are written before the system takes them (same volume as the domain).
    nonisolated func temporaryDirectory() -> URL {
        let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
        return (try? m?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
    }

    /// The engine, built once. Fails with `.unauthorized` when the app hasn't signed in (or the token was removed).
    func engine() async throws -> SyncEngine {
        if let t = engineTask { return try await t.value }
        let t = Task { try await self.bootstrap() }
        engineTask = t
        do { return try await t.value } catch { engineTask = nil; throw error }
    }

    /// The engine for a system request: answers notAuthenticated while the gate is closed, so the system
    /// marks the domain as needing authentication (finding 91). Enumerations, fetches and writes go
    /// through here; the item lookups and the anchor do not.
    func ready() async throws -> SyncEngine {
        let engine = try await engine()
        try authCheck()
        await followPause(engine)
        return engine
    }

    /// The engine follows the flag file: Pause stops what runs (downloads at their next block, background
    /// uploads at once); Resume starts recovery and tells the system the serverUnreachable it was given
    /// while paused is resolved, so it asks again for what it holds. Logged publicly.
    func followPause(_ engine: SyncEngine) async {
        let on = pause.isPaused
        guard on != (await engine.isPaused) else { return }
        await engine.setPaused(on)
        log.notice("\(on ? "paused" : "resumed", privacy: .public) from the app's menu: domain \(self.accountID, privacy: .public)")
        if !on { await signalResolved(NSFileProviderError(.serverUnreachable) as NSError) }
        await writeStatus(engine)
    }

    /// Throws `SeafileError.unauthorized` while the keychain still holds the token that failed.
    func authCheck() throws {
        guard gate.signedOut else { return }
        do {
            if try gate.check(token: currentToken()) {
                log.info("signed in again: a new token is in the keychain")
                Task { await self.signalWorkingSet() }
            }
        } catch {
            writeSignedOut()
            throw error
        }
    }

    private func currentToken() -> String? {
        try? KeychainCredentialStore().read(account?.credentialKey ?? AccountConfig.credentialKey(id: accountID))
    }

    private func bootstrap() async throws -> SyncEngine {
        await previousClose?.value // the last instance's engine has shut down (finding 213)
        // sealed by the app only; before the app has made the seal this throws and the domain waits (finding 67)
        guard let account = try AppGroup.extensionAccounts.account(accountID) else { throw SeafileError.unauthorized }
        self.account = account
        let keychain = KeychainCredentialStore()
        guard try keychain.read(account.credentialKey) != nil else { throw SeafileError.unauthorized }
        let foreground = URLSessionTransport()
        let bulk = BackgroundTransport.shared(accountID: accountID)
        // a detached chunk's task is registered for its item, so the system knows a transfer is under way
        // ("Uploads that outlive the extension", ARCHITECTURE.md); a failure is logged and the chunk goes anyway
        bulk.attach(register: { [domainID, displayName, log] task, id in
            guard let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName)) else { return }
            do { try await m.register(task, forItemWithIdentifier: id.fileProviderIdentifier) }
            catch { log.notice("register transfer: \(Redact.code(error), privacy: .public)") }
        }, wake: { [domainID, displayName, log] in
            // a chained upload's last chunk landed (or the chain stopped): the system calls the extension
            // again, and its recovery commits from the server's offset (ChunkChain)
            let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
            do { try await m?.signalEnumerator(for: .workingSet); log.notice("chain: working set signalled") }
            catch { log.notice("chain: signal failed: \(Redact.code(error), privacy: .public)") }
        })
        let transport = RoutingTransport(primary: foreground, bulk: bulk)
        // the token is re-read from the keychain on a 401 (a new sign-in in the app takes effect without a
        // restart), and sync tokens are kept there across launches (review finding 28)
        let client = account.makeClient(transport: transport, credentials: keychain)
        let store: StateStore
        do { store = try StateStore(path: AppGroup.stateDirectory(accountID).appendingPathComponent("state.db").path) }
        catch let e as StateStore.OpenError {
            // a newer build's store this build would misread (rollback): refused untouched, and said in the menu
            log.error("state store refused: \(e.description, privacy: .public)")
            try? AppGroup.status(accountID).write(StatusSnapshot(accountID: accountID, state: .error,
                                                                 message: "Update Seafile to keep syncing (a newer version used this account)"))
            throw e
        }
        // the engine's events go to the unified log too (finding 204: the default Diagnostics had no sink).
        // Categories and levels are public; messages may hold names, so they stay private there, except
        // the ones the engine marks public (lifecycle lines with op ids only, finding 246c).
        let elog = Logger(subsystem: AppGroup.bundlePrefix, category: "engine")
        let diagnostics = Diagnostics(sink: { e in
            if let p = e.publicText {
                switch e.level {
                case .error: elog.error("\(e.category, privacy: .public): \(p, privacy: .public)")
                case .warning: elog.warning("\(e.category, privacy: .public): \(p, privacy: .public)")
                case .info: elog.notice("\(e.category, privacy: .public): \(p, privacy: .public)")
                case .debug: elog.debug("\(e.category, privacy: .public): \(p, privacy: .public)")
                }
                return
            }
            switch e.level {
            case .error: elog.error("\(e.category, privacy: .public): \(e.message, privacy: .private)")
            case .warning: elog.warning("\(e.category, privacy: .public): \(e.message, privacy: .private)")
            case .info: elog.notice("\(e.category, privacy: .public): \(e.message, privacy: .private)")
            case .debug: elog.debug("\(e.category, privacy: .public): \(e.message, privacy: .private)")
            }
        })
        let engine = try await SyncEngine(client: client, store: store, deviceName: account.deviceName, diagnostics: diagnostics)
        await engine.setChunkDirectory(ChunkFiles.directory(root: AppGroup.container, accountID: accountID))
        await engine.setHiddenLibraries(Set(account.hiddenLibraries.compactMap(RepoID.init)))
        await engine.setWritableShared(Set(account.writableSharedLibraries.compactMap(RepoID.init))) // P0
        await engine.setPackageRule { FileProviderItem.isPackageName($0) } // UTType, as the items' type (257)
        await engine.setPaused(pause.isPaused) // before recovery: a paused account sends nothing at start
        // the status file follows the journal, not only the 15 s loop: the extension exits a few seconds
        // after its last request, and the app showed "Syncing" for over an hour (finding 203)
        let statusSoon = SignalDebouncer(delay: .milliseconds(500)) { [weak self] in await self?.writeStatus(engine) }
        self.statusSoon = statusSoon
        await engine.setOnJournalChange { statusSoon.poke() }
        // interrupted writes finish in the background: the first request of a launch is not held behind
        // them (review finding 27)
        await engine.startRecovery()
        do {
            try await staging.removeOrphans { [store] in
                Set(try await store.journal(states: [.pending, .sent, .failed]).compactMap(\.stagedFile))
            }
        } catch {
            log.error("Skipping staging cleanup: journal unavailable")
        }
        // Try Again on a stuck folder's row (268): the system re-offers what is on disk below its parent
        await engine.setReimportBelow { [domainID, displayName] id in
            let m = NSFileProviderManager(for: NSFileProviderDomain(identifier: domainID, displayName: displayName))
            guard let m else { throw EngineError.notAllowed("no manager for the domain") }
            try await m.reimportItems(below: id.fileProviderIdentifier)
            AppGroup.log.notice("re-import below \(id.raw, privacy: .public) requested")
        }
        startBackground(engine, client)
        engineReady = true
        // Immediately reconcile any stale status file left by a previous/killed extension process.
        await writeStatus(engine)
        log.info("engine ready for domain \(self.accountID, privacy: .public)")
        return engine
    }

    private func startBackground(_ engine: SyncEngine, _ client: SeafileClient) {
        let w = ChangeWatcher(client: client, websockets: URLSessionWebSocketFactory(), pollInterval: .seconds(30))
        watcher = w
        background.append(Task { [weak self] in
            // what changed while no extension ran: the list and every opened library (finding 72)
            // a check that reached the server counts as a sync, also when nothing had changed (finding 173)
            do { if try await engine.catchUp(minInterval: .zero) > 0 { self?.signalWorkingSetSoon() }; await self?.noteSynced() }
            catch { await self?.noteError(error) }
            await w.setRepos(await engine.watchedLibraries())
            // the poll wait, publicly, each time it changes (finding 254)
            if let logger = self?.log { await w.setPollLog { line in logger.notice("\(line, privacy: .public)") } }
            for await event in await w.start() {
                guard let self else { return }
                switch event {
                case .changed(let repo):
                    // only libraries the system opened are kept in sync (review findings 38, 45)
                    do { if try await engine.syncIfOpened(repo) > 0 { self.signalWorkingSetSoon() }; await self.noteSynced() }
                    catch { await self.noteError(error) }
                case .modeChanged(let m):
                    await self.setPush(m == .push)
                }
            }
        })
        // Pause and Resume within a second of the person's click (SyncPause)
        background.append(Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.followPause(engine)
                try? await Task.sleep(for: .seconds(1))
            }
        })
        // the app's commands and the status file every 15 s; the library list every 5 minutes (one
        // request; review finding 45)
        background.append(Task { [weak self] in
            var lastRefresh = ContinuousClock.now
            while !Task.isCancelled {
                guard let self else { return }
                await self.drainInbox(engine)
                if ContinuousClock.now - lastRefresh >= Self.libraryRefresh {
                    lastRefresh = .now
                    do {
                        if try await engine.refreshLibraries() {
                            await w.setRepos(await engine.watchedLibraries())
                            self.signalWorkingSetSoon()
                        }
                        // the list carries every library's head: up to date is a sync too (finding 173)
                        await self.noteSynced()
                    } catch { await self.noteError(error) }
                }
                // a library opened since (its first sync gave it an anchor) is watched from now on (207)
                await w.setRepos(await engine.watchedLibraries())
                // space again after a quota refusal: the system waits to be told before it retries (247)
                if await engine.quotaRecovered() { await self.signalResolved(NSFileProviderError(.insufficientQuota) as NSError) }
                await self.writeStatus(engine)
                try? await Task.sleep(for: .seconds(15))
            }
        })
    }

    func drainInbox(_ engine: SyncEngine) async {
        let commands = AppGroup.extensionInbox(accountID).drain()
        guard !commands.isEmpty else { return }
        // signed out in the app (finding 231): stop now, the engine's token in memory included; a later
        // sign-in (a new token in the keychain) opens the gate and the next request builds a new engine
        if let out = commands.lastIndex(of: .signedOut), commands.lastIndex(of: .signedIn).map({ $0 < out }) ?? true {
            gate.failed(token: nil)
            writeSignedOut()
            log.notice("signed out in the app: engine and watcher stopped for domain \(self.accountID, privacy: .public)")
            await invalidate()
            return
        }
        if commands.contains(.signedIn) { gate.succeeded() } // signed in again in the app (finding 91)
        // what needs no server goes first, and the app sees it at once (finding 162a)
        let (local, network) = AppCommand.ordered(commands)
        if !local.isEmpty {
            if await engine.apply(local) { await signalWorkingSet() }
            await writeStatus(engine)
        }
        if !network.isEmpty {
            if await engine.apply(network) { await signalWorkingSet() }
            await writeStatus(engine)
        }
    }

    static let libraryRefresh: Duration = .seconds(300)
    /// How long a change enumeration waits for the catch-up; the rest finishes behind it and signals again.
    static let catchUpWait: Duration = .seconds(8)

    /// Catch up with the server before answering a change enumeration, waiting at most `catchUpWait`.
    func catchUp(_ engine: SyncEngine) async {
        // Pick up any manual commands (e.g. Sync Now) immediately instead of waiting for the 15 s loop.
        Task { await self.drainInbox(engine) }
        let work = Task { () -> Int in
            do { let n = try await engine.catchUp(); self.noteSynced(); return n } catch { self.noteError(error); return 0 }
        }
        // really at most catchUpWait: a task group waited for the whole catch-up (finding 208)
        if await waitAtMost(Self.catchUpWait, for: work) == nil {
            Task { if await work.value > 0 { self.signalWorkingSetSoon() } }
        }
    }

    /// Coalesced: many calls within half a second signal the system once.
    nonisolated func signalWorkingSetSoon() { workingSetSignal.poke() }

    func signalWorkingSet() async {
        do { try await signalManager() } catch { log.error("signal failed: \(Redact.code(error), privacy: .public) \(Redact.error(error), privacy: .private)") }
    }

    func setPush(_ on: Bool) { pushConnected = on }
    /// A check that reached the server and brought us up to date, whether or not anything changed: what
    /// "Last synced" shows (finding 173: accounts with nothing to transfer never showed it).
    func noteSynced() {
        lastSync = Date(); online = true; gate.succeeded()
        // the system paused this domain's uploads and fetches when it got serverUnreachable: tell it the
        // server is back, or a copy into the folder waits with no end (a trial Mac, 2026-12-20)
        if unreachable.serverAnswered() { Task { await self.signalResolved(NSFileProviderError(.serverUnreachable) as NSError) } }
        // the server answered: a poll backed off while it was down runs now (finding 266)
        if let w = watcher { Task { await w.serverAnswered() } }
    }
    func noteError(_ e: any Error) {
        let kind = ProviderErrors.classify(e)
        switch kind {
        case .serverUnreachable: online = false; unreachable.reportedUnreachable()
        case .paused: break // a per-item retry (cannotSynchronize), not a domain-wide hold (081c225)
        case .notAuthenticated:
            // the keychain had no better token either (finding 28): signed out until it does (finding 91)
            if engineReady { gate.failed(token: currentToken()) }
            writeSignedOut()
        default: break
        }
        // the domain, code and case names are public; messages (URLs, names) stay private (finding 74).
        // Paused kinds carry no message of their own: public in full (41b9352 showed "<private>")
        if kind == .paused || kind == .pausedFetch {
            log.notice("\(kind.name, privacy: .public) \(Redact.code(e), privacy: .public): \(Redact.error(e), privacy: .public)")
            return
        }
        log.error("\(kind.name, privacy: .public) \(Redact.code(e), privacy: .public): \(Redact.error(e), privacy: .private)")
    }

    /// Wraps one system request: counts it as active for the status line and records reachability.
    func track<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        active += 1
        // the status file also at the end of each request (finding 203), not only on the 15 s loop
        defer { active -= 1; statusSoon?.poke() }
        do { let v = try await body(); online = true; gate.succeeded(); return v }
        catch { noteError(error); throw error }
    }

    func writeStatus(_ engine: SyncEngine) async {
        var path: PathReport?
        if let account, let host = await engine.client.endpoints.current?.host, let primary = account.primaryURL.host {
            let route = PathReport.classify(endpointHost: host, primaryHost: primary, alternateHost: account.alternateURL?.host, address: nil, interface: nil)
            path = PathReport(endpoint: host, route: route, resolvedAddress: nil, interface: nil,
                              probeMillis: Dictionary(uniqueKeysWithValues: await engine.client.endpoints.lastProbe.compactMap { k, v in v.map { (k.host ?? "?", $0) } }),
                              checked: Date())
        }
        let s = await engine.statusSnapshot(accountID: accountID, online: online, pushConnected: pushConnected, path: path, lastSync: lastSync, active: active,
                                                signedOut: gate.signedOut, pid: ProcessInfo.processInfo.processIdentifier)
        try? AppGroup.status(accountID).write(s)
    }

    func writeSignedOut() {
        try? AppGroup.status(accountID).write(StatusSnapshot(accountID: accountID, state: .signedOut, needsALook: [NeedsALookItem.signIn()]))
    }

    /// Nothing outlives the extension instance (review finding 37): background loops, the watcher, the
    /// engine's recovery and syncs, and an engine still being built.
    /// Detached upload chunks are the exception: their transfers are left running for the next launch
    /// (BackgroundTransport.detach), while their calls end here like everything else.
    func invalidate() async {
        BackgroundTransport.shared(accountID: accountID).detach()
        for t in background { t.cancel() }
        background.removeAll()
        await watcher?.stop()
        if let t = engineTask {
            t.cancel()
            if let engine = try? await t.value { await engine.setOnJournalChange(nil); await engine.shutdown() } // no cycle left
            statusSoon = nil
        }
        engineTask = nil
    }
}
