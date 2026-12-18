import Foundation
import Synchronization
@testable import SeafileCore

enum Fixtures {
    static var dir: URL { Bundle.module.url(forResource: "Fixtures", withExtension: nil)! }
    static func data(_ rel: String) throws -> Data { try Data(contentsOf: dir.appendingPathComponent(rel)) }
    static func manifest() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: data("manifest.json")) as! [String: Any]
    }
    static func commitID(_ label: String) throws -> ObjectID {
        let c = (try manifest()["commits"] as! [String: Any])[label] as! [String: Any]
        return ObjectID(c["id"] as! String)!
    }
    static func fsIDs() throws -> [ObjectID] {
        try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("fs").path).compactMap(ObjectID.init).sorted()
    }
}

/// Directory objects from the captured fixture store.
struct FixtureSource: DirectorySource {
    func directory(_ id: ObjectID) async throws -> Directory {
        guard case .directory(let d) = try FSObject.parse(Fixtures.data("fs/\(id.hex)"), verifying: id) else {
            throw FSObjectError.wrongType(1)
        }
        return d
    }
}

/// An in-memory content-addressed store for synthetic trees; ids are computed the way the server does.
final class MemoryStore: DirectorySource {
    private let dirs = Mutex<[ObjectID: Directory]>([:])

    func directory(_ id: ObjectID) async throws -> Directory {
        guard let d = dirs.withLock({ $0[id] }) else { throw FSObjectError.truncated }
        return d
    }

    /// Builds a tree from a description: "path" -> file content (String) or nil for an empty directory.
    func build(_ files: [String: String?]) -> ObjectID {
        final class Node { var children: [String: Node] = [:]; var content: String?; var isDir = true }
        let root = Node()
        for (path, content) in files {
            var n = root
            let parts = path.split(separator: "/").map(String.init)
            for (i, p) in parts.enumerated() {
                let child = n.children[p] ?? Node()
                n.children[p] = child
                n = child
                if i == parts.count - 1, let content { n.isDir = false; n.content = content }
            }
        }
        func store(_ n: Node) -> Dirent.ID {
            var entries: [Dirent] = []
            for (name, c) in n.children {
                if c.isDir {
                    entries.append(Dirent(id: store(c), mode: Dirent.directoryMode, mtime: 1, name: name))
                } else {
                    let body = Data(c.content!.utf8)
                    let blocks = body.isEmpty ? [] : [SHA1.objectID(body)]
                    let f = FSObject.file(FileObject(size: Int64(body.count), blockIDs: blocks))
                    entries.append(Dirent(id: f.computedID, mode: Dirent.fileMode, mtime: 1, name: name, modifier: "t@example.invalid", size: Int64(body.count)))
                }
            }
            let d = Directory(entries: seafileSorted(entries))
            let id = FSObject.directory(d).computedID
            dirs.withLock { $0[id] = d }
            return id
        }
        return store(root)
    }
}

extension Dirent { typealias ID = ObjectID }

/// Flattens a tree into path -> dirent (for property tests).
func flatten(_ src: any DirectorySource, _ root: ObjectID) async throws -> [String: Dirent] {
    var out: [String: Dirent] = [:]
    func walk(_ base: String, _ id: ObjectID) async throws {
        if id.isEmpty { return }
        for e in try await src.directory(id).entries {
            let p = base + "/" + e.name
            out[p] = e
            if e.isDirectory { try await walk(p, e.id) }
        }
    }
    try await walk("", root)
    return out
}

/// Applies a change list to a flattened tree, the way a File Provider client would update its item table.
func apply(_ changes: [TreeChange], to tree: [String: Dirent], newTree: [String: Dirent]) -> [String: Dirent] {
    var t = tree
    func removeSubtree(_ p: String) -> [String: Dirent] {
        var moved: [String: Dirent] = [:]
        for k in t.keys where k == p || k.hasPrefix(p + "/") { moved[k] = t.removeValue(forKey: k) }
        return moved
    }
    for c in changes {
        switch c {
        case .renamed(let from, let to, _, let new):
            let moved = removeSubtree(from)
            for (k, v) in moved { t[to + k.dropFirst(from.count)] = v }
            t[to] = new
        case .deleted(let p, _): _ = removeSubtree(p)
        case .added(let p, let e): t[p] = e
        case .modified(let p, _, let new): t[p] = new
        }
    }
    // Directory ids inside a renamed or modified subtree change without their own change record (the
    // Merkle ids roll up); compare everything except directory ids.
    for (k, v) in t where v.isDirectory { t[k]?.id = newTree[k]?.id ?? v.id }
    return t
}
