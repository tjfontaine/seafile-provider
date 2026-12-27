import Synchronization
/// File Provider domains: one per account. Adding the domain makes Finder show "Seafile - <name>" under
/// Locations; removing it removes the local replica (files not yet uploaded are kept by the system).
enum DomainController {
    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "domain")
    /// Whether a failed domain list was logged already: once per launch, not at every look (finding 246b).
    static let listFailureLogged = Mutex(false)

    /// The registered domains, or nil when the system can't list them. That is logged once, publicly, with
    /// the error's code: a stale registration (an old build's DerivedData) broke the list on a Mac with
    /// FP -2001/-2014, and reconcile and upgrade then stopped without a word while the menu said Up to date
    /// (finding 246b).
    static func registered(_ step: String) async -> [NSFileProviderDomain]? {
        do { return try await NSFileProviderManager.domains() } catch {
            if listFailureLogged.withLock({ let first = !$0; $0 = true; return first }) {
                log.error("domains could not be listed (\(step, privacy: .public)): \(Redact.code(error), privacy: .public)")
            }
            return nil
        }
    }

    static func add(_ account: AccountConfig) async throws {
        let d = account.domain
        configure(d)
        try await NSFileProviderManager.add(d)
        // made with the current properties: nothing to upgrade at the next launch (finding 82)
        UserDefaults.standard.set(DomainFormat.current, forKey: DomainFormat.key(account.id))
        RootCapabilityMigration(account.id).completed(.signal) // new domains already have current capabilities
    }

    /// `NSFileProviderDomain.supportsStringSearchRequest` (macOS 26): lets Finder and
    /// Spotlight search the server through the extension's NSFileProviderSearching conformance.
    static func configure(_ d: NSFileProviderDomain) {
        #if os(macOS) || os(Linux)
        d.supportsStringSearchRequest = true
        #endif
        // no trash syncing: deletes go to the library's own trash on the server (finding 75)
        d.supportsSyncingTrash = ProviderContainers.syncsTrash
    }

    /// Whether the account's domain is registered, and whether the person turned it on in System Settings
    /// (a new domain starts off; every call then fails with domainDisabled, finding 73). nil: unknown.
    static func state(_ account: AccountConfig) async -> (registered: Bool?, enabled: Bool?) {
        guard let all = try? await NSFileProviderManager.domains() else { return (nil, nil) }
        guard let d = all.first(where: { $0.identifier.rawValue == account.id }) else { return (false, nil) }
        return (true, d.userEnabled)
    }

    /// Signing out: on macOS edits not yet uploaded are kept by the system (it returns where it put them).
    /// On iOS only `.removeAll` is available.
    @discardableResult
    static func remove(_ account: AccountConfig) async throws -> URL? {
        #if os(macOS) || os(Linux)
        return try await NSFileProviderManager.remove(account.domain, mode: .preserveDirtyUserData)
        #elseif os(iOS)
        try await NSFileProviderManager.remove(account.domain, mode: .removeAll)
        return nil
        #endif
    }

    /// Makes sure every account has its domain (after an update or a reset). A domain is removed only
    /// when its account is positively gone (DomainReconcile), and then with its unsynced edits kept.
    /// `accounts` is nil when the accounts file could not be read: then nothing is removed.
    /// Returns the problem to show when the domains could not be listed (finding 246b); nil otherwise.
    @discardableResult
    static func reconcile(_ accounts: [AccountConfig]?) async -> AppProblem? {
        guard let have = await registered("reconcile") else { return .domainsUnlisted }
        // the app's name follows the registered domain's (finding 99): Finder's name and folder are the truth
        for a in DomainNaming.followRegistered(accounts ?? [], registered: Dictionary(have.map { ($0.identifier.rawValue, $0.displayName) }, uniquingKeysWith: { a, _ in a })) {
            do { try AppGroup.accounts.upsert(a); log.info("reconcile: account name follows its domain") }
            catch { log.error("reconcile: name not saved: \(Redact.code(error), privacy: .public)") }
        }
        let plan = DomainReconcile.plan(registered: Set(have.map(\.identifier.rawValue)), accounts: accounts)
        for a in accounts ?? [] where plan.add.contains(a.id) { try? await add(a) }
        for d in have where plan.remove.contains(d.identifier.rawValue) {
            #if os(macOS) || os(Linux)
            _ = try? await NSFileProviderManager.remove(d, mode: .preserveDirtyUserData)
            #elseif os(iOS)
            _ = try? await NSFileProviderManager.remove(d, mode: .removeAll)
            #endif
        }
        return nil
    }

    /// Brings domains made by an older build up to date, once per format (finding 82; DomainFormat in
    /// Core decides). The gentlest step first: `add` again with the current properties (the domain stays
    /// on and keeps its files), then `reimportItems(below: .rootContainer)`, which re-matches every item
    /// (createItem with mayAlreadyExist: same content or a name with no local content is the existing
    /// item) and so clears what an older build left half-fetched (finding 78's photo.png). Apple does not
    /// say whether `add` changes the properties of a domain that exists; if the registered domain still
    /// reports trash syncing at the next launch, it is removed (edits not yet uploaded kept) and added
    /// again, once, and the person is asked to turn it back on (Setup notices, finding 73).
    /// VERIFY-ON-MAC (handoff VERIFY 38).
    /// Returns what the menu should show: folders the system kept during a re-registration (finding 184).
    @discardableResult
    static func upgrade(_ accounts: [AccountConfig]?) async -> [AppProblem] {
        var shown: [AppProblem] = []
        guard let accounts else { return shown }
        guard let have = await registered("upgrade") else { return [.domainsUnlisted] }
        let defaults = UserDefaults.standard
        for a in accounts {
            let key = DomainFormat.key(a.id), resetKey = DomainFormat.escalatedKey(a.id)
            let registered = have.first { $0.identifier.rawValue == a.id }
            // a launch argument (-domainFormat.<id> 5) arrives as a string: read either (finding 126 nit)
            let stored = DomainFormat.storedVersion(defaults.object(forKey: key))
            let root = RootCapabilityMigration(a.id)
            let escalated = defaults.bool(forKey: resetKey)
            func formatPlan(_ pending: Int?) -> DomainFormat.Plan {
                DomainFormat.plan(registered: registered != nil, stored: stored, escalated: escalated,
                                  registeredSyncsTrash: registered?.supportsSyncingTrash, pending: pending)
            }
            // Inspect the journal and enumerate only for a reimport, once for both migrations.
            let formatDue = formatPlan(nil).deferred
            let rootDue = registered != nil && root.next == .reimport
            var pending: Int?
            if formatDue || rootDue {
                let file = AppGroup.status(a.id)
                if root.journalClear(file.read()) {
                    // Enumeration may take seconds. Check again for writes that started meanwhile.
                    let system = await systemPending(a)
                    if system != 0 || root.canReimport(status: file.read(), systemPending: system) { pending = system }
                }
            }
            let plan = formatPlan(pending)
            // notice, not info: info isn't kept, so the Mac saw no upgrade line at all (finding 160)
            log.notice("domain upgrade: account \(a.id, privacy: .public) stored=\(stored.map(String.init) ?? "none", privacy: .public) current=\(DomainFormat.current) registered=\(registered != nil) syncsTrash=\(registered.map { String($0.supportsSyncingTrash) } ?? "unknown", privacy: .public) plan=\(plan.steps.map(\.rawValue).joined(separator: ","), privacy: .public) deferred=\(plan.deferred)")
            if plan.deferred { log.notice("domain upgrade: removeAndAdd deferred for \(a.id, privacy: .public), \(pending.map(String.init) ?? "unknown", privacy: .public) items not on the server yet; tried again at the next launch") }
            var ok = !plan.deferred
            for step in plan.steps {
                do {
                    switch step {
                    case .reAdd: try await add(a)
                    case .reimport:
                        try await reimport(a)
                        root.completed(.reimport)
                    case .removeAndAdd:
                        guard let registered else { break }
                        // the same identifier and name as registered: its folder keeps its path (181)
                        let again = DomainFormat.reRegistration(registeredID: registered.identifier.rawValue, registeredName: registered.displayName, account: a)
                        log.notice("domain upgrade: removeAndAdd \(again.id, privacy: .public) as \(again.name, privacy: .private)") // the name holds the username and host (233)
                        #if os(macOS) || os(Linux)
                        let kept = try await NSFileProviderManager.remove(registered, mode: .preserveDirtyUserData)
                        #elseif os(iOS)
                        let kept: URL? = nil
                        _ = try await NSFileProviderManager.remove(registered, mode: .removeAll)
                        #endif
                        // the system returned a folder every time on the Mac although nothing was pending
                        // (finding 184): an empty one is removed, one with files is left and shown
                        let outcome = PreservedOnUpgrade.handle(kept)
                        log.notice("domain upgrade: removeAndAdd removed, \(outcome.logLine, privacy: .public) path=\(kept?.path ?? "", privacy: .private)")
                        if let p = outcome.problem(account: again.name) { shown.append(p) }
                        let d = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: again.id), displayName: again.name)
                        configure(d)
                        try await NSFileProviderManager.add(d)
                        defaults.set(true, forKey: resetKey)
                        log.notice("domain upgrade: removeAndAdd added")
                    case .rescan:
                        // every item re-reported with its current capabilities (finding 161)
                        try AppGroup.inbox(a.id).post(.resetChangeLog)
                        await signal(a)
                    case .signalTrash:
                        // the trash container's capabilities changed (findings 176, 180)
                        try await signalTrash(a)
                    }
                    log.notice("domain upgrade: \(step.rawValue, privacy: .public) done")
                } catch {
                    ok = false
                    log.error("domain upgrade: \(step.rawValue, privacy: .public) failed: \(Redact.code(error), privacy: .public)")
                    break
                }
            }
            // tried again at the next launch if a step failed (add records the current format itself)
            if stored == nil || (ok && stored != DomainFormat.current) {
                defaults.set(ok ? DomainFormat.current : (stored ?? 1), forKey: key)
            }
            guard ok, registered != nil else { continue }
            if root.next == .reimport {
                guard pending == 0 else { continue }
                do {
                    try await reimport(a)
                    root.completed(.reimport)
                } catch {
                    log.error("root capabilities: reimport failed: \(Redact.code(error), privacy: .public)")
                    continue
                }
            }
            if root.next == .signal, await signalRoot(a) { root.completed(.signal) }
        }
        return shown
    }

    /// The manager for the domain as registered now (finding 84): after the upgrade's re-add, a manager
    /// made from our own domain object stopped reaching the system until the app was relaunched.
    static func manager(_ account: AccountConfig) async -> NSFileProviderManager? {
        if let all = try? await NSFileProviderManager.domains(), let d = all.first(where: { $0.identifier.rawValue == account.id }) {
            return NSFileProviderManager(for: d)
        }
        return NSFileProviderManager(for: account.domain)
    }

    /// Signals the domain root container (e.g. after unlocking or locking an encrypted library).
    @discardableResult
    static func signalRoot(_ account: AccountConfig) async -> Bool {
        guard let m = await manager(account) else { log.error("signal root: no manager for the domain"); return false }
        do {
            try await m.signalEnumerator(for: .rootContainer)
            log.info("signal: root container signalled")
            return true
        } catch {
            log.error("signal root failed: \(Redact.code(error), privacy: .public)")
            return false
        }
    }

    /// Signals the working set; the result is logged publicly (finding 84: failures were swallowed).
    @discardableResult
    static func signal(_ account: AccountConfig) async -> Bool {
        guard let m = await manager(account) else { log.error("signal: no manager for the domain"); return false }
        do {
            try await m.signalEnumerator(for: .workingSet)
            log.info("signal: working set signalled")
            return true
        } catch {
            log.error("signal failed: \(Redact.code(error), privacy: .public)")
            return false
        }
    }

    /// Signals the trash container (finding 180), logged publicly; throws so the upgrade is tried again.
    static func signalTrash(_ account: AccountConfig) async throws {
        guard let m = await manager(account) else { log.error("signal trash: no manager for the domain"); throw CocoaError(.featureUnsupported) }
        do {
            try await m.signalEnumerator(for: .trashContainer)
            log.notice("signal trash: trash container signalled for \(account.id, privacy: .public)")
        } catch {
            log.error("signal trash failed: \(Redact.code(error), privacy: .public)")
            throw error
        }
    }

    /// The server answers: tells the system a serverUnreachable it was given is resolved. After that error
    /// the system pauses the domain's work until told (Apple: signalErrorResolved). The extension does it
    /// when it hears from the server; the app does it too, at launch and when its own check sees the server
    /// again, so a pause is cleared even while the extension isn't running (a trial Mac, 2026-12-20: the
    /// first listing failed one second after sign-in and the domain stayed paused). Harmless when nothing
    /// is paused. Logged publicly.
    static func serverReachable(_ account: AccountConfig, why: String) async {
        guard let m = await manager(account) else { return }
        do {
            try await m.signalErrorResolved(NSFileProviderError(.serverUnreachable) as NSError)
            log.notice("server reachable (\(why, privacy: .public)): serverUnreachable resolved")
        } catch {
            log.error("server reachable (\(why, privacy: .public)): signalErrorResolved failed: \(Redact.code(error), privacy: .public)")
        }
    }

    /// Pause in the menu, at the system's level too (the extension's own gate refuses every transfer
    /// first): a temporary disconnection, "the user can continue to browse its content, but the extension
    /// no longer receives updates" (Apple: NSFileProviderManager.disconnect(reason:options:), .temporary
    /// "when the disconnection is temporary"); Resume reconnects and tells the system the serverUnreachable
    /// it got while paused is resolved. The incident on a trial Mac: turning the extension off with
    /// pluginkit didn't hold, the system started it again. Logged publicly; a failure leaves the gate.
    /// Pause is held in the app and the extension (SyncPause, the engine), not by the system: the domain
    /// stays connected, so a file someone opens while paused still downloads (Mac results for 081c225:
    /// with the domain disconnected, an open hung 9 s and timed out; Apple: while disconnected "the
    /// extension no longer receives updates"). Both ways the domain is reconnected, which undoes the
    /// disconnect builds up to 081c225 made (an error just means it wasn't disconnected).
    static func setPaused(_ account: AccountConfig, _ on: Bool) async {
        guard let m = await manager(account) else { log.error("pause: no manager for the domain"); return }
        #if os(macOS) || os(Linux)
        do {
            try await m.reconnect()
            log.notice("pause: \(on ? "paused" : "resumed", privacy: .public); domain connected for \(account.id, privacy: .public)")
        } catch {
            log.notice("pause: \(on ? "paused" : "resumed", privacy: .public); reconnect: \(Redact.code(error), privacy: .public)")
        }
        #endif
        // a hold from an older build's serverUnreachable goes too, so reads aren't waiting on it
        await serverReachable(account, why: on ? "paused" : "resumed")
    }

    /// Free Up Space: the local copies of these libraries go, folders and files inside them included
    /// (Apple: evictItem(identifier:), "recursive for directories"); what can't go (pinned, changes not
    /// yet uploaded, open in an app) stays and is counted. A library the system refuses whole is tried
    /// once more after a short wait, then item by item (EvictionPlan; Mac results for 081c225: one library
    /// failed whole with "NSCocoaErrorDomain 256" while it held a pinned file, a folder the server had just
    /// replaced and files still being reconciled). Every refusal is logged publicly with its error chain,
    /// by item id; library names stay out of the log.
    static func evict(_ libs: [(id: ItemID, name: String)], in account: AccountConfig,
                      progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }) async -> EvictionSummary {
        var out = EvictionSummary()
        guard let m = await manager(account) else { log.error("free up space: no manager for the domain"); return out }
        for (i, lib) in libs.enumerated() {
            await progress(i, libs.count)
            // the extension isn't there: every library would fail the same way; one line for the account
            let first: EvictionSummary.Outcome
            do { try await m.evictItem(identifier: lib.id.fileProviderIdentifier); first = .freed }
            catch where ExtensionHealth.isOff(error) {
                log.notice("free up space: finder extension is off: \(Redact.code(error), privacy: .public); stopped")
                out.extensionOff = true
                return out
            } catch {
                let keys = (error as NSError).userInfo.keys.sorted().joined(separator: ",")
                log.notice("free up space: \(lib.id.raw, privacy: .public) evictItem refused: \(Redact.code(error), privacy: .public) keys [\(keys, privacy: .public)]")
                first = evictionOutcome(error)
            }
            let (outcome, items) = await evictPlanned(lib.id.fileProviderIdentifier, m, first: first)
            out.libraries.append(.init(lib.name, outcome, items: items))
            log.notice("free up space: \(lib.id.raw, privacy: .public) \(String(describing: outcome), privacy: .public)\(items.map { " items \($0)" } ?? "", privacy: .public)")
        }
        await progress(libs.count, libs.count)
        return out
    }

    private static func evictOnce(_ id: NSFileProviderItemIdentifier, _ m: NSFileProviderManager) async -> EvictionSummary.Outcome {
        do { try await m.evictItem(identifier: id); return .freed }
        catch {
            // the whole chain (domain and code at each level) and the names of the keys it carries, never
            // the description (5ddf70f: a bare "NSCocoaErrorDomain 256" twice, no chain)
            let keys = (error as NSError).userInfo.keys.sorted().joined(separator: ",")
            log.notice("free up space: \(id.rawValue, privacy: .public) evictItem refused: \(Redact.code(error), privacy: .public) keys [\(keys, privacy: .public)]")
            return evictionOutcome(error)
        }
    }

    private static func evictPlanned(_ id: NSFileProviderItemIdentifier, _ m: NSFileProviderManager,
                                     first: EvictionSummary.Outcome) async -> (EvictionSummary.Outcome, EvictionSummary.Tally?) {
        var outcome = first
        var attempt = 0
        while true {
            switch EvictionPlan.next(after: outcome, attempt: attempt) {
            case .done: return (outcome, nil)
            case .retry(let wait):
                log.notice("free up space: \(id.rawValue, privacy: .public) again in \(wait, privacy: .public) s")
                try? await Task.sleep(for: .seconds(wait))
                attempt += 1
                outcome = await evictOnce(id, m)
                if outcome == .freed { log.notice("free up space: \(id.rawValue, privacy: .public) freed on the second try") }
            case .itemByItem:
                let budget = Budget(EvictionPlan.maxItems)
                guard let items = await childOutcomes(of: id, m, depth: 1, budget: budget) else {
                    log.notice("free up space: \(id.rawValue, privacy: .public) item by item: couldn't list it")
                    return (outcome, nil)
                }
                let tally = EvictionSummary.Tally.of(items)
                log.notice("free up space: \(id.rawValue, privacy: .public) item by item: \(items.count, privacy: .public) items, \(String(describing: tally), privacy: .public)")
                return (outcome, tally)
            }
        }
    }

    private final class Budget: @unchecked Sendable {
        var left: Int
        init(_ n: Int) { left = n }
        func take() -> Bool { guard left > 0 else { return false }; left -= 1; return true }
    }

    /// Each child of a folder evicted on its own; a folder the system refuses is opened in turn, a few
    /// levels down. The listing is through the folder's user-visible URL (security-scoped, like the
    /// root's), hidden files left out (local-only names the system never gave us); each child's
    /// identifier from NSFileProviderManager.identifierForUserVisibleFile(at:). A child without one (Mac
    /// results for 5ddf70f: one of 45; not yet known to the system, or a name it keeps local) is skipped
    /// and counted as busy, never the library's whole reason; the log says what kind of item it was.
    private static func childOutcomes(of id: NSFileProviderItemIdentifier, _ m: NSFileProviderManager, depth: Int,
                                      budget: Budget) async -> [EvictionSummary.Outcome]? {
        guard let url = try? await m.getUserVisibleURL(for: id) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return nil }
        var out: [EvictionSummary.Outcome] = []
        for child in children {
            guard budget.take() else { log.notice("free up space: item budget used up"); break }
            let isFolder = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let cid: NSFileProviderItemIdentifier
            do { cid = try await NSFileProviderManager.identifierForUserVisibleFile(at: child).0 }
            catch {
                // public: the kind of item and the error's codes, no name
                log.notice("free up space: a child of \(id.rawValue, privacy: .public) has no identifier (\(isFolder ? "folder" : "file", privacy: .public), ext \(child.pathExtension.count <= 8 ? child.pathExtension : "long", privacy: .public)): \(Redact.code(error), privacy: .public); skipped as busy")
                out.append(.busy); continue
            }
            let o = await evictOnce(cid, m)
            // a refused folder is opened: its items count one by one; a pinned folder counts itself too
            // (41b9352: five -2008 refusals, one of them the folder, showed as "4 pinned"); a folder whose
            // items all went is tried once more and its refusal counted if it stays (f3a5357)
            if isFolder, depth < EvictionPlan.maxDepth, o != .freed, o != .keptChanges,
               let inner = await childOutcomes(of: cid, m, depth: depth + 1, budget: budget) {
                let again = EvictionSummary.folderNeedsAgain(own: o, inner: inner) ? await evictOnce(cid, m) : nil
                if let again {
                    log.notice("free up space: folder \(cid.rawValue, privacy: .public) \(again == .freed ? "freed on the second try" : "still refused on the second try", privacy: .public)")
                } else if !o.freedSomething {
                    // 6eac60c on a trial Mac: the folder's 256 came from the pinned items inside it; they
                    // are counted, so the folder isn't again (and isn't tried again: they stay pinned)
                    let t = EvictionSummary.Tally.of(inner)
                    log.notice("free up space: folder \(cid.rawValue, privacy: .public) refused because of \(t.kept, privacy: .public) kept item(s) inside it (\(t.pinned, privacy: .public) pinned); counted by them, not tried again")
                }
                out += EvictionSummary.folderItems(own: o, inner: inner, again: again)
            } else {
                out.append(o)
            }
        }
        return out
    }

    /// An evictItem error as what it means for the person (Apple: NSFileProviderError nonEvictable,
    /// nonEvictableChildren, unsyncedEdits; NSFileWriteNoPermissionError for local changes; EBUSY).
    /// Pinned is counted as kept, never as an error.
    static func evictionOutcome(_ error: any Error) -> EvictionSummary.Outcome {
        EvictionSummary.outcome(of: error) { code in
            switch NSFileProviderError.Code(rawValue: code) {
            case .nonEvictable: .freedKeepingPinned(1)
            case .nonEvictableChildren: .freedKeepingPinned(0) // counted item by item
            case .unsyncedEdits: .keptChanges
            case .noSuchItem: .freed // nothing of it on this Mac
            default: nil
            }
        }
    }

    /// After signing in again (finding 91): tells the system the notAuthenticated it was given is resolved
    /// (Apple: signalErrorResolved, "As soon as you resolve the underlying error, call this method to tell
    /// the system to retry the original action"), then signals the working set. Both are logged publicly.
    /// VERIFY-ON-MAC (handoff VERIFY 47): the dump's needs-auth goes back to no.
    static func signedIn(_ account: AccountConfig) async {
        guard let m = await manager(account) else { log.error("signed in: no manager for the domain"); return }
        do {
            try await m.signalErrorResolved(NSFileProviderError(.notAuthenticated) as NSError)
            log.info("signed in: notAuthenticated resolved")
        } catch {
            log.error("signed in: signalErrorResolved failed: \(Redact.code(error), privacy: .public)")
        }
        await signal(account)
    }

    /// Display names of registered domains other than `ids` (finding 93): a new account must not take one.
    static func registeredNames(excluding ids: Set<String>) async -> Set<String> {
        guard let all = try? await NSFileProviderManager.domains() else { return [] }
        return Set(all.filter { !ids.contains($0.identifier.rawValue) }.map(\.displayName))
    }

    /// Items not on the server yet, as the system sees them (its pending set; Apple:
    /// enumeratorForPendingItems, macOS 11.3). nil: could not be read.
    static func systemPending(_ account: AccountConfig) async -> Int? {
        await pendingSummary(account)?.total
    }

    static func pendingSummary(_ account: AccountConfig) async -> PendingSummary? {
        guard let m = await manager(account) else { return nil }
        let e = m.enumeratorForPendingItems()
        defer { e.invalidate() }
        var page = Data(), seen = Set<Data>(), summary = PendingSummary()
        let deadline = ContinuousClock.now + .seconds(10)
        while seen.insert(page).inserted, !Task.isCancelled, ContinuousClock.now < deadline {
            let counter = PendingCounter(summary)
            let timeout = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous); counter.end(nil) } catch {}
            }
            e.enumerateItems(for: counter, startingAt: NSFileProviderPage(rawValue: page))
            let result = await counter.result()
            timeout.cancel()
            guard let (updated, next) = result else { return nil }
            guard let next else { return updated }
            summary = updated
            page = next
        }
        return nil
    }

    /// The folder Finder shows for the account's root.
    /// Whether the system says the account's extension isn't there (ExtensionHealth: providerNotFound,
    /// as every call answered on a trial Mac after an install that didn't register it). A cheap call
    /// that goes to the system for the domain and doesn't start the extension. Logged when it is.
    /// VERIFY-ON-MAC: that this call fails this way with the extension turned off.
    static func extensionMissing(_ account: AccountConfig) async -> Bool {
        guard let m = NSFileProviderManager(for: account.domain) else { return false }
        do { _ = try await m.getUserVisibleURL(for: .rootContainer); return false }
        catch {
            let off = ExtensionHealth.isOff(error)
            if off { log.notice("finder extension: \(account.id, privacy: .public) missing: \(Redact.code(error), privacy: .public)") }
            return off
        }
    }

    static func rootURL(_ account: AccountConfig) async -> URL? {
        try? await NSFileProviderManager(for: account.domain)?.getUserVisibleURL(for: .rootContainer)
    }

    static func url(for item: String, in account: AccountConfig) async -> URL? {
        try? await NSFileProviderManager(for: account.domain)?.getUserVisibleURL(for: NSFileProviderItemIdentifier(rawValue: item))
    }

    /// Tells the system the extension's state was reset (for example after "Reset local state" in Diagnostics).
    static func reimport(_ account: AccountConfig) async throws {
        // the registered domain's manager: after a re-registration its name may differ from ours (181)
        guard let manager = await manager(account) else { throw CocoaError(.featureUnsupported) }
        try await manager.reimportItems(below: .rootContainer)
    }
}

