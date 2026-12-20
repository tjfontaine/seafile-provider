import Foundation

/// Packages (.rtfd, .pages, .band, a Photos library: directories macOS shows as one document) as the
/// system hands them over (finding 250, Mac VERIFY 133). They are documents: createItem and modifyItem
/// come with a contents URL that is the package directory itself, and no createItem for what is inside
/// (Apple DTS: "file" in the header means "file in the user experience sense, not at the file system
/// level"; fetchContents answers a reconstructed directory URL). The server keeps a package as a folder
/// with its files, so the client puts the tree there and reads it back from there. Before this, the
/// staged copy was dropped after making an empty folder: the server got empty folders and the contents
/// were lost without a trace.
public enum PackageTree {
    /// Folders and regular files below `root`, relative ("a/b.txt"), symbolic links and anything else
    /// skipped (never followed), folders parents first.
    public static func scan(_ root: URL) throws -> (dirs: [String], files: [String]) {
        var dirs: [String] = [], files: [String] = []
        var queue = [""]
        while let rel = queue.popLast() {
            let here = rel.isEmpty ? root : root.appendingPathComponent(rel)
            for name in try FileManager.default.contentsOfDirectory(atPath: here.path).sorted() {
                // local-only names (.DS_Store and the like) are never sent (P0)
                if NameRules.isJunk(name) { continue }
                let r = rel.isEmpty ? name : rel + "/" + name
                // attributesOfItem does not follow a link at the last component
                let type = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(r).path)[.type] as? FileAttributeType
                if type == .typeDirectory { dirs.append(r); queue.append(r) }
                else if type == .typeRegular { files.append(r) }
            }
        }
        return (dirs.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }, files)
    }

    /// Whether a staged body is a package (a directory) rather than a file.
    /// Names macOS shows as packages, for Linux and tests; the extension sets the engine's rule from
    /// UTType (conforms to com.apple.package), the same rule its items' content type follows.
    public static let knownExtensions: Set<String> = ["rtfd", "pages", "numbers", "key", "band", "logicx", "photoslibrary",
                                                       "imovielibrary", "fcpbundle", "app", "bundle", "framework", "plugin", "xcodeproj",
                                                       "playground", "scriptd", "pkg", "mpkg", "lproj"]
    public static func defaultIsPackageName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && knownExtensions.contains(ext)
    }

    public static func isPackage(_ staged: String?) -> Bool {
        guard let staged else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: staged, isDirectory: &isDir) && isDir.boolValue
    }
}

extension OperationExecutor {
    /// Makes the server folder at `path` hold the package at `local`: folders made, files uploaded where
    /// the server's differ (an update names the version it replaces), and with `prune` what the package
    /// no longer has goes to the library trash. Resumable: a re-run sends only what is still missing.
    /// `prune` false (a create): a file the server has that differs is not replaced but refused (conflict),
    /// and nothing in the way is removed, so a re-run never writes over or removes anything but what this
    /// create sent.
    func putPackage(_ repo: RepoID, path: String, local: URL, prune: Bool) async throws -> Dirent? {
        let (dirs, files) = try PackageTree.scan(local)
        let server = try await client.subtreeByFolders(repo, path: path)
        func at(_ rel: String) -> String { Self.join(path, rel) }
        for d in dirs where server[d]?.isDirectory != true {
            if let f = server[d], !f.isDirectory {
                guard prune else { throw SeafileError.conflict(serverFileID: f.id) } // a create removes nothing
                try await client.delete(repo, path: at(d), isDirectory: false)
            }
            try await client.makeDirectory(repo, path: at(d))
        }
        for f in files {
            let src = try FileSource(root: local, relativePath: f)
            let id = try await ContentHasher().hashInBackground(src).fileID
            let (dir, name) = Self.split(at(f))
            if let s = server[f] {
                if s.isDirectory {
                    guard prune else { throw SeafileError.conflict(serverFileID: s.id) } // a create removes nothing
                    try await client.delete(repo, path: at(f), isDirectory: true)
                }
                else if s.id == id { continue }
                else if !prune { throw SeafileError.conflict(serverFileID: s.id) }
                else { _ = try await client.upload(repo, parentDir: dir, name: name, source: src, precondition: .expectFileID(s.id)); continue }
            }
            _ = try await client.upload(repo, parentDir: dir, name: name, source: src, precondition: .mustNotExist)
        }
        if prune {
            let keep = Set(dirs + files)
            // what has a local-only name on the server is never removed for being absent here (P0)
            let gone = server.filter { !keep.contains($0.key) && !$0.key.split(separator: "/").contains { NameRules.isJunk(String($0)) } }
            // only the topmost of what goes: a folder that goes takes what is in it
            func underGone(_ rel: String) -> Bool {
                var parts = rel.split(separator: "/").map(String.init); parts.removeLast()
                var prefix = ""
                for p in parts { prefix = prefix.isEmpty ? p : prefix + "/" + p; if gone[prefix] != nil { return true } }
                return false
            }
            for (rel, d) in gone where !underGone(rel) {
                try await client.delete(repo, path: at(rel), isDirectory: d.isDirectory)
            }
        }
        return try await client.dirent(repo, path: path)
    }
}

