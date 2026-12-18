import Foundation

// Finding 153 (P0): on a stock server, which has no expected_file_id at commit time (patch 0008), our
// version check and our commit are two requests. A version saved elsewhere between them was overwritten
// with no copy, no Needs a Look item and no notification. The file history API can't be trusted to show
// it: it scans a fixed number of commits, so a busy library returns nothing.
//
// After every update on such a server we read the commit chain instead. Walking back from the head, past
// the commits that hold our version, every distinct version of the file until the one we edited is a
// server edit our commit replaced. Each is committed again next to the file as a keep-both copy, named
// after the person who saved it and when (the same scheme as our own copies). Nothing is deleted. The
// copy is made from the existing file object, so its content is exactly theirs. It is idempotent: a
// version already in the folder under any name (a copy made before a crash, or the server's own
// SFConflict copy) is not copied again, and journal recovery runs it again before finishing the entry.

/// A server version our commit replaced.
public struct LostRevision: Sendable, Equatable {
    public var fileID: ObjectID
    public var ctime: Int64
    public var editor: String
}

extension OperationExecutor {
    /// The file id at `path` in the tree `root` (nil when there is no file there).
    static func fileID(atPath path: String, root: ObjectID, in source: RemoteDirectorySource) async throws -> ObjectID? {
        var dir = try await source.directory(root)
        let parts = path.split(separator: "/").map(String.init)
        for (i, p) in parts.enumerated() {
            guard let d = dir.entries.first(where: { nfc($0.name) == nfc(p) }) else { return nil }
            if i == parts.count - 1 { return d.isDirectory ? nil : d.id }
            guard d.isDirectory else { return nil }
            dir = try await source.directory(d.id)
        }
        return nil
    }

    /// Versions of `path` committed after `base` and replaced by `mine`, newest first. Follows first
    /// parents from the head for at most `maxCommits` commits.
    public func lostRevisions(_ repo: RepoID, path: String, mine: ObjectID, base: ObjectID, maxCommits: Int = 64) async throws -> [LostRevision] {
        let source = RemoteDirectorySource(client: client, repo: repo)
        var cur: ObjectID? = try await client.headCommitID(repo)
        var seenMine = false
        var out: [LostRevision] = []
        for _ in 0..<maxCommits {
            guard let id = cur else { break }
            let c = try await client.commit(repo, id)
            let f = try await Self.fileID(atPath: path, root: c.rootID, in: source)
            if !seenMine {
                // newer versions than ours (saved after us) are the current file, not lost
                if f == mine { seenMine = true }
            } else if f != mine {
                guard let f, f != base else { break } // reached the version we edited (or the file's start)
                if !out.contains(where: { $0.fileID == f }) {
                    out.append(LostRevision(fileID: f, ctime: c.ctime, editor: Self.editorName(c.creatorName)))
                }
            }
            cur = c.parentID
        }
        return seenMine ? out : []
    }

    /// The name part of an editor's address ("ann@example.org" -> "ann"); a copy's name is shown in Finder.
    static func editorName(_ creator: String) -> String {
        let n = creator.split(separator: "@").first.map(String.init) ?? creator
        return n.isEmpty ? "server" : n
    }

    /// Puts back every version our commit to `e.path` replaced (`mine` over `base`), next to the file.
    /// Returns the copies' paths, made now or already there.
    func rescueLost(_ e: JournalEntry, mine: ObjectID, base: ObjectID) async throws -> [String] {
        let lost = try await lostRevisions(e.repo, path: e.path, mine: mine, base: base)
        guard !lost.isEmpty else { return [] }
        let (dir, name) = Self.split(e.path)
        var paths: [String] = []
        for r in lost.reversed() { // oldest first
            let listing = try await client.listDirectory(e.repo, path: dir)
            if let there = listing.first(where: { $0.id == r.fileID && !$0.isDirectory }) {
                paths.append(Self.join(dir, there.name)); continue
            }
            let taken = Set(listing.map { nfc($0.name) })
            var n = namer; n.deviceName = r.editor
            let copy = n.copyName(for: name, at: Date(timeIntervalSince1970: TimeInterval(r.ctime)), taken: { taken.contains(nfc($0)) })
            try await restore(e.repo, file: r.fileID, dir: dir, name: copy)
            paths.append(Self.join(dir, copy))
        }
        return paths
    }
}

/// The server's own conflict copies: "<name> (SFConflict <user> <date>)<.ext>" (seafile-server's
/// gen_conflict_path). The original's name, or nil when this isn't one.
public enum SFConflictName {
    public static func originals(of name: String) -> [String] {
        guard let r = name.range(of: " (SFConflict ") , let close = name.range(of: ")", range: r.upperBound..<name.endIndex) else { return [] }
        let before = String(name[..<r.lowerBound]), after = String(name[close.upperBound...])
        // "a (SFConflict …).txt" was "a.txt"; a name that already ends in the extension
        // ("a.txt (SFConflict …).txt") was "a.txt"
        var out = [before + after]
        if !after.isEmpty, before.hasSuffix(after) { out.append(before) }
        return out
    }
}
