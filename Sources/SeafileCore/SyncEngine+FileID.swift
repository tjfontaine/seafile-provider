import Foundation

/// What the server's id log says about the span one sync covers (finding 186).
struct FileIDGuide: Sendable {
    var events: [FileIDChange] = []
    var last: FileIDChangePage?
    /// The commit the server had processed when the stored cursor was taken.
    var startedAt: ObjectID?
    /// reset_required, or a reset entry: the log cannot say who is who for this span.
    var reset = false
    /// More than one sync reads: the rest is not used (identity falls back to the diff).
    var tooMany = false

    var usable: Bool { !reset && !tooMany }
    func steps(for commit: ObjectID) -> [FileIDPairing.Step] { FileIDPairing.steps(events.filter { $0.commitID == commit }) }
    /// The log covers exactly known...head, so a diff across several commits can use all of it.
    func covers(from known: ObjectID, to head: ObjectID) -> Bool { usable && startedAt == known && last?.processedCommitID == head }
}

/// The fork's stable server ids in the engine (finding 186, ADR-001 "Server file ids"). Nothing here runs
/// for a stock server: `fileIDOn()` is false and every caller falls through to the stock path.
extension SyncEngine {
    static let fileIDRecheck: Duration = .seconds(600)
    static let fileIDPages = 20
    static let fileIDResolveBudget = 32

    /// Whether the server offers stable ids (server-info, checked at most every 10 minutes).
    func fileIDOn() async -> Bool {
        if let s = fileIDSupport, ContinuousClock.now - s.at < Self.fileIDRecheck { return s.on }
        let was = fileIDSupport?.on ?? false
        let on: Bool
        do {
            let info = try await client.serverInfo()
            on = info.supportsFileID
            executor.features.set(info) // the fork's other features, read at the same time (245)
        } catch { on = was }
        if on != was { await diagnostics.log(.info, "fileid", on ? "server has stable file ids: using them" : "server no longer has stable file ids") }
        fileIDSupport = (on, .now)
        return on
    }

    /// Reads a library's id log since our cursor. Nil: no guidance (stock server, no cursor yet, or the
    /// log could not be read; the sync goes on without it).
    func readFileIDLog(_ repo: RepoID) async -> FileIDGuide? {
        guard await fileIDOn() else { return nil }
        do {
            guard let start = try await store.fileIDCursor(repo) else { return nil }
            var g = FileIDGuide(startedAt: start.at)
            var cursor = start.cursor
            for _ in 0..<Self.fileIDPages {
                let page = try await client.fileIDChanges(repo, since: cursor, limit: 1000)
                g.last = page
                if page.resetRequired {
                    g.reset = true
                    await diagnostics.log(.info, "fileid", "id log was pruned past our place: pairing by content, then by id lookups")
                    return g
                }
                g.events += page.changes
                cursor = page.cursor
                if !page.hasMore { break }
            }
            if g.last?.hasMore == true { g.tooMany = true }
            if g.events.contains(where: { $0.op == .reset }) {
                g.reset = true
                await diagnostics.log(.info, "fileid", "server could not follow the library's history: pairing by content, then by id lookups")
            }
            return g
        } catch SeafileError.notFound {
            fileIDSupport = (false, .now) // the feature is off (or the library is gone): stock behaviour
            return nil
        } catch {
            await diagnostics.log(.warning, "fileid", "id log: \(Redact.error(error)); pairing by content")
            return nil
        }
    }

    /// After a sync reached `head`: move the log's place along. It stays where it was while the log is
    /// behind what we applied, so the same span is read again (commits already applied are ignored).
    func advanceFileIDCursor(_ repo: RepoID, head: ObjectID, guide: FileIDGuide?) async {
        guard await fileIDOn() else { return }
        do {
            if let g = guide, let last = g.last {
                if !g.usable || last.processedCommitID == head || g.events.count > 2000 {
                    try await store.setFileIDCursor(repo, last.cursor, at: last.processedCommitID)
                }
            } else if try await store.fileIDCursor(repo) == nil {
                // first sync, or a library synced before the server had ids: start the log here. What the
                // system already knows keeps its identifiers (ADR-001: no re-registration).
                let p = try await client.fileIDChanges(repo, since: nil)
                try await store.setFileIDCursor(repo, p.cursor, at: p.processedCommitID)
            }
        } catch SeafileError.notFound {
            fileIDSupport = (false, .now)
        } catch {
            await diagnostics.log(.warning, "fileid", "id log place: \(Redact.error(error))")
        }
    }

    /// The identity map as it stands, for the pairing.
    func knownView(_ repo: RepoID) async -> FileIDPairing.Known {
        let m = map
        let withID = (try? await store.itemsWithServerIDs(repo)) ?? []
        return FileIDPairing.Known(kind: { p in m.id(repo: repo, path: p).flatMap { m.record($0) }?.entry.isDirectory },
                                   below: { p in m.id(repo: repo, path: p).map { id in m.subtree(of: id).map(\.path).filter { $0 != p } } ?? [] },
                                   hasServerID: { p in m.id(repo: repo, path: p).map { withID.contains($0) } ?? false })
    }

