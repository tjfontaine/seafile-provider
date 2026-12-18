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

    public static func == (a: ImportPlan, b: ImportPlan) -> Bool {
        a.folders == b.folders && a.files == b.files && a.skipped.map(\.path) == b.skipped.map(\.path)
    }

    /// Walks `root` (not following symlinks out of it). Junk files and names Seafile can't store are skipped.
    public static func scan(_ root: URL) throws -> ImportPlan {
        var plan = ImportPlan(folders: [], files: [], skipped: [])
        let fm = FileManager.default
        func walk(_ dir: URL, _ rel: String) throws {
            let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
            for name in names {
                let r = rel.isEmpty ? nfc(name) : rel + "/" + nfc(name)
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

/// Runs an ImportPlan. One file at a time per runner (uploads are already parallel inside), optional
/// bandwidth cap, progress callback, resumable through `manifest`.
public actor ImportRunner {
    public struct Progress: Sendable, Equatable {
        public var filesDone: Int, filesTotal: Int, bytesDone: Int64, bytesTotal: Int64, skippedExisting: Int, failed: Int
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
        var p = Progress(filesDone: 0, filesTotal: plan.files.count, bytesDone: 0, bytesTotal: plan.totalBytes, skippedExisting: 0, failed: 0)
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
            let url = root.appendingPathComponent(f.relativePath)
            do {
                let src = try FileSource(url: url)
                let want = try ContentHasher().hash(src).fileID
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
                failures[f.relativePath] = String(describing: error)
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
