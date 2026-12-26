import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

public let NSFileProviderErrorDomain = "NSFileProviderErrorDomain"

public struct NSFileProviderItemIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public static let rootContainer = NSFileProviderItemIdentifier(rawValue: "NSFileProviderRootContainerItemIdentifier")
    public static let workingSet = NSFileProviderItemIdentifier(rawValue: "NSFileProviderWorkingSetContainerItemIdentifier")
    public static let trashContainer = NSFileProviderItemIdentifier(rawValue: "NSFileProviderTrashContainerItemIdentifier")
}

public struct NSFileProviderDomainIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct NSFileProviderExtensionActionIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// macOS 27: per-item folder enumeration policy (Apple docs: inherited, materializeEagerly, materializeLazily).
public enum NSFileProviderNamespacePolicy: Int, Sendable { case inherited = 0, materializeEagerly = 1, materializeLazily = 2 }

// not Sendable (Apple docs)
open class NSFileProviderDomain: NSObject {
    public init(identifier: NSFileProviderDomainIdentifier, displayName: String) { stub() }
    open var identifier: NSFileProviderDomainIdentifier { stub() }
    open var displayName: String { stub() }
    open var isHidden: Bool { get { stub() } set { stub() } }
    /// macOS 26.
    open var supportsStringSearchRequest: Bool { get { stub() } set { stub() } }
    /// macOS 13. On unless set off (the Mac's domain dump showed "syncTrash" by default; finding 75).
    open var supportsSyncingTrash: Bool { get { stub() } set { stub() } }
    /// macOS 11. Read from a domain returned by `NSFileProviderManager.domains()` (finding 73).
    open var userEnabled: Bool { stub() }
    /// macOS 11: disconnected by `NSFileProviderManager.disconnect(reason:options:)`.
    open var isDisconnected: Bool { stub() }
}

// not Sendable (Apple docs)
open class NSFileProviderManager: NSObject {
    public init?(for domain: NSFileProviderDomain) { stub() }
    open class func add(_ domain: NSFileProviderDomain) async throws { stub() }
    open class func remove(_ domain: NSFileProviderDomain) async throws { stub() }
    open class func remove(_ domain: NSFileProviderDomain, mode: DomainRemovalMode) async throws -> URL? { stub() }
    public enum DomainRemovalMode: Int, Sendable { case removeAll = 0, preserveDirtyUserData = 1, preserveDownloadedUserData = 2 }
    open class func domains() async throws -> [NSFileProviderDomain] { stub() }
    open func signalEnumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) async throws { stub() }
    open func signalErrorResolved(_ error: any Error) async throws { stub() }
    open func getUserVisibleURL(for itemIdentifier: NSFileProviderItemIdentifier) async throws -> URL { stub() }
    open class func identifierForUserVisibleFile(at url: URL) async throws -> (NSFileProviderItemIdentifier, NSFileProviderDomainIdentifier) { stub() }
    open func temporaryDirectoryURL() throws -> URL { stub() }
    open func reimportItems(below itemIdentifier: NSFileProviderItemIdentifier) async throws { stub() }
    /// macOS 11. The task must be suspended when registered (NSFileProviderManager.h).
    open func register(_ task: URLSessionTask, forItemWithIdentifier identifier: NSFileProviderItemIdentifier) async throws { stub() }
    open func enumeratorForPendingItems() -> any NSFileProviderPendingSetEnumerator { stub() }
    /// macOS 11: removes the local copy; recursive for a directory (Apple: evictItem(identifier:)).
    open func evictItem(identifier itemIdentifier: NSFileProviderItemIdentifier) async throws { stub() }
    /// macOS 11: "the user can continue to browse its content, but the extension no longer receives updates".
    open func disconnect(reason localizedReason: String, options: DisconnectionOptions = []) async throws { stub() }
    open func reconnect() async throws { stub() }
    public struct DisconnectionOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let temporary = Self(rawValue: 1 << 0)
    }
}

// not Sendable (Apple docs)
open class NSFileProviderRequest: NSObject {
    /// macOS 11: the program that asked (nil when unknown).
    open var requestingExecutable: URL? { stub() }
    open var isFileViewerRequest: Bool { stub() }
    open var isSystemRequest: Bool { stub() }
}

public struct NSFileProviderItemCapabilities: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let allowsReading = Self(rawValue: 1 << 0)
    public static let allowsWriting = Self(rawValue: 1 << 1)
    public static let allowsReparenting = Self(rawValue: 1 << 2)
    public static let allowsRenaming = Self(rawValue: 1 << 3)
    public static let allowsTrashing = Self(rawValue: 1 << 4)
    public static let allowsDeleting = Self(rawValue: 1 << 5)
    public static let allowsAddingSubItems = Self(rawValue: 1 << 1)
    public static let allowsContentEnumerating = Self(rawValue: 1 << 0)
    public static let allowsEvicting = Self(rawValue: 1 << 6)
    public static let allowsExcludingFromSync = Self(rawValue: 1 << 7)
}

