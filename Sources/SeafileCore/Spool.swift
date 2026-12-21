import Foundation
import Synchronization

/// Where request bodies wait for a background upload (background sessions upload from files). One
/// directory per account, so one account's extension starting never touches another's bodies, and the
/// startup sweep removes only files no request of this process owns, so a send that starts while the
/// sweep runs keeps its body (review finding 61).
public final class UploadSpool: Sendable {
    public let directory: URL
    private let owned = Mutex<Set<String>>([])

    /// `root`/spool/<account>: the account id as a path component (finding 53).
    public static func directory(root: URL, accountID: String) -> URL {
        root.appendingPathComponent("spool", isDirectory: true).appendingPathComponent(AccountID.pathComponent(accountID), isDirectory: true)
    }

    public init(root: URL, accountID: String) {
        directory = Self.directory(root: root, accountID: accountID)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Writes a body to a new file this process owns until `release`.
    public func write(_ body: Data) throws -> URL {
        let name = UUID().uuidString
        let f = directory.appendingPathComponent(name)
        owned.withLock { _ = $0.insert(name) }
        do { try body.write(to: f) } catch { owned.withLock { _ = $0.remove(name) }; throw error }
        return f
    }

    /// Copies an existing file into the spool without loading it into memory. Owned until `release`.
    public func copy(from source: URL) throws -> URL {
        let name = UUID().uuidString
        let f = directory.appendingPathComponent(name)
        owned.withLock { _ = $0.insert(name) }
        do { try FileManager.default.copyItem(at: source, to: f) } catch { owned.withLock { _ = $0.remove(name) }; throw error }
        return f
    }

    /// The request is over: its body goes.
    public func release(_ file: URL) {
        owned.withLock { _ = $0.remove(file.lastPathComponent) }
        try? FileManager.default.removeItem(at: file)
    }

    /// The startup sweep: `cancelStale` cancels an earlier process's tasks, then every file in this
    /// account's spool that no request of this process owns is removed.
    public func sweep(cancelStale: @Sendable () async -> Void) async {
        await cancelStale()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for f in files {
            owned.withLock { set in
                guard !set.contains(f.lastPathComponent) else { return }
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}

/// Which background tasks this process started, so the startup sweep cancels only an earlier process's
/// (review findings 61, 71). Creating a task and recording it happen under one lock, and the sweep's
/// filter takes the same lock: a sweep that lands while a send is creating its task waits for the
/// record, so it never sees the new task as stale.
public final class StartedTasks: Sendable {
    private let ids = Mutex<Set<Int>>([])

    public init() {}

    /// Creates a task with `create` and records its id, atomically with respect to `cancelStale`.
    public func start<T>(_ create: () throws -> T, id: (T) -> Int) rethrows -> T {
        try ids.withLock { set in
            let t = try create()
            set.insert(id(t))
            return t
        }
    }

    public func finished(_ id: Int) {
        ids.withLock { _ = $0.remove(id) }
    }

    /// Cancels the tasks this process did not start, except those `adopt` keeps (a detached chunk an
    /// earlier process left in flight, DetachedUpload.swift); returns how many were cancelled.
    @discardableResult
    public func cancelStale<T>(_ tasks: [T], id: (T) -> Int, adopt: (T) -> Bool = { _ in false }, cancel: (T) -> Void) -> Int {
        ids.withLock { set in
            var n = 0
            for t in tasks where !set.contains(id(t)) {
                if adopt(t) { continue }
                cancel(t); n += 1
            }
            return n
        }
    }
}