    /// One step's changes, paired with the log where it has evidence; and the log entries to learn ids
    /// from afterwards (only for a single commit, whose paths are the map's paths once it is applied).
    func pairWithServer(_ step: ChangeFeed.Step, repo: RepoID, known: ObjectID?, head: ObjectID,
                        guide: FileIDGuide?) async -> (changes: [TreeChange], learn: [FileIDPairing.Step]) {
        guard let g = guide, let known, !step.changes.isEmpty else { return (step.changes, []) }
        var log: [FileIDPairing.Step] = []
        if g.usable {
            if step.direct {
                if g.covers(from: known, to: head) { log = FileIDPairing.steps(g.events) }
                else {
                    await diagnostics.log(.info, "fileid", "diff across commits: the log covers \(g.startedAt.map { String($0.hex.prefix(8)) } ?? "-")..\(g.last?.processedCommitID.map { String($0.hex.prefix(8)) } ?? "-"), we need \(known.hex.prefix(8))..\(head.hex.prefix(8))")
                }
            }
            else { log = g.steps(for: step.to) }
        }
        if !log.isEmpty {
            let r = FileIDPairing.rewrite(step.changes, log: log, known: await knownView(repo))
            if r.paired + r.split > 0 {
                await diagnostics.log(.info, "fileid", "\(step.to.hex.prefix(8)): \(r.paired) move(s) found by id, \(r.split) content match(es) split")
            }
            return (r.changes, step.direct ? [] : log)
        }
        return (await rescue(step.changes, repo: repo), [])
    }

    /// No log for this span: ask the server where deleted items with a known id are now. One that is at a
    /// path the diff adds is the same item, moved (a bounded number of lookups per step).
    func rescue(_ changes: [TreeChange], repo: RepoID) async -> [TreeChange] {
        var newSides: [String: Bool] = [:]
        for c in changes {
            switch c {
            case .added(let p, let e): newSides[nfc(p)] = e.isDirectory
            case .renamed(_, let t, _, let e): newSides[nfc(t)] = e.isDirectory
            default: break
            }
        }
        guard !newSides.isEmpty else { return changes }
        var moves: [FileIDChange] = []
        var asked = 0
        for case .deleted(let p, let e) in changes {
            guard asked < Self.fileIDResolveBudget, newSides.values.contains(e.isDirectory),
                  let id = map.id(repo: repo, path: p), let u = try? await store.serverID(id) else { continue }
            asked += 1
            guard case .live(let r, let now, let dir)? = try? await client.resolveFileID(u, repo: repo), r == repo,
                  dir == e.isDirectory, newSides[nfc(now)] == dir else { continue }
            moves.append(FileIDChange(seq: 0, commitID: nil, op: .move, uuid: u, isDirectory: dir, path: now, oldPath: p))
        }
        guard !moves.isEmpty else { return changes }
        let r = FileIDPairing.rewrite(changes, log: [FileIDPairing.Step(commit: nil, changes: moves)], known: await knownView(repo))
        await diagnostics.log(.info, "fileid", "\(r.paired) move(s) found by id lookup (\(asked) asked)")
        return r.changes
    }

    /// Ids the log names for items now in the map, and ids the server replaced.
    func learnServerIDs(_ log: [FileIDPairing.Step], repo: RepoID, drops: inout [ServerFileID]) async {
        var ids: [(ItemID, RepoID, ServerFileID)] = []
        for s in log {
            for e in s.changes {
                guard let u = e.uuid else { continue } // a null id is never filled in by us
                switch e.op {
                case .add, .move, .modify:
                    if let p = e.path, let id = map.id(repo: repo, path: p), map.record(id)?.entry.isDirectory == e.isDirectory { ids.append((id, repo, u)) }
                case .delete where e.superseded: drops.append(u)
                default: break
                }
            }
        }
        do { try await store.setServerIDs(ids) } catch { await diagnostics.log(.warning, "fileid", "saving ids: \(Redact.error(error))") }
    }

    /// A folder listing's ids (listFirst). Entries the server has no id for yet are listed again later,
    /// a few times with growing waits, only to learn their ids.
    func learnListed(_ repo: RepoID, folder path: String, _ entries: [ListedEntry]) async {
        let base = path == "/" ? "" : path
        var ids: [(ItemID, RepoID, ServerFileID)] = []
        var missing = false
        for e in entries {
            guard let id = map.id(repo: repo, path: base + "/" + e.dirent.name) else { continue }
            if let u = e.serverID { ids.append((id, repo, u)) } else { missing = true }
        }
        do { try await store.setServerIDs(ids) } catch { await diagnostics.log(.warning, "fileid", "saving ids: \(Redact.error(error))") }
        if missing { relistForIDs(repo, path) }
    }

    func relistForIDs(_ repo: RepoID, _ path: String) {
        let key = repo.value + ":" + nfc(path)
        guard relisting.insert(key).inserted else { return }
        Task { [weak self] in
            for wait in [2, 8, 30] {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, await !self.shutDown, await self.libraries[repo] != nil,
                      let list = try? await self.client.listEntries(repo, path: path) else { break }
                if await self.learnRelisted(repo, path, list) { break }
            }
            await self?.relistDone(key)
        }
    }

    /// True when every entry had an id this time.
    private func learnRelisted(_ repo: RepoID, _ path: String, _ list: [ListedEntry]) async -> Bool {
        let base = path == "/" ? "" : path
        let ids = list.compactMap { e in e.serverID.flatMap { u in map.id(repo: repo, path: base + "/" + e.dirent.name).map { ($0, repo, u) } } }
        try? await store.setServerIDs(ids)
        return list.allSatisfy { $0.serverID != nil }
    }

    private func relistDone(_ key: String) { relisting.remove(key) }
}
