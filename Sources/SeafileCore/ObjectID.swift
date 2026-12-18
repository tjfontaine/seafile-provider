import Foundation

/// A Seafile object id: 40 lowercase hex characters (SHA-1). Commits, fs objects and blocks all use it.
public struct ObjectID: Hashable, Sendable, Comparable, CustomStringConvertible, Codable {
    public let hex: String

    /// The id Seafile uses for an empty file and for an empty directory.
    public static let empty = ObjectID(unchecked: String(repeating: "0", count: 40))

    public init?(_ s: String) {
        guard s.utf8.count == 40, s.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            return nil
        }
        hex = s
    }

    init(unchecked: String) { hex = unchecked }

    public var isEmpty: Bool { self == .empty }
    public var description: String { hex }
    public static func < (a: ObjectID, b: ObjectID) -> Bool { a.hex < b.hex }

    public init(from decoder: any Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let id = ObjectID(s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad object id"))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(hex)
    }
}

/// A Seafile library (repo) id: a lowercase UUID string, 36 characters.
public struct RepoID: Hashable, Sendable, CustomStringConvertible, Codable {
    public let value: String

    public init?(_ s: String) {
        let u = Array(s.utf8)
        guard u.count == 36 else { return nil }
        for (i, c) in u.enumerated() {
            if [8, 13, 18, 23].contains(i) {
                guard c == UInt8(ascii: "-") else { return nil }
            } else {
                guard (c >= 48 && c <= 57) || (c >= 97 && c <= 102) else { return nil }
            }
        }
        value = s
    }

    public var description: String { value }

    public init(from decoder: any Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let id = RepoID(s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad repo id"))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}
