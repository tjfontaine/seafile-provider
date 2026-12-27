import Foundation

/// "Import into Seafile": copy a local folder (chosen in the app, kept with a security-scoped bookmark on
/// the Mac) into a library folder. Resumable: progress is a manifest of finished relative paths, and a
/// file already on the server with the same content id is skipped without uploading.
public struct ImportPlan: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public var relativePath: String  // "a/b/c.txt", NFC
        public var size: Int64
        public var mtime: Date
    }
    public var folders: [String]        // relative, parents before children
    public var files: [File]
    public var skipped: [(path: String, why: String)]
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// What was skipped, by kind ("link", "special file", "name"), for the row and the notification
    /// (finding 255): kinds only, never the names.
    public static func skipCounts(_ skipped: [(path: String, why: String)]) -> [String: Int] {
        var out: [String: Int] = [:]
        for s in skipped {
            let kind = s.why == "symbolic link" ? "link" : s.why == "not a regular file" ? "special file" : "name"
            out[kind, default: 0] += 1
        }
        return out
    }

    public static func == (a: ImportPlan, b: ImportPlan) -> Bool {
        a.folders == b.folders && a.files == b.files && a.skipped.map(\.path) == b.skipped.map(\.path)
    }

    /// `scan` on a background thread, never on the caller's actor: a large folder must not freeze the
    /// app's main actor while it is walked (review finding 36). `visit` sees each relative path (tests).
    @concurrent
    public static func scanInBackground(_ root: URL, visit: (@Sendable (String) -> Void)? = nil) async throws -> ImportPlan {
        try scan(root, visit: visit)
    }

    /// Walks `root` (not following symlinks out of it). Junk files and names Seafile can't store are skipped.
    public static func scan(_ root: URL, visit: (@Sendable (String) -> Void)? = nil) throws -> ImportPlan {
        var plan = ImportPlan(folders: [], files: [], skipped: [])
        let fm = FileManager.default
        func walk(_ dir: URL, _ rel: String) throws {
            let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
            for name in names {
                let r = rel.isEmpty ? nfc(name) : rel + "/" + nfc(name)
                try Task.checkCancellation()
                visit?(r)
                if NameRules.isJunk(name) { continue }
                if let why = NameRules.problem(name) { plan.skipped.append((r, why)); continue }
                let u = dir.appendingPathComponent(name)
                let a = try fm.attributesOfItem(atPath: u.path)
                switch a[.type] as? FileAttributeType {
                case .typeDirectory?:
                    plan.folders.append(r)
                    try walk(u, r)
                case .typeRegular?:
                    plan.files.append(File(relativePath: r, size: (a[.size] as? NSNumber)?.int64Value ?? 0,
                                           mtime: a[.modificationDate] as? Date ?? Date()))
                case .typeSymbolicLink?:
                    plan.skipped.append((r, "symbolic link"))
                default:
                    plan.skipped.append((r, "not a regular file"))
                }
            }
        }
        try walk(root, "")
        return plan
    }
}

/// One "Import into Seafile" job as the app remembers it (in its own container). A job ends completed,
/// failed or cancelled; only a job that has not ended is resumed at the next launch (review findings 36,
/// 50: a failed or cancelled import used to stay "in progress" and restart).
public struct ImportJob: Codable, Identifiable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable { case completed, failed, cancelled }
    public var id = UUID().uuidString.lowercased()
    public var accountID: String
    public var repo: String
    public var libraryName: String
    public var destination: String
    public var bookmark: Data
    public var displayName: String
    public var started = Date()
    public var finished: Date?
    public var filesDone = 0, filesTotal = 0, failed = 0
    public var bytesDone: Int64 = 0, bytesTotal: Int64 = 0
    /// Files that were already in the library (optional: jobs saved before finding 125 lack it).
    public var skippedExisting: Int?
    /// What the plan left out, by kind (finding 255; nil in jobs saved before it).
    public var skippedLocal: [String: Int]?
    public var lastError: String?
    /// Nil while running (and in jobs saved by older versions, which only had `finished`).
    public var outcome: Outcome?

    public init(accountID: String, repo: String, libraryName: String, destination: String, bookmark: Data, displayName: String) {
        self.accountID = accountID; self.repo = repo; self.libraryName = libraryName; self.destination = destination
        self.bookmark = bookmark; self.displayName = displayName
    }

    public var needsResume: Bool { finished == nil && outcome == nil }
    public var isRunning: Bool { needsResume }

    public mutating func record(_ p: ImportRunner.Progress) {
        filesDone = p.filesDone; filesTotal = p.filesTotal; bytesDone = p.bytesDone; bytesTotal = p.bytesTotal; failed = p.failed; skippedExisting = p.skippedExisting
        skippedLocal = p.skippedLocal.isEmpty ? nil : p.skippedLocal
    }
    public mutating func complete(_ p: ImportRunner.Progress, now: Date = Date()) { record(p); outcome = .completed; finished = now }
    public mutating func fail(_ message: String, now: Date = Date()) { lastError = message; outcome = .failed; finished = now }
    public mutating func cancel(now: Date = Date()) { if needsResume { outcome = .cancelled; finished = now } }
    /// Try Again on a stopped import (finding 125): it runs again, and the manifest skips what was done.
    public mutating func restart() { guard outcome == .failed else { return }; outcome = nil; finished = nil; lastError = nil }
}

