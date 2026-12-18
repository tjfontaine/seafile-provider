import Foundation

/// One entry of a Seafile directory object.
public struct Dirent: Hashable, Sendable {
    public var id: ObjectID
    public var mode: UInt32
    public var mtime: Int64
    public var name: String
    /// Only for regular files (repo version 1). Version 0 objects carry neither modifier nor size nor mtime.
    public var modifier: String?
    public var size: Int64?

    public init(id: ObjectID, mode: UInt32, mtime: Int64, name: String, modifier: String? = nil, size: Int64? = nil) {
        self.id = id; self.mode = mode; self.mtime = mtime; self.name = name; self.modifier = modifier; self.size = size
    }

    static let typeMask: UInt32 = 0o170000
    public var isDirectory: Bool { mode & Self.typeMask == 0o040000 }
    public var isRegularFile: Bool { mode & Self.typeMask == 0o100000 }

    /// Seafile's default modes: directories 0o40644 (16804), files 0o100644 (33188).
    public static let directoryMode: UInt32 = 0o40644
    public static let fileMode: UInt32 = 0o100644
}

public struct Directory: Hashable, Sendable {
    public var version: Int
    /// In the order the server stored them (Seafile sorts names descending, byte-wise).
    public var entries: [Dirent]

    public init(version: Int = 1, entries: [Dirent]) { self.version = version; self.entries = entries }

    public subscript(name: String) -> Dirent? { entries.first { $0.name == name } }
}

public struct FileObject: Hashable, Sendable {
    public var version: Int
    public var size: Int64
    public var blockIDs: [ObjectID]

    public init(version: Int = 1, size: Int64, blockIDs: [ObjectID]) {
        self.version = version; self.size = size; self.blockIDs = blockIDs
    }
}

public enum FSObject: Hashable, Sendable {
    case directory(Directory)
    case file(FileObject)
}

public enum FSObjectError: Error, Equatable {
    case badJSON(String)
    case wrongType(Int)
    case truncated
    case idMismatch(expected: ObjectID, actual: ObjectID)
}

/// Seafile metadata types (`SEAF_METADATA_TYPE_*`).
enum MetadataType: Int { case file = 1, link = 2, dir = 3 }

extension FSObject {
    /// Parses an fs object exactly as the server sends it (pack-fs) or stores it.
    /// Repo version 1 (every library on a current server): zlib-compressed JSON.
    /// Repo version 0 (libraries from servers before 3.0): uncompressed big-endian binary.
    /// With `verifying`, the object must hash to that id (v1: SHA-1 of the inflated JSON).
    public static func parse(_ raw: Data, repoVersion: Int = 1, verifying id: ObjectID? = nil) throws -> FSObject {
        if repoVersion == 0 { return try parseV0(raw) }
        let json = try Zlib.inflate(raw)
        if let id, !id.isEmpty {
            let actual = SHA1.objectID(json)
            guard actual == id else { throw FSObjectError.idMismatch(expected: id, actual: actual) }
        }
        return try parseV1JSON(json)
    }

