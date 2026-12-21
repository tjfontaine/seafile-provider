import Foundation

/// Pairs a tree diff with what the server's id log says happened (finding 186, ADR-001).
///
/// The tree diff stays the authority on what is in the library: every path, kind and object id comes
/// from it. The log only decides identity: which item that is now at a path was which item before.
/// The diff pairs renames by object id, so it cannot see a file that was renamed and edited in one
/// commit, a folder that was moved while its contents changed, or a long gap; and it can pair two
/// different files that happen to have the same content. Where the log has positive evidence, it wins;
/// where it says nothing about a path (an item the server has no id for, a step it has not processed),
/// the diff's own answer stands, which is exactly what a stock server gets.
public enum FileIDPairing {
    /// The log entries of one commit, in log order.
    public struct Step: Sendable, Equatable {
        public var commit: ObjectID?
        public var changes: [FileIDChange]
        public init(commit: ObjectID?, changes: [FileIDChange]) { self.commit = commit; self.changes = changes }
    }

    /// Consecutive entries with the same commit id, in log order.
    public static func steps(_ changes: [FileIDChange]) -> [Step] {
        var out: [Step] = []
        for c in changes {
            if let last = out.last, last.commit == c.commitID { out[out.count - 1].changes.append(c) }
            else { out.append(Step(commit: c.commitID, changes: [c])) }
        }
        return out
    }

    /// What the identity map holds before the batch.
    public struct Known: Sendable {
        /// Whether the recorded item at a path is a folder (nil: nothing recorded there).
        public var kind: @Sendable (String) -> Bool?
        /// The recorded paths below a folder, at any depth.
        public var below: @Sendable (String) -> [String]
        /// Whether the server's id of the recorded item at a path is known (learned from the log or a
        /// listing). nil: not asked, treated as known (finding 244).
        public var hasServerID: (@Sendable (String) -> Bool)?
        public init(kind: @escaping @Sendable (String) -> Bool?, below: @escaping @Sendable (String) -> [String],
                    hasServerID: (@Sendable (String) -> Bool)? = nil) {
            self.kind = kind; self.below = below; self.hasServerID = hasServerID
        }
        public static let none = Known(kind: { _ in nil }, below: { _ in [] })
    }

    public struct Result: Sendable, Equatable {
        public var changes: [TreeChange]
        /// Renames and moves the log found that the diff did not.
        public var paired = 0
        /// Renames the diff made that the log says are different items.
        public var split = 0
    }

    enum Origin: Equatable { case untouched, new, from(String) }

    static func under(_ p: String, _ a: String) -> Bool { p == a || p.hasPrefix(a + "/") }
    static func depth(_ p: String) -> Int { p.utf8.count(where: { $0 == UInt8(ascii: "/") }) }

    /// Where the item now at `path` was before the batch, walking the steps backwards: the deepest
    /// move or add that covers the path decides each step (a move carries everything inside it).
    static func origin(_ path: String, _ log: [Step]) -> Origin {
        var p = nfc(path), touched = false
        for s in log.reversed() {
            var best: (len: Int, from: String?)?
            for e in s.changes {
                guard let to = e.path.map(nfc), to != "/", under(p, to) else { continue }
                let len = to.utf8.count
                switch e.op {
                case .move:
                    guard let fr = e.oldPath.map(nfc), best == nil || len > best!.len else { continue }
                    best = (len, fr + p.dropFirst(to.count))
                case .add:
                    guard best == nil || len > best!.len else { continue }
                    best = (len, nil)
                default: continue
                }
            }
            guard let b = best else { continue }
            guard let f = b.from else { return .new }
            touched = true
            p = f
        }
        return touched ? .from(p) : .untouched
    }

