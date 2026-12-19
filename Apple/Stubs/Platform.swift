import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

// MARK: UniformTypeIdentifiers

public struct UTType: Hashable, Sendable {
    public let identifier: String
    public init?(filenameExtension: String) { stub() }
    public init?(filenameExtension: String, conformingTo supertype: UTType) { stub() }
    public init?(_ identifier: String) { stub() }
    init(id: String) { identifier = id }
    public func conforms(to type: UTType) -> Bool { stub() }
    public static let item = UTType(id: "public.item")
    public static let data = UTType(id: "public.data")
    public static let folder = UTType(id: "public.folder")
    public static let directory = UTType(id: "public.directory")
    public static let package = UTType(id: "com.apple.package")
    public static let symbolicLink = UTType(id: "public.symlink")
}

// MARK: os

public struct OSLogPrivacy: Sendable {
    public static let `public` = OSLogPrivacy()
    public static let `private` = OSLogPrivacy()
    public static let auto = OSLogPrivacy()
}

public struct OSLogMessage: ExpressibleByStringInterpolation, Sendable {
    public struct StringInterpolation: StringInterpolationProtocol {
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) {}
        public mutating func appendInterpolation<T>(_ value: @autoclosure @escaping () -> T, privacy: OSLogPrivacy = .auto) {}
    }
    public init(stringLiteral value: String) {}
    public init(stringInterpolation: StringInterpolation) {}
}

public struct Logger: Sendable {
    public init(subsystem: String, category: String) {}
    public func debug(_ message: OSLogMessage) {}
    public func info(_ message: OSLogMessage) {}
    public func notice(_ message: OSLogMessage) {}
    public func warning(_ message: OSLogMessage) {}
    public func error(_ message: OSLogMessage) {}
    public func fault(_ message: OSLogMessage) {}
}

// MARK: Security

public typealias OSStatus = Int32
public typealias CFString = String
public typealias CFDictionary = [String: Any]
public typealias CFTypeRef = AnyObject
public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let kSecClass: CFString = "class"
public let kSecClassGenericPassword: CFString = "genp"
public let kSecAttrService: CFString = "svce"
public let kSecAttrAccount: CFString = "acct"
public let kSecAttrAccessGroup: CFString = "agrp"
public let kSecAttrAccessible: CFString = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock: CFString = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: CFString = "cku"
public let kSecUseDataProtectionKeychain: CFString = "nleg"
public let kSecValueData: CFString = "v_Data"
public let kSecReturnData: CFString = "r_Data"
public let kSecMatchLimit: CFString = "m_Limit"
public let kSecMatchLimitOne: CFString = "m_LimitOne"
public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { stub() }
public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { stub() }
public func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus { stub() }
public func SecItemDelete(_ query: CFDictionary) -> OSStatus { stub() }

// MARK: CoreServices (Launch Services quarantine keys)

public let kLSQuarantineAgentNameKey: CFString = "LSQuarantineAgentName"
public let kLSQuarantineTypeKey: CFString = "LSQuarantineType"
public let kLSQuarantineTypeOtherDownload: CFString = "LSQuarantineTypeOtherDownload"

// MARK: Foundation bits that exist only on Apple platforms

// URLResourceValues.quarantineProperties: swift-corelibs-foundation declares it too (no stub needed).

extension URL {
    public struct BookmarkCreationOptionsStub: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let withSecurityScope = Self(rawValue: 1 << 11)
    }
    public struct BookmarkResolutionOptionsStub: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let withSecurityScope = Self(rawValue: 1 << 10)
    }
    public func bookmarkData(options: BookmarkCreationOptionsStub, includingResourceValuesForKeys keys: Set<URLResourceKey>?, relativeTo url: URL?) throws -> Data { stub() }
    public init(resolvingBookmarkData data: Data, options: BookmarkResolutionOptionsStub, relativeTo url: URL?, bookmarkDataIsStale: inout Bool) throws { stub() }
    public func startAccessingSecurityScopedResource() -> Bool { stub() }
    public func stopAccessingSecurityScopedResource() { stub() }
}
