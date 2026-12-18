import Foundation

/// Reads directory objects by id (from a cache, the server, or a test fixture).
public protocol DirectorySource: Sendable {
    func directory(_ id: ObjectID) async throws -> Directory
}

/// One change between two library trees. Paths are library-relative, "/"-separated, starting with "/".
public enum TreeChange: Hashable, Sendable {
    case added(path: String, entry: Dirent)
    /// For a directory this covers its whole subtree.
    case deleted(path: String, entry: Dirent)
    /// Content or metadata (mtime, mode, size) changed in place. Directories are reported only when their
    /// own dirent metadata changed, not when something inside them did.
    case modified(path: String, old: Dirent, new: Dirent)
    /// Same object moved and/or renamed (a directory with its subtree). `new` may differ in mtime.
    case renamed(from: String, to: String, old: Dirent, new: Dirent)
}

public struct TreeDiffOptions: Sendable {
    /// How many entries inside deleted directories we list to find files moved out of them.
    public var deletedSubtreeBudget = 20_000
    public init() {}
}

/// Diffs two root directory ids. Descends only into directories whose id changed (Merkle tree), so the
/// cost follows the size of the change, not the library. Renames and moves are found the way Seafile's
/// own diff finds them: a deleted and an added entry with the same non-empty object id.
public struct TreeDiff: Sendable {
    let source: any DirectorySource
    let options: TreeDiffOptions

    public init(source: any DirectorySource, options: TreeDiffOptions = .init()) {
        self.source = source
        self.options = options
    }

    struct Side { var path: String; var entry: Dirent; var underRoot: String? } // underRoot: inside an expanded dir

    public func diff(old: ObjectID?, new: ObjectID) async throws -> [TreeChange] {
        var adds: [Side] = [], dels: [Side] = [], mods: [TreeChange] = []
        var budget = options.deletedSubtreeBudget
        try await walk("", old ?? .empty, new, &adds, &dels, &mods, &budget)
        return pair(adds: adds, dels: dels, mods: mods)
    }

    /// A directory's entries, without the ones whose names are unsafe to show (review finding 20):
    /// such an entry is never added, so it is never seen at all. The same filter applies to both sides
    /// of every diff, so it cannot turn into a delete either.
    private func dir(_ id: ObjectID) async throws -> Directory {
        guard !id.isEmpty else { return Directory(entries: []) }
        let d = try await source.directory(id)
        guard d.entries.contains(where: { NameRules.serverProblem($0.name) != nil }) else { return d }
        return Directory(entries: d.entries.filter { NameRules.serverProblem($0.name) == nil })
    }

    private func walk(_ base: String, _ oldID: ObjectID, _ newID: ObjectID,
                      _ adds: inout [Side], _ dels: inout [Side], _ mods: inout [TreeChange], _ budget: inout Int) async throws {
        if oldID == newID { return }
        let o = try await dir(oldID), n = try await dir(newID)
        var oldBy: [String: Dirent] = [:]
        for e in o.entries { oldBy[e.name] = e }
        var newBy: [String: Dirent] = [:]
        for e in n.entries { newBy[e.name] = e }
        for name in Set(oldBy.keys).union(newBy.keys).sorted() {
            let p = base + "/" + name
            switch (oldBy[name], newBy[name]) {
            case let (nil, ne?):
                adds.append(Side(path: p, entry: ne, underRoot: nil))
                if ne.isDirectory { try await expand(p, ne.id, root: p, into: &adds, budget: nil) }
            case let (oe?, nil):
                dels.append(Side(path: p, entry: oe, underRoot: nil))
                if oe.isDirectory { try await expandBudgeted(p, oe.id, root: p, into: &dels, budget: &budget) }
            case let (oe?, ne?):
                if oe.isDirectory != ne.isDirectory {
                    dels.append(Side(path: p, entry: oe, underRoot: nil))
                    if oe.isDirectory { try await expandBudgeted(p, oe.id, root: p, into: &dels, budget: &budget) }
                    adds.append(Side(path: p, entry: ne, underRoot: nil))
                    if ne.isDirectory { try await expand(p, ne.id, root: p, into: &adds, budget: nil) }
                } else if oe.isDirectory {
                    if oe.mode != ne.mode || oe.mtime != ne.mtime { mods.append(.modified(path: p, old: oe, new: ne)) }
                    try await walk(p, oe.id, ne.id, &adds, &dels, &mods, &budget)
                } else if oe != ne {
                    mods.append(.modified(path: p, old: oe, new: ne))
                }
            case (nil, nil):
                break
            }
        }
    }