    public static func rewrite(_ changes: [TreeChange], log: [Step], known: Known = .none) -> Result {
        guard log.contains(where: { $0.changes.contains { $0.op == .move || $0.op == .add } }) else { return Result(changes: changes) }
        var adds: [(String, Dirent)] = [], renames: [(String, String, Dirent, Dirent)] = [], mods: [TreeChange] = [], dels: [(String, Dirent)] = []
        for c in changes {
            switch c {
            case .added(let p, let e): adds.append((p, e))
            case .renamed(let f, let t, let o, let n): renames.append((f, t, o, n))
            case .modified: mods.append(c)
            case .deleted(let p, let e): dels.append((p, e))
            }
        }
        struct Side { var path: String; var entry: Dirent; var tdFrom: String?; var tdOld: Dirent? }
        var sides = adds.map { Side(path: $0.0, entry: $0.1) } + renames.map { Side(path: $0.1, entry: $0.3, tdFrom: $0.0, tdOld: $0.2) }
        sides.sort { (depth($0.path), $0.path) < (depth($1.path), $1.path) }
        var delBy: [String: (String, Dirent)] = [:]
        for d in dels where delBy[nfc(d.0)] == nil { delBy[nfc(d.0)] = d }
        var sourceBy: [String: (String, Dirent)] = [:]
        for r in renames { sourceBy[nfc(r.0)] = (r.0, r.2) }
        /// The diff says nothing is at `x` any more: deleted, renamed away, or inside a deleted folder.
        func gone(_ x: String) -> Bool {
            if delBy[x] != nil || sourceBy[x] != nil { return true }
            var a = x
            while let i = a.lastIndex(of: "/"), i != a.startIndex {
                a = String(a[..<i])
                if delBy[a] != nil { return true }
            }
            return false
        }
        func kindOf(_ x: String) -> Bool? { known.kind(x) ?? delBy[x]?.1.isDirectory ?? sourceBy[x]?.1.isDirectory }

        enum Decision { case keep, add, rename(String), inPlace }
        var decision = [Decision](repeating: .keep, count: sides.count)
        var claimed: [String: Int] = [:]
        var folderMoves: [(from: String, to: String, side: Int)] = []
        var result = Result(changes: [])
        // what the log has evidence for, outermost first, so a moved folder is decided before what is in it
        for (i, s) in sides.enumerated() {
            let y = nfc(s.path)
            switch origin(s.path, log) {
            case .untouched: continue
            case .new:
                // Never split a directory content-rename whose children weren't included in `changes`
                // (TreeDiff drops children of paired directory renames): doing so emits an empty
                // destination folder and deletes the source subtree, silently hiding every file inside.
                if s.entry.isDirectory, let f = s.tdFrom,
                   (!known.below(f).isEmpty || !s.entry.id.isEmpty),
                   !sides.contains(where: { let sy = nfc($0.path); return sy != y && under(sy, y) }) {
                    continue
                }
                // The log calls it new. That splits the diff's content rename only when the log could have
                // known the source: an item whose id we never learned (made and renamed inside one span
                // the server's log took in one go) leaves the diff's answer standing (finding 244).
                if let f = s.tdFrom, let has = known.hasServerID, !has(nfc(f)) { continue }
                decision[i] = .add
            case .from(let x):
                if x == y { continue }
                if let fm = folderMoves.last(where: { y != $0.to && under(y, $0.to) }), x == fm.from + y.dropFirst(fm.to.count) {
                    // came along with its folder, which is paired above: stays the same item, in place
                    if claimed[x] == nil { decision[i] = .inPlace; claimed[x] = i }
                    continue
                }
                // only an item we know, of the same kind, that the diff says is no longer where it was
                guard gone(x), claimed[x] == nil, kindOf(x) == s.entry.isDirectory else { continue }
                decision[i] = .rename(x); claimed[x] = i
                if s.entry.isDirectory { folderMoves.append((x, y, i)) }
            }
        }
        // the diff's own renames stand where the log has nothing against them
        var released: [(String, Dirent)] = []
        for (i, s) in sides.enumerated() {
            guard let f = s.tdFrom else { continue }
            let x = nfc(f)
            if case .keep = decision[i] {
                if claimed[x] == nil { claimed[x] = i; continue }
                decision[i] = .add // the log gave its source to another item
            }
            if claimed[x] == nil { released.append((f, s.tdOld ?? s.entry)) }
            result.split += 1
        }
        var early: [TreeChange] = [], late: [TreeChange] = [], outRenames: [(String, TreeChange)] = [], outAdds: [TreeChange] = [], inPlace: [TreeChange] = []
        for (i, s) in sides.enumerated() {
            switch decision[i] {
            case .keep:
                if let f = s.tdFrom { outRenames.append((f, .renamed(from: f, to: s.path, old: s.tdOld ?? s.entry, new: s.entry))) }
                else { outAdds.append(.added(path: s.path, entry: s.entry)) }
            case .add:
                outAdds.append(.added(path: s.path, entry: s.entry))
            case .rename(let x):
                let from = delBy[x]?.0 ?? sourceBy[x]?.0 ?? x
                let old = delBy[x]?.1 ?? sourceBy[x]?.1 ?? s.entry
                outRenames.append((from, .renamed(from: from, to: s.path, old: old, new: s.entry)))
                result.paired += 1
            case .inPlace:
                inPlace.append(.modified(path: s.path, old: s.entry, new: s.entry))
            }
        }
        // what a paired folder held that is in it no more: deleted (or gone where the diff alone knows)
        let claimedKeys = Array(claimed.keys)
        // folders the diff itself renamed carry their whole subtree unchanged
        let intact = sides.indices.compactMap { i in sides[i].tdFrom.flatMap { sides[i].entry.isDirectory && claimed[nfc($0)] == i ? nfc($0) : nil } }
        for fm in folderMoves {
            let fromRaw = delBy[fm.from]?.0 ?? sourceBy[fm.from]?.0 ?? fm.from
            let toRaw = sides[fm.side].path
            var emitted: [String] = []
            for p in known.below(fromRaw).sorted(by: { depth($0) < depth($1) }) {
                let pn = nfc(p)
                guard claimed[pn] == nil, !emitted.contains(where: { under(pn, $0) }), !intact.contains(where: { under(pn, $0) }) else { continue }
                // folders claimed inside a moved folder are matched by key, so no prefix test is needed here
                guard folderMoves.allSatisfy({ $0.from != pn }) else { continue }
                let entry = Dirent(id: .empty, mode: (kindOf(pn) ?? false) ? Dirent.directoryMode : Dirent.fileMode, mtime: 0, name: "")
                if claimedKeys.contains(where: { $0 != pn && under($0, pn) }) {
                    // something inside it moved on: it leaves after the renames, from where the folder took it
                    late.append(.deleted(path: toRaw + p.dropFirst(fromRaw.count), entry: entry))
                } else {
                    early.append(.deleted(path: p, entry: entry))
                }
                emitted.append(pn)
            }
        }
        var outDels: [TreeChange] = []
        for d in dels where claimed[nfc(d.0)] == nil { outDels.append(.deleted(path: d.0, entry: d.1)) }
        for r in released { outDels.append(.deleted(path: r.0, entry: r.1)) }
        // deepest source first: an item moved out of a moved folder leaves before the folder goes
        let orderedRenames = outRenames.enumerated().sorted { (-depth($0.element.0), $0.offset) < (-depth($1.element.0), $1.offset) }.map(\.element.1)
        result.changes = early + orderedRenames + outAdds + mods + inPlace + late + outDels
        return result
    }
}
