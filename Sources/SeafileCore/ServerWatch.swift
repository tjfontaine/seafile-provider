import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The app's watcher (review finding 72). The File Provider extension lives only while the system has work
// for it: a few seconds after its last request it is stopped, and with it its ChangeWatcher, so a change
// on the server reached Finder only while the extension happened to be running. The menu-bar app, which
// runs as a login item, watches each account instead and tells the system when something changed
// (signalEnumerator for the working set). The system then starts the extension, whose working-set change
// enumeration catches up (SyncEngine.catchUp). The app never opens the extension's database: it keeps
// only the heads it last saw, in a small file of its own.

/// Each library's head commit as last seen in the library list (repo id -> head commit hex; "" when the
/// list gave none).
public struct LibraryHeads: Codable, Equatable, Sendable {
    public var heads: [String: String]
    public init(heads: [String: String] = [:]) { self.heads = heads }
    public init(_ libraries: [Library]) {
        heads = Dictionary(libraries.map { ($0.id.value, $0.headCommitID?.hex ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    /// What changed from `self` to `newer`.
    public func diff(_ newer: LibraryHeads) -> HeadsChange {
        let old = Set(heads.keys), new = Set(newer.heads.keys)
        func ids(_ s: Set<String>) -> Set<RepoID> { Set(s.compactMap(RepoID.init)) }
        return HeadsChange(added: ids(new.subtracting(old)), removed: ids(old.subtracting(new)),
                           moved: ids(Set(old.intersection(new).filter { heads[$0] != newer.heads[$0] })))
    }
}

public struct HeadsChange: Equatable, Sendable {
    public var added: Set<RepoID> = [], removed: Set<RepoID> = [], moved: Set<RepoID> = []
    public init(added: Set<RepoID> = [], removed: Set<RepoID> = [], moved: Set<RepoID> = []) {
        self.added = added; self.removed = removed; self.moved = moved
    }
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && moved.isEmpty }
}

/// The app's own file of last-seen heads (one per account, in the app's container).
public struct HeadsFile: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load() -> LibraryHeads? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LibraryHeads.self, from: $0) }
    }
    public func save(_ h: LibraryHeads) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        try e.encode(h).write(to: url, options: .atomic)
    }
}

/// Watches one account from the app: the library list every `pollInterval` (one GET of /api2/repos/,
/// which carries every head), plus the notification server's push for the libraries the extension has
/// opened (those it holds sync tokens for; the app never asks for new ones). Signals when anything
/// changed. Energy: one small request per interval; after a failure the interval doubles up to
/// `maxBackoff`, and a success resets it; while the Mac sleeps (`pause`) nothing runs, and waking
/// (`resume`) polls at once.
public actor ServerWatch {
    public enum Reason: Sendable, Equatable {
        /// No heads file yet (first run, or the app's container was reset): signal once to be sure.
        case firstLook
        case libraries(HeadsChange)
        case pushed(RepoID)
        /// The server refused the account's token (signed out elsewhere, device revoked): told once, at the
        /// poll that saw it (finding 154: it showed only about 4 minutes later, at Sync Now).
        case signedOut
    }

    let client: SeafileClient
    let file: HeadsFile
    public let pollInterval: Duration
    public let maxBackoff: Duration
    let pushable: @Sendable () -> Set<RepoID>
    let signal: @Sendable (Reason) async -> Void
    let push: ChangeWatcher?
    /// The wait before the next poll (grows while polls fail).
    public private(set) var delay: Duration
    public private(set) var paused = false
    public private(set) var polls = 0
    /// Whether the server has been answering (finding 137).
    public private(set) var reach = Reachability()
    /// The server refused the token at the last poll (401): the account is signed out (finding 154).
    public private(set) var tokenRefused = false
    /// After a first failure, look again this soon, so a blip clears before it shows and a real outage
    /// shows within `Reachability.offlineAfter` (finding 137).
    public let recheck: Duration
    private var loop: Task<Void, Never>?
    private var pushTask: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    /// A resume that came while a poll was running: the next wait is skipped.
    private var woken = false

    public init(client: SeafileClient, file: HeadsFile, websockets: (any WebSocketFactory)? = URLSessionWebSocketFactory(),
                pollInterval: Duration = .seconds(30), maxBackoff: Duration = .seconds(300), recheck: Duration = .seconds(15),
                pushableRepos: @escaping @Sendable () -> Set<RepoID> = { [] },
                signal: @escaping @Sendable (Reason) async -> Void) {
        self.client = client; self.file = file; self.pollInterval = pollInterval; self.maxBackoff = maxBackoff
        pushable = pushableRepos; self.signal = signal; delay = pollInterval; self.recheck = recheck
        push = websockets.map { ChangeWatcher(client: client, websockets: $0, polls: false) }
    }

    public func start() {
        guard loop == nil else { return }
        if let push {
            pushTask = Task { [signal] in
                for await e in await push.start() { if case .changed(let r) = e { await signal(.pushed(r)) } }
            }
        }
        loop = Task {
            while !Task.isCancelled {
                if !self.paused { await self.pollOnce() }
                await self.nap()
            }
        }
    }

    public func stop() async {
        loop?.cancel(); loop = nil
        sleeper?.cancel()
        pushTask?.cancel(); pushTask = nil
        await push?.stop()
    }

    /// The Mac is going to sleep: no polls until `resume`.
    public func pause() { paused = true }

    /// Woke (or the network came back, or the app was activated): poll now, at the normal interval again.
    public func resume() {
        paused = false
        delay = pollInterval
        woken = true
        sleeper?.cancel()
    }

    private func nap() async {
        if woken { woken = false; return }
        let d = delay
        let s = Task { _ = try? await Task.sleep(for: d) }
        sleeper = s
        await s.value
        woken = false
    }

    /// One look at the library list. Returns whether it signalled.
    @discardableResult
    public func pollOnce() async -> Bool {
        polls += 1
        let libs: [Library]
        let wasFailing = reach.failingSince != nil
        reach.started()
        do { libs = try await client.libraries() } catch {
            reach.failed(error)
            if case SeafileError.unauthorized = error {
                // an answer, not an outage: no back-off, and the app shows "Signed out" now (finding 154)
                delay = pollInterval
                if !tokenRefused { tokenRefused = true; await signal(.signedOut); return true }
                return false
            }
            // offline or the server is down: look again soon once, then back off
            delay = !wasFailing && reach.failingSince != nil ? recheck : min(max(delay, pollInterval) * 2, maxBackoff)
            return false
        }
        reach.succeeded()
        tokenRefused = false
        delay = pollInterval
        let now = LibraryHeads(libs)
        let before = file.load()
        try? file.save(now)
        let watched = pushable()
        await push?.setRepos(libs.map(\.id).filter { watched.contains($0) })
        guard let before else { await signal(.firstLook); return true }
        let change = before.diff(now)
        if change.isEmpty { return false }
        await signal(.libraries(change))
        return true
    }
}