    private func expand(_ base: String, _ id: ObjectID, root: String, into out: inout [Side], budget: Int?) async throws {
        for e in try await dir(id).entries.sorted(by: { $0.name < $1.name }) {
            let p = base + "/" + e.name
            out.append(Side(path: p, entry: e, underRoot: root))
            if e.isDirectory { try await expand(p, e.id, root: root, into: &out, budget: nil) }
        }
    }

    private func expandBudgeted(_ base: String, _ id: ObjectID, root: String, into out: inout [Side], budget: inout Int) async throws {
        guard budget > 0 else { return }
        for e in try await dir(id).entries.sorted(by: { $0.name < $1.name }) {
            guard budget > 0 else { return }
            budget -= 1
            let p = base + "/" + e.name
            out.append(Side(path: p, entry: e, underRoot: root))
            if e.isDirectory { try await expandBudgeted(p, e.id, root: root, into: &out, budget: &budget) }
        }
    }

    private func pair(adds: [Side], dels: [Side], mods: [TreeChange]) -> [TreeChange] {
        func key(_ s: Side) -> String? {
            s.entry.id.isEmpty ? nil : (s.entry.isDirectory ? "d" : "f") + s.entry.id.hex + ":" + String(s.entry.size ?? -1)
        }
        var addsBy: [String: [Int]] = [:], delsBy: [String: [Int]] = [:]
        for (i, a) in adds.enumerated() { if let k = key(a) { addsBy[k, default: []].append(i) } }
        for (i, d) in dels.enumerated() { if let k = key(d) { delsBy[k, default: []].append(i) } }
        var addPaired = Set<Int>(), delPaired = Set<Int>()
        var renames: [(Int, Int)] = []
        func name(_ p: String) -> Substring { p[p.index(after: p.lastIndex(of: "/")!)...] }
        func parent(_ p: String) -> Substring { p[..<p.lastIndex(of: "/")!] }
        // Directories first (outermost first), so a moved folder carries its subtree.
        func depth(_ k: String) -> Int { addsBy[k]!.map { adds[$0].path.count(where: { $0 == "/" }) }.min()! }
        let keys = addsBy.keys.sorted { ($0.first == "d" ? 0 : 1, depth($0), $0) < ($1.first == "d" ? 0 : 1, depth($1), $1) }
        for k in keys {
            guard let ds = delsBy[k] else { continue }
            var a = addsBy[k]!.filter { !addPaired.contains($0) && !covered(adds[$0], addPaired, adds) }
            var d = ds.filter { !delPaired.contains($0) && !covered(dels[$0], delPaired, dels) }
            a.sort { adds[$0].path.count < adds[$1].path.count }
            for rule in 0..<3 {
                for ai in a where !addPaired.contains(ai) {
                    let cands = d.filter { di in
                        !delPaired.contains(di) && (rule == 0 ? name(dels[di].path) == name(adds[ai].path)
                                                    : rule == 1 ? parent(dels[di].path) == parent(adds[ai].path) : true)
                    }
                    // rule 2 (anywhere) only when it is unambiguous on both sides
                    let open = a.filter { !addPaired.contains($0) }
                    if cands.count == 1 && (rule < 2 || open.count == 1) {
                        renames.append((cands[0], ai)); delPaired.insert(cands[0]); addPaired.insert(ai)
                    }
                }
            }
            d.removeAll { delPaired.contains($0) }
            a.removeAll { addPaired.contains($0) }
        }
        var out: [TreeChange] = []
        var renamedDirs: [(String, String)] = []
        for (di, ai) in renames.sorted(by: { adds[$0.1].path < adds[$1.1].path }) {
            out.append(.renamed(from: dels[di].path, to: adds[ai].path, old: dels[di].entry, new: adds[ai].entry))
            if adds[ai].entry.isDirectory { renamedDirs.append((dels[di].path, adds[ai].path)) }
        }
        let pairedAddDirs = renamedDirs.map(\.1), pairedDelDirs = renamedDirs.map(\.0)
        for (i, a) in adds.enumerated() where !addPaired.contains(i) {
            // children of a renamed directory came along with it
            if pairedAddDirs.contains(where: { a.path.hasPrefix($0 + "/") }) { continue }
            out.append(.added(path: a.path, entry: a.entry))
        }
        out += mods
        for (i, d) in dels.enumerated() where !delPaired.contains(i) {
            if d.underRoot != nil { continue } // covered by the deleted (or renamed) directory above it
            if pairedDelDirs.contains(where: { d.path.hasPrefix($0 + "/") }) { continue }
            out.append(.deleted(path: d.path, entry: d.entry))
        }
        return out
    }

    /// True when an ancestor of `s` is already paired as a directory rename (its subtree moved with it).
    private func covered(_ s: Side, _ paired: Set<Int>, _ all: [Side]) -> Bool {
        paired.contains { all[$0].entry.isDirectory && s.path.hasPrefix(all[$0].path + "/") }
    }
}
