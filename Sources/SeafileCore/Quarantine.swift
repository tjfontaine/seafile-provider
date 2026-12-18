import Foundation

/// The quarantine attribute for fetched files (review findings 24, 79, 79b). The extension's Info.plist
/// sets `LSFileQuarantineEnabled` (Apple: "whether the files this app creates are quarantined by
/// default"), so every temp file it writes is quarantined by the system itself. Writing the attribute
/// with setxattr failed with EPERM on every fetch (Mac re-test, finding 79b) and is gone; the item also
/// carries the value in `extendedAttributes`, for a dataless file the system materializes.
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