/// Counts what the pending-set enumerator reports, page by page; nil on an error.
final class PendingCounter: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private let lock = NSLock()
    typealias Page = (PendingSummary, Data?)
    private var count: PendingSummary
    private var finished: Page?? = nil
    private var waiter: CheckedContinuation<Page?, Never>?

    init(_ initial: PendingSummary) { count = initial; super.init() }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.lock(); defer { lock.unlock() }
        for item in updatedItems {
            #if os(macOS) || os(iOS)
            let err = (item.uploadingError ?? nil) as NSError?
            let blocked = (err?.domain == NSFileProviderErrorDomain && err?.code == NSFileProviderError.cannotSynchronize.rawValue)
                || (err?.domain == NSCocoaErrorDomain && err?.code == NSFileWriteNoPermissionError)
            count.record(library: item.itemIdentifier.rawValue.hasPrefix("lib:"), uploading: item.isUploading, blocked: blocked)
            #else
            count.record(library: false, uploading: nil, blocked: false)
            #endif
        }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        lock.lock(); let snapshot = count; lock.unlock()
        end((snapshot, nextPage?.rawValue))
    }
    func finishEnumeratingWithError(_ error: any Error) { end(nil) }

    /// The first call wins: the enumerator's answer, its error, or the timeout.
    func end(_ n: Page?) {
        lock.lock()
        if finished != nil { lock.unlock(); return }
        finished = .some(n)
        let w = waiter; waiter = nil
        lock.unlock()
        w?.resume(returning: n)
    }

    func result() async -> Page? {
        await withCheckedContinuation { c in
            lock.lock()
            if let f = finished { lock.unlock(); c.resume(returning: f); return }
            waiter = c
            lock.unlock()
        }
    }
}