/// Runs an ImportPlan with up to three small creates at once, resumable through `manifest`.
public actor ImportRunner {
    public struct Progress: Sendable, Equatable {
        public var filesDone: Int, filesTotal: Int, bytesDone: Int64, bytesTotal: Int64, skippedExisting: Int, failed: Int
        /// Left out here by the plan, by kind (finding 255).
        public var skippedLocal: [String: Int] = [:]
    }

    let client: SeafileClient
    let repo: RepoID
    let destination: String        // library folder, e.g. "/" or "/Imported"
    let root: URL
    let manifest: URL              // JSON list of finished relative paths
    var done: Set<String> = []
    public private(set) var failures: [String: String] = [:]

    public init(client: SeafileClient, repo: RepoID, destination: String, root: URL, manifest: URL) {
        self.client = client; self.repo = repo; self.root = root; self.manifest = manifest
        var d = destination
        while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        self.destination = d.hasPrefix("/") ? d : "/" + d
        if let data = try? Data(contentsOf: manifest), let list = try? JSONDecoder().decode([String].self, from: data) { done = Set(list) }
    }

    func remote(_ rel: String) -> String { (destination == "/" ? "" : destination) + "/" + rel }

    func saveManifest() {
        try? JSONEncoder().encode(done.sorted()).write(to: manifest, options: .atomic)
    }

    public func run(_ plan: ImportPlan, progress: (@Sendable (Progress) -> Void)? = nil) async throws -> Progress {
        var p = Progress(filesDone: 0, filesTotal: plan.files.count, bytesDone: 0, bytesTotal: plan.totalBytes, skippedExisting: 0, failed: 0,
                         skippedLocal: ImportPlan.skipCounts(plan.skipped))
        if destination != "/", try await client.dirent(repo, path: destination) == nil { try await makeDirs(destination) }
        for f in plan.folders where !done.contains(f + "/") {
            if try await client.dirent(repo, path: remote(f)) == nil { try await client.makeDirectory(repo, path: remote(f)) }
            done.insert(f + "/")
        }
        saveManifest()
        defer { saveManifest() }
        // A stale positive must never cause a skip. Refresh matches and only reuse
        // misses for adjacent siblings; all creates remain non-replacing on the server.
        var parent: String?
        var names = Set<String>()
        var pending = plan.files[...]
        while let f = pending.popFirst() {
            try Task.checkCancellation()
            if done.contains(f.relativePath) {
                p.filesDone += 1; p.bytesDone += f.size
                progress?(p)
                continue
            }
            let (dir, name) = OperationExecutor.split(remote(f.relativePath))
            let lookup: Result<Dirent?, any Error>
            do {
                if parent == dir && !names.contains(name) {
                    lookup = .success(nil)
                } else {
                    let entries: [Dirent]
                    do { entries = try await client.listDirectory(repo, path: dir) }
                    catch SeafileError.notFound { entries = [] }
                    parent = dir
                    names = Set(entries.map(\.name))
                    // Match client.dirent's exact spelling before NFC equivalence.
                    lookup = .success(entries.first { $0.name.utf8.elementsEqual(name.utf8) }
                        ?? entries.first { $0.name == name })
                }
            } catch {
                lookup = .failure(error)
            }

            // Keep large (internally parallel) transfers and collisions serial. Don't
            // race aliases or a possible server-generated keep-both suffix in a batch.
            var batch = [(f, name)]
            if case .success(nil) = lookup, f.size <= 1 << 20, !name.contains("(") {
                var keys = [NameRules.caseKey(name)]
                while batch.count < 3, let next = pending.first, next.size <= 1 << 20,
                      !done.contains(next.relativePath) {
                    let sibling = OperationExecutor.split(remote(next.relativePath))
                    let key = NameRules.caseKey(sibling.name)
                    guard sibling.dir == dir, !names.contains(sibling.name), !keys.contains(key),
                          !sibling.name.contains("(") else { break }
                    keys.append(key)
                    batch.append((next, sibling.name))
                    pending.removeFirst()
                }
            }
            var cancelled = false
            await withTaskGroup(of: (ImportPlan.File, Result<String?, any Error>).self) { group in
                for (file, leaf) in batch {
                    group.addTask {
                        do { return (file, .success(try await self.transfer(file, dir: dir, name: leaf, lookup: lookup))) }
                        catch { return (file, .failure(error)) }
                    }
                }
                // Drain accepted writes even when a sibling was cancelled.
                for await (file, result) in group {
                    switch result {
                    case .success(let stored):
                        if let stored { names.insert(stored) } else { p.skippedExisting += 1 }
                        done.insert(file.relativePath)
                        p.filesDone += 1; p.bytesDone += file.size
                        if p.filesDone % 20 == 0 { saveManifest() }
                    case .failure(let error) where error is CancellationError || Task.isCancelled:
                        cancelled = true
                        group.cancelAll()
                    case .failure(let error):
                        parent = nil // an ambiguous write may have landed
                        failures[file.relativePath] = Redact.error(error)
                        p.failed += 1
                    }
                    progress?(p)
                }
            }
            if cancelled { throw CancellationError() }
            try Task.checkCancellation()
        }
        return p
    }

    /// Returns the actual stored name, or nil for a verified content match.
    private nonisolated func transfer(_ file: ImportPlan.File, dir: String, name: String,
                                      lookup: Result<Dirent?, any Error>) async throws -> String? {
        try Task.checkCancellation()
        let src = try FileSource(root: root, relativePath: file.relativePath) // no links followed (236)
        switch lookup {
        case .success(nil):
            if file.size > 32 << 20 {
                return try await client.uploadByBlocks(repo, parentDir: dir, name: name, source: src, replace: false).name
            }
        case .failure(is CancellationError): throw CancellationError()
        default:
            // Only a confirmed miss can bypass validation. When lookup fails, preserve
            // local read errors ahead of the remote failure and never attempt a write.
            let want = try await ContentHasher().hashInBackground(src).fileID
            if try lookup.get()?.id == want { return nil }
        }
        try Task.checkCancellation()
        return try await client.upload(repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist).name
    }

    func makeDirs(_ path: String) async throws {
        var cur = ""
        for part in path.split(separator: "/") {
            cur += "/" + part
            if try await client.dirent(repo, path: cur) == nil { try await client.makeDirectory(repo, path: cur) }
        }
    }
}

/// When to write the import jobs file (review finding 69): at once when a job's state changes (started,
/// finished, failed, cancelled, removed), otherwise at most once per `interval`, with one write
/// scheduled at the end of the interval so the last progress is not lost.
public struct SaveThrottle: Sendable {
    public enum Decision: Equatable, Sendable { case now, later(Duration), alreadyScheduled }
    public let interval: Duration
    private var last: ContinuousClock.Instant?
    private var scheduled = false

    public init(interval: Duration = .seconds(1)) { self.interval = interval }

    public mutating func decide(stateChanged: Bool, now: ContinuousClock.Instant = .now) -> Decision {
        if stateChanged || last.map({ now - $0 >= interval }) ?? true { last = now; return .now }
        if scheduled { return .alreadyScheduled }
        scheduled = true
        return .later(interval - (now - last!))
    }

    /// The scheduled write ran.
    public mutating func flushed(now: ContinuousClock.Instant = .now) { scheduled = false; last = now }
}