public struct NSFileProviderFileSystemFlags: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let userExecutable = Self(rawValue: 1 << 0)
    public static let userReadable = Self(rawValue: 1 << 1)
    public static let userWritable = Self(rawValue: 1 << 2)
    public static let hidden = Self(rawValue: 1 << 3)
    public static let pathExtensionHidden = Self(rawValue: 1 << 4)
}

public enum NSFileProviderContentPolicy: Int, Sendable {
    case inherited = 0, downloadLazily = 1, downloadLazilyAndEvictOnRemoteUpdate = 2, downloadEagerlyAndKeepDownloaded = 3
}

public struct NSFileProviderItemFields: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let contents = Self(rawValue: 1 << 0)
    public static let filename = Self(rawValue: 1 << 1)
    public static let parentItemIdentifier = Self(rawValue: 1 << 2)
    public static let lastUsedDate = Self(rawValue: 1 << 3)
    public static let tagData = Self(rawValue: 1 << 4)
    public static let favoriteRank = Self(rawValue: 1 << 5)
    public static let creationDate = Self(rawValue: 1 << 6)
    public static let contentModificationDate = Self(rawValue: 1 << 7)
    public static let fileSystemFlags = Self(rawValue: 1 << 8)
    public static let extendedAttributes = Self(rawValue: 1 << 9)
    public static let typeAndCreator = Self(rawValue: 1 << 10)
}

public struct NSFileProviderCreateItemOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let mayAlreadyExist = Self(rawValue: 1 << 0)
    public static let deletionConflicted = Self(rawValue: 1 << 1)
}

public struct NSFileProviderModifyItemOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let mayAlreadyExist = Self(rawValue: 1 << 0)
    /// macOS 26.
    public static let failOnConflict = Self(rawValue: 1 << 1)
    /// macOS 26: an app asked for the upload to happen now (e.g. Save).
    public static let isImmediateUploadRequestByPresentingApplication = Self(rawValue: 1 << 2)
}

public struct NSFileProviderDeleteItemOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let recursive = Self(rawValue: 1 << 0)
}

public struct NSFileProviderFetchContentsOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let strictVersioning = Self(rawValue: 1 << 0)
}

public struct NSFileProviderMaterializationFlags: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let knownSparseRanges = Self(rawValue: 1 << 0)
}

// not Sendable (Apple docs)
open class NSFileProviderItemVersion: NSObject {
    public init(contentVersion: Data, metadataVersion: Data) { stub() }
    open var contentVersion: Data { stub() }
    open var metadataVersion: Data { stub() }
}

public struct NSFileProviderPage: RawRepresentable, Hashable, Sendable {
    public let rawValue: Data
    public init(rawValue: Data) { self.rawValue = rawValue }
    public init(_ rawValue: Data) { self.rawValue = rawValue }
    // Imported as NSData constants, not pages (Apple docs).
    nonisolated(unsafe) public static let initialPageSortedByDate = NSData(bytes: [0] as [UInt8], length: 1)
    nonisolated(unsafe) public static let initialPageSortedByName = NSData(bytes: [1] as [UInt8], length: 1)
}

public struct NSFileProviderSyncAnchor: RawRepresentable, Hashable, Sendable {
    public let rawValue: Data
    public init(rawValue: Data) { self.rawValue = rawValue }
    public init(_ rawValue: Data) { self.rawValue = rawValue }
}

/// Declarations follow Stubs/APPLE-DECLARATIONS.md (scripts/apple-decls.py). Objective-C optional requirements are modelled as protocol-extension defaults, so implementations
/// may provide them (as on the Mac) and callers reading them through the protocol get an optional.
public protocol NSFileProviderItemProtocol: NSObjectProtocol {
    var itemIdentifier: NSFileProviderItemIdentifier { get }
    var parentItemIdentifier: NSFileProviderItemIdentifier { get }
    var filename: String { get }
}
public typealias NSFileProviderItem = NSFileProviderItemProtocol

extension NSFileProviderItemProtocol {
    public var contentType: UTType? { nil }
    public var capabilities: NSFileProviderItemCapabilities? { nil }
    public var itemVersion: NSFileProviderItemVersion? { nil }
    public var documentSize: NSNumber?? { nil }
    public var contentModificationDate: Date?? { nil }
    public var creationDate: Date?? { nil }
    public var contentPolicy: NSFileProviderContentPolicy? { nil }
    public var namespacePolicy: NSFileProviderNamespacePolicy? { nil }
    public var isUploaded: Bool? { nil }
    public var isUploading: Bool? { nil }
    public var isShared: Bool? { nil }
    public var ownerNameComponents: PersonNameComponents?? { nil }
    public var userInfo: [AnyHashable: Any]?? { nil }
    public var lastUsedDate: Date?? { nil }
    public var tagData: Data?? { nil }
    public var extendedAttributes: [String: Data]? { nil }
    public var fileSystemFlags: NSFileProviderFileSystemFlags? { nil }
    // favoriteRank: Mac Catalyst only (APPLE-DECLARATIONS.md), so not declared here
}