    static func parseV1JSON(_ json: Data) throws -> FSObject {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw FSObjectError.badJSON("not a JSON object")
        }
        let type = (obj["type"] as? NSNumber)?.intValue ?? 0
        let version = (obj["version"] as? NSNumber)?.intValue ?? 1
        switch MetadataType(rawValue: type) {
        case .dir:
            guard let list = obj["dirents"] as? [[String: Any]] else { throw FSObjectError.badJSON("no dirents") }
            let entries = try list.map { d -> Dirent in
                guard let idS = d["id"] as? String, let id = ObjectID(idS),
                      let mode = (d["mode"] as? NSNumber)?.uint32Value,
                      let name = d["name"] as? String else { throw FSObjectError.badJSON("bad dirent") }
                return Dirent(id: id, mode: mode, mtime: (d["mtime"] as? NSNumber)?.int64Value ?? 0, name: name,
                              modifier: d["modifier"] as? String, size: (d["size"] as? NSNumber)?.int64Value)
            }
            return .directory(Directory(version: version, entries: entries))
        case .file:
            guard let ids = obj["block_ids"] as? [String] else { throw FSObjectError.badJSON("no block_ids") }
            let blocks = try ids.map { s -> ObjectID in
                guard let id = ObjectID(s) else { throw FSObjectError.badJSON("bad block id") }
                return id
            }
            guard let size = (obj["size"] as? NSNumber)?.int64Value, size >= 0 else { throw FSObjectError.badJSON("no size") }
            return .file(FileObject(version: version, size: size, blockIDs: blocks))
        default:
            throw FSObjectError.wrongType(type)
        }
    }

    static func parseV0(_ raw: Data) throws -> FSObject {
        var r = ByteReader(Array(raw))
        let type = Int(try r.u32())
        switch MetadataType(rawValue: type) {
        case .file:
            let size = try r.u64()
            guard r.remaining % 20 == 0 else { throw FSObjectError.truncated }
            var blocks: [ObjectID] = []
            while r.remaining > 0 { blocks.append(ObjectID(unchecked: try r.bytes(20).map { String(format: "%02x", $0) }.joined())) }
            return .file(FileObject(version: 0, size: Int64(bitPattern: size), blockIDs: blocks))
        case .dir:
            var entries: [Dirent] = []
            while r.remaining > 48 { // mode(4) + id(40) + name_len(4), as fs-mgr.c
                let mode = try r.u32()
                guard let id = ObjectID(String(decoding: try r.bytes(40), as: UTF8.self)) else { throw FSObjectError.badJSON("bad v0 id") }
                let n = Int(try r.u32())
                guard n <= r.remaining else { throw FSObjectError.truncated }
                entries.append(Dirent(id: id, mode: mode, mtime: 0, name: String(decoding: try r.bytes(n), as: UTF8.self)))
            }
            return .directory(Directory(version: 0, entries: entries))
        default:
            throw FSObjectError.wrongType(type)
        }
    }
}

struct ByteReader {
    let b: [UInt8]
    var i = 0
    init(_ b: [UInt8]) { self.b = b }
    var remaining: Int { b.count - i }
    mutating func bytes(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n <= remaining else { throw FSObjectError.truncated }
        defer { i += n }
        return b[i..<i + n]
    }
    mutating func u32() throws -> UInt32 { try bytes(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try bytes(8).reduce(0) { $0 << 8 | UInt64($1) } }
}

// MARK: - Canonical v1 encoding (what the server hashes)

extension FSObject {
    /// The exact JSON Seafile (C and Go servers) writes for a version 1 object: keys sorted, ", " and ": "
    /// separators, no HTML escaping. The object id is the SHA-1 of these bytes. Used to check our parser
    /// against real objects (round trip) and, later, to build fs objects ourselves.
    public func canonicalJSON() -> Data {
        var s = "{"
        switch self {
        case .directory(let d):
            s += "\"dirents\": ["
            s += d.entries.map { e in
                var f = "{\"id\": \"\(e.id.hex)\", \"mode\": \(e.mode), "
                if e.isRegularFile { f += "\"modifier\": \(jsonString(e.modifier ?? "")), " }
                f += "\"mtime\": \(e.mtime), \"name\": \(jsonString(e.name))"
                if e.isRegularFile { f += ", \"size\": \(e.size ?? 0)" }
                return f + "}"
            }.joined(separator: ", ")
            s += "], \"type\": 3, \"version\": \(d.version)"
        case .file(let f):
            s += "\"block_ids\": [" + f.blockIDs.map { "\"\($0.hex)\"" }.joined(separator: ", ") + "]"
            s += ", \"size\": \(f.size), \"type\": 1, \"version\": \(f.version)"
        }
        return Data((s + "}").utf8)
    }

    /// The id this object gets on the server. Empty directories and files are always `ObjectID.empty`.
    public var computedID: ObjectID {
        switch self {
        case .directory(let d) where d.entries.isEmpty: return .empty
        case .file(let f) where f.blockIDs.isEmpty: return .empty
        default: return SHA1.objectID(canonicalJSON())
        }
    }
}

/// JSON string as Go's encoder with HTML escaping off writes it (unverified for control characters
/// other than \n \r \t; names with those are rare and the server bytes stay authoritative).
func jsonString(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case "\u{2028}": out += "\\u2028"
        case "\u{2029}": out += "\\u2029"
        default:
            if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
        }
    }
    return out + "\""
}

/// Sorts entries the way Seafile stores them: by name, byte-wise descending.
public func seafileSorted(_ entries: [Dirent]) -> [Dirent] {
    entries.sorted { Array($1.name.utf8).lexicographicallyPrecedes(Array($0.name.utf8)) }
}
