import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The quarantine attribute for fetched files (review findings 24, 79). Setting it through
/// `URLResourceValues.quarantineProperties` needs LaunchServices' events database, which the sandboxed
/// extension cannot open (the Mac logged "Operation not permitted"), and failed silently. So the value
/// is written directly, and the item also carries it in `extendedAttributes`, which the system sets on
/// the file it materializes (Apple: "The system sets extended attributes on dataless files").
///
/// Value format, "flags;hex-seconds;agent;uuid": "0081" is the flag macOS itself sets on a file that
/// arrived from elsewhere and has not been approved (AirDrop; "00c1" once cleared; H. Oakley, "Ventura has
/// changed app quarantine with a new xattr", eclecticlight.co, 2023-03-13). The time and uuid come from
/// the item (its mtime and id), so the value is the same in every enumeration and never looks like a
/// change (review finding 78).
public enum QuarantineAttribute {
    public static let name = "com.apple.quarantine"
    public static let agent = "Seafile"
    public static let flags = "0081"

    public static func value(itemID: ItemID, mtime: Date) -> String {
        let secs = UInt32(clamping: Int64(max(0, mtime.timeIntervalSince1970)))
        return "\(flags);\(String(secs, radix: 16));\(agent);\(stableUUID(itemID.raw))"
    }

    /// A UUID-shaped string derived from the item id (SHA-1, uppercase like the system's).
    static func stableUUID(_ s: String) -> String {
        let h = Hex.encode(Data(SHA1.digest(Data(s.utf8)).prefix(16))).uppercased()
        let c = Array(h)
        return [c[0..<8], c[8..<12], c[12..<16], c[16..<20], c[20..<32]].map { String($0) }.joined(separator: "-")
    }

    public static func isWellFormed(_ v: String) -> Bool {
        let p = v.split(separator: ";", omittingEmptySubsequences: false)
        return p.count == 4 && p[0].count == 4 && UInt16(p[0], radix: 16) != nil && UInt32(p[1], radix: 16) != nil && !p[2].isEmpty && p[3].count == 36
    }
}

public enum XAttr {
    /// Sets an extended attribute; returns errno on failure (0 on success).
    @discardableResult
    public static func set(_ path: String, name: String, value: Data) -> Int32 {
        #if canImport(Darwin)
        let r = value.withUnsafeBytes { b in setxattr(path, name, b.baseAddress, b.count, 0, 0) }
        return r == 0 ? 0 : errno
        #else
        return ENOTSUP // the Mac is the only place this runs; Glibc's module has no sys/xattr
        #endif
    }

    public static func get(_ path: String, name: String) -> Data? {
        #if canImport(Darwin)
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = getxattr(path, name, &buf, buf.count, 0, 0)
        return n < 0 ? nil : Data(buf.prefix(n))
        #else
        return nil
        #endif
    }
}

/// Unix permission bits for the item as the system writes them (NSFileProviderFileSystemFlags; review
/// finding 80). Only the owner's bits exist there; group and other bits are the system's choice.
public struct FileSystemFlags: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let userReadable = FileSystemFlags(rawValue: 1 << 0)
    public static let userWritable = FileSystemFlags(rawValue: 1 << 1)
    public static let userExecutable = FileSystemFlags(rawValue: 1 << 2)
}

extension ProviderItem {
    /// Files read and write (Seafile keeps no exec bit), folders also traversable; read-only libraries
    /// are not writable.
    public var fileSystemFlags: FileSystemFlags {
        var f: FileSystemFlags = [.userReadable]
        if !readOnly { f.insert(.userWritable) }
        if kind != .file { f.insert(.userExecutable) }
        return f
    }

    /// Extended attributes the system sets on the file: the quarantine, for files.
    public var extendedAttributes: [String: Data] {
        kind == .file ? [QuarantineAttribute.name: Data(QuarantineAttribute.value(itemID: id, mtime: mtime).utf8)] : [:]
    }
}