public protocol NSFileProviderEnumerationObserver: NSObjectProtocol {
    func didEnumerate(_ updatedItems: [NSFileProviderItem])
    func finishEnumerating(upTo nextPage: NSFileProviderPage?)
    func finishEnumeratingWithError(_ error: any Error)
}

public protocol NSFileProviderChangeObserver: NSObjectProtocol {
    func didUpdate(_ updatedItems: [NSFileProviderItem])
    func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier])
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool)
    func finishEnumeratingWithError(_ error: any Error)
}

public protocol NSFileProviderEnumerator: NSObjectProtocol {
    func invalidate()
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage)
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor)
    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void)
}

public protocol NSFileProviderPendingSetEnumerator: NSFileProviderEnumerator {
    var domainVersion: NSFileProviderDomainVersion? { get }
    var refreshInterval: TimeInterval { get }
    var isMaximumSizeReached: Bool { get }
}
open class NSFileProviderDomainVersion: NSObject, @unchecked Sendable {}

public protocol NSFileProviderEnumerating: NSObjectProtocol {
    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator
}

public protocol NSFileProviderReplicatedExtension: NSFileProviderEnumerating {
    init(domain: NSFileProviderDomain)
    func invalidate()
    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void) -> Progress
    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void) -> Progress
    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void) -> Progress
    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void) -> Progress
    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping ((any Error)?) -> Void) -> Progress
}

public protocol NSFileProviderPartialContentFetching: NSObjectProtocol {
    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest, minimalRange requestedRange: NSRange, aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions,
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, (any Error)?) -> Void) -> Progress
}

public protocol NSFileProviderThumbnailing: NSObjectProtocol {
    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
                         completionHandler: @escaping ((any Error)?) -> Void) -> Progress
}

public protocol NSFileProviderCustomAction: NSObjectProtocol {
    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping ((any Error)?) -> Void) -> Progress
}

// macOS 26 search (Apple docs).
// not Sendable (Apple docs)
open class NSFileProviderStringSearchRequest: NSObject {
    open var query: String { stub() }
    open var desiredNumberOfResults: Int { stub() }
}
public protocol NSFileProviderSearchResult {
    var itemIdentifier: NSFileProviderItemIdentifier { get }
    var filename: String { get }
    var creationDate: Date? { get }
    var contentModificationDate: Date? { get }
    var lastUsedDate: Date? { get }
    var contentType: UTType { get }
    var documentSize: NSNumber? { get }
}
public protocol NSFileProviderSearchEnumerationObserver: NSObjectProtocol {
    func didEnumerate(_ searchResults: [any NSFileProviderSearchResult])
    func finishEnumerating(upTo nextPage: NSFileProviderPage?)
    func finishEnumeratingWithError(_ error: any Error)
    var maximumNumberOfResultsPerPage: Int { get }
}
public protocol NSFileProviderSearchEnumerator: NSObjectProtocol {
    func enumerateSearchResults(for observer: any NSFileProviderSearchEnumerationObserver, startingAt page: NSFileProviderPage?)
    func invalidate()
}
public protocol NSFileProviderSearching: NSObjectProtocol {
    func searchEnumerator(for request: NSFileProviderStringSearchRequest) -> any NSFileProviderSearchEnumerator
}

public struct NSFileProviderError: Error, Sendable {
    public enum Code: Int, Sendable {
        case notAuthenticated = -1000, filenameCollision = -1001, syncAnchorExpired = -1002 // pageExpired shares -1002 on the Mac
        case insufficientQuota = -1003, serverUnreachable = -1004, noSuchItem = -1005, deletionRejected = -1006
        case directoryNotEmpty = -1007, providerNotFound = -2001, cannotSynchronize = -2005
        /// macOS 12.3. (Raw value not documented; nothing here depends on it.)
        case versionNoLongerAvailable = -2006
        /// macOS 26. (Raw value not documented; nothing here depends on it.)
        case localVersionConflictingWithServer = -2010
        /// macOS 13. (Raw value not documented; nothing here depends on it.)
        case excludedFromSync = -2012
        /// The person has not turned the domain on (or turned it off) in System Settings (finding 73).
        case domainDisabled = -2011
        /// macOS 11.3: evictItem on an item without allowsEvicting (a pinned file; -2008 as a trial Mac
        /// logged it), one with local changes, or one with such a child. (The other two raw values aren't
        /// documented; nothing here depends on them.)
        case nonEvictable = -2008, nonEvictableChildren = -2102, unsyncedEdits = -2103
        public static var pageExpired: Code { .syncAnchorExpired }
    }
    public let code: Code
    public init(_ code: Code, userInfo: [String: Any] = [:]) { self.code = code }
}

extension FileManager {
    public func containerURL(forSecurityApplicationGroupIdentifier groupIdentifier: String) -> URL? { stub() }
}
