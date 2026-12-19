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

/// Runs an ImportPlan. One file at a time per runner (uploads are already parallel inside), optional
/// bandwidth cap, progress callback, resumable through `manifest`.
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
        for f in plan.files {
            try Task.checkCancellation()
            defer { progress?(p) }
            if done.contains(f.relativePath) { p.filesDone += 1; p.bytesDone += f.size; continue }
            do {
                let src = try FileSource(root: root, relativePath: f.relativePath) // no links followed (236)
                // off this actor, and stopped by a cancel (review finding 65)
                let want = try await ContentHasher().hashInBackground(src).fileID
                let path = remote(f.relativePath)
                if let have = try await client.dirent(repo, path: path) {
                    if have.id == want { p.skippedExisting += 1 }
                    else {
                        // a different file already has this name: keep both, never overwrite on import
                        let (dir, name) = OperationExecutor.split(path)
                        _ = try await client.upload(repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist)
                    }
                } else {
                    let (dir, name) = OperationExecutor.split(path)
                    if f.size > 32 << 20 {
                        _ = try await client.uploadByBlocks(repo, parentDir: dir, name: name, source: src)
                    } else {
                        _ = try await client.upload(repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist)
                    }
                }
                done.insert(f.relativePath)
                p.filesDone += 1; p.bytesDone += f.size
                if p.filesDone % 20 == 0 { saveManifest() }
            } catch is CancellationError {
                saveManifest(); throw CancellationError()
            } catch {
                failures[f.relativePath] = Redact.error(error)
                p.failed += 1
            }
        }
        saveManifest()
        return p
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