extension OperationExecutor {
    /// A new package (createDirectory with a staged directory): its folder, made or kept beside what holds
    /// the name, then its tree. A re-run (attempts > 1) or an empty folder at the name continues there.
    func createPackage(_ e: JournalEntry, _ ctx: Context, local: URL) async throws -> WriteOutcome {
        let (dir, name) = Self.split(e.path)
        if let d = try await client.dirent(e.repo, path: e.path, ignoringCase: ctx.caseInsensitive) {
            var ours = false
            if d.isDirectory { ours = e.attempts > 1 ? true : try await client.listDirectory(e.repo, path: Self.join(dir, d.name)).isEmpty }
            if ours {
                let p = Self.join(dir, d.name)
                return .done(path: p, entry: try await putPackage(e.repo, path: p, local: local, prune: false))
            }
            let copy = Self.join(dir, try await freeName(e.repo, dir: dir, for: name, ignoringCase: ctx.caseInsensitive))
            try await client.makeDirectory(e.repo, path: copy)
            return .keptBoth(serverEntry: d, copyPath: copy, copyEntry: try await putPackage(e.repo, path: copy, local: local, prune: false))
        }
        try await ensureFolders(e.repo, dir)
        try await client.makeDirectory(e.repo, path: e.path)
        return .done(path: e.path, entry: try await putPackage(e.repo, path: e.path, local: local, prune: false))
    }
}

extension SyncEngine {
    /// A package item's contents, read back into the directory `url` (fetchContents for a package,
    /// finding 250): its folders and files as the server holds them.
    public func fetchPackage(_ id: ItemID, to url: URL, asker: FetchAsker = .person, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> ProviderItem {
        let admitted = try await admitFetch(whole: true, asker: asker)
        let r = try record(id)
        guard r.entry.isDirectory else { throw EngineError.notAllowed("not a package") }
        let tree = try await client.subtreeByFolders(r.repo, path: r.path)
        // an empty server folder is never handed over as the package: the system put it in place of a
        // full local one (finding 257, Mac VERIFY 133 rerun)
        guard tree.values.contains(where: { !$0.isDirectory }) else {
            await diagnostics.log(.warning, "fetch", "\(r.path): package fetch refused: nothing in it on the server",
                                  public: "package fetch of \(id.raw) refused: its server folder has no files")
            throw EngineError.notAllowed("This package has no files on the server yet, so the copy on this Mac is kept.")
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for (rel, d) in tree.sorted(by: { $0.key.count < $1.key.count }) where d.isDirectory {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(rel), withIntermediateDirectories: true)
            }
            for (rel, d) in tree where !d.isDirectory {
                try Task.checkCancellation()
                let dest = url.appendingPathComponent(rel)
                let layout = try await BlockReader(client: client, repo: r.repo).layout(file: d.id)
                _ = FileManager.default.createFile(atPath: dest.path, contents: nil)
                let h = try FileHandle(forWritingTo: dest)
                defer { try? h.close() }
                try h.truncate(atOffset: UInt64(layout.size))
                let writer = BlockFileWriter(handle: h)
                let client = self.client
                try await guardedDownload(size: layout.size, to: url, admitted: admitted) { written in
                    try await BlockReader(client: client, repo: r.repo).fetch(layout, blocks: 0..<layout.blockIDs.count) { i, data in
                        try await writer.write(data, at: layout.start(ofBlock: i))
                        progress?(Int64(data.count))
                        try await written(Int64(data.count))
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url) // a half-built package is nobody's
            throw error
        }
        await diagnostics.log(.info, "fetch", "\(r.path): package, \(tree.count) entries", public: "package fetched: \(tree.count) entries")
        return providerItem(r)
    }
}
