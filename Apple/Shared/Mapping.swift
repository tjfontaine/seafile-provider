// Translation between SeafileCore's platform-neutral answers and FileProvider types. No decisions here:
// those are in SeafileCore/ProviderPolicy.swift (tested on Linux).

extension ItemID {
    public init(_ id: NSFileProviderItemIdentifier) {
        switch id {
        case .rootContainer: self = .root
        case .trashContainer: self = .trash
        default: self = ItemID(raw: id.rawValue)
        }
    }

    public var fileProviderIdentifier: NSFileProviderItemIdentifier {
        switch self {
        case .root: return .rootContainer
        case .trash: return .trashContainer
        default: return NSFileProviderItemIdentifier(rawValue: raw)
        }
    }
}

extension ItemCapabilities {
    public var fileProvider: NSFileProviderItemCapabilities {
        var c: NSFileProviderItemCapabilities = []
        if contains(.read) { c.insert(.allowsReading) }
        if contains(.write) { c.insert(.allowsWriting) }
        if contains(.reparent) { c.insert(.allowsReparenting) }
        if contains(.rename) { c.insert(.allowsRenaming) }
        if contains(.trash) { c.insert(.allowsTrashing) }
        if contains(.delete) { c.insert(.allowsDeleting) }
        if contains(.addSubItems) { c.insert(.allowsAddingSubItems) }
        if contains(.enumerate) { c.insert(.allowsContentEnumerating) }
        // allowsEvicting is deprecated since macOS 13, but the system still checks it: evictItem "throws
        // [nonEvictable] when you attempt to evict an item that doesn't have the allowsEvicting capability"
        // (Apple: NSFileProviderError.Code.nonEvictable). Without it no item could be evicted, and Finder
        // offered no Remove Download (a trial Mac, macOS 26.6). Set by its value (NSFileProviderItem.h:
        // 1 << 6), so the deprecated name raises no warning.
        if contains(.evict) { c.insert(Self.allowsEvictingBit) }
        return c
    }
}

extension ItemCapabilities {
    /// NSFileProviderItemCapabilitiesAllowsEvicting.
    static let allowsEvictingBit = NSFileProviderItemCapabilities(rawValue: 1 << 6)
}

extension ContentPolicy {
    public var fileProvider: NSFileProviderContentPolicy {
        #if os(macOS) || os(Linux)
        switch self {
        case .inherited: .inherited
        case .downloadLazily: .downloadLazily
        case .downloadEagerlyAndKeepDownloaded: .downloadEagerlyAndKeepDownloaded
        }
        #elseif os(iOS)
        // iOS FileProvider only exposes .inherited and .downloadLazilyAndEvictOnRemoteUpdate
        // (downloadLazily and downloadEagerlyAndKeepDownloaded are macOS-only).
        switch self {
        case .inherited: .inherited
        case .downloadLazily, .downloadEagerlyAndKeepDownloaded: .downloadLazilyAndEvictOnRemoteUpdate
        }
        #endif
    }
}

@available(macOS 27.0, iOS 27.0, *)
extension NamespacePolicy {
    /// `NSFileProviderNamespacePolicy` (macOS 27; case names per Apple docs). macOS 26 lists every folder as it always has.
    public var fileProvider: NSFileProviderNamespacePolicy {
        switch self {
        case .inherited: .inherited
        case .materializeEagerly: .materializeEagerly
        case .materializeLazily: .materializeLazily
        }
    }
}

extension ItemFields {
    public init(_ f: NSFileProviderItemFields) {
        var s: ItemFields = []
        if f.contains(.contents) { s.insert(.contents) }
        if f.contains(.filename) { s.insert(.filename) }
        if f.contains(.parentItemIdentifier) { s.insert(.parent) }
        if f.contains(.contentModificationDate) { s.insert(.contentModificationDate) }
        if f.contains(.creationDate) { s.insert(.creationDate) }
        if f.contains(.lastUsedDate) { s.insert(.lastUsedDate) }
        if f.contains(.tagData) { s.insert(.tagData) }
        if f.contains(.favoriteRank) { s.insert(.favoriteRank) }
        if f.contains(.extendedAttributes) { s.insert(.extendedAttributes) }
        if f.contains(.fileSystemFlags) { s.insert(.fileSystemFlags) }
        if f.contains(.typeAndCreator) { s.insert(.typeAndCreator) }
        self = s
    }

    public var fileProvider: NSFileProviderItemFields {
        var f: NSFileProviderItemFields = []
        if contains(.contents) { f.insert(.contents) }
        if contains(.filename) { f.insert(.filename) }
        if contains(.parent) { f.insert(.parentItemIdentifier) }
        if contains(.contentModificationDate) { f.insert(.contentModificationDate) }
        if contains(.creationDate) { f.insert(.creationDate) }
        if contains(.lastUsedDate) { f.insert(.lastUsedDate) }
        if contains(.tagData) { f.insert(.tagData) }
        if contains(.favoriteRank) { f.insert(.favoriteRank) }
        if contains(.extendedAttributes) { f.insert(.extendedAttributes) }
        if contains(.fileSystemFlags) { f.insert(.fileSystemFlags) }
        if contains(.typeAndCreator) { f.insert(.typeAndCreator) }
        return f
    }
}

public enum ProviderErrorMapping {
    public static func nsError(_ error: any Error) -> NSError {
        let kind = ProviderErrors.classify(error)
        // every error we hand the system is logged once with its kind, domain, code and our case name in
        // the clear; the message (URLs, names, tokens) stays private (review finding 74)
        if kind == .paused || kind == .pausedFetch {
            // a fixed sentence, no names: public (Mac results for 5ddf70f showed "<private>")
            AppGroup.log.notice("to system: \(kind.name, privacy: .public) \(Redact.code(error), privacy: .public): \(kind == .paused ? PermissionText.paused : PermissionText.pausedFetch, privacy: .public)")
        } else if kind != .userCancelled {
            AppGroup.log.error("to system: \(kind.name, privacy: .public) \(Redact.code(error), privacy: .public): \(Redact.error(error), privacy: .private)")
        }
        return nsError(kind, underlying: error)
    }

    public static func nsError(_ kind: ProviderErrorKind, underlying: (any Error)? = nil) -> NSError {
        var info: [String: Any] = [:]
        if let underlying { info[NSUnderlyingErrorKey] = underlying as NSError }
        switch kind {
        case .notAuthenticated: return NSFileProviderError(.notAuthenticated, userInfo: info) as NSError
        case .serverUnreachable: return NSFileProviderError(.serverUnreachable, userInfo: info) as NSError
        // paused in the menu, a write that couldn't be answered early (a package's tree): this item stays
        // pending and is tried again, as for cannotSynchronize. Not serverUnreachable: that holds every
        // request of the domain, reads included, until signalErrorResolved (081c225: an open timed out)
        case .paused:
            info[NSLocalizedDescriptionKey] = PermissionText.paused
            return NSFileProviderError(.cannotSynchronize, userInfo: info) as NSError
        // paused: a bulk or system download refused at once. A plain Cocoa read error, not serverUnreachable,
        // which holds every read of the domain until signalErrorResolved (081c225: an open hung 9 s and
        // timed out); the system asks again after Resume's working-set signal
        // Finder showed only "error -36" for it (5ddf70f); the reason and suggestion keys are set too in
        // case a presenter reads them, and the app's once-per-pause notification says it in any case
        case .pausedFetch:
            info[NSLocalizedDescriptionKey] = PermissionText.pausedFetch
            info[NSLocalizedFailureReasonErrorKey] = "Seafile is paused."
            info[NSLocalizedRecoverySuggestionErrorKey] = "Choose Resume Syncing in the Seafile menu, or open the file again."
            return NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: info)
        // Apple: NSFileWriteOutOfSpaceError, "the write failed because of lack of disk space"
        case .outOfSpace:
            info[NSLocalizedDescriptionKey] = PermissionText.lowDiskSpace
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: info)
        case .noSuchItem: return NSFileProviderError(.noSuchItem, userInfo: info) as NSError
        case .filenameCollision: return NSFileProviderError(.filenameCollision, userInfo: info) as NSError
        case .insufficientQuota: return NSFileProviderError(.insufficientQuota, userInfo: info) as NSError
        case .serverVersionConflict: return NSFileProviderError(.localVersionConflictingWithServer, userInfo: info) as NSError
        case .directoryNotEmpty: return NSFileProviderError(.directoryNotEmpty, userInfo: info) as NSError
        #if os(macOS) || os(Linux)
        case .versionNoLongerAvailable: return NSFileProviderError(.versionNoLongerAvailable, userInfo: info) as NSError
        #elseif os(iOS)
        case .versionNoLongerAvailable: return NSFileProviderError(.cannotSynchronize, userInfo: info) as NSError
        #endif
        // the item stays on this Mac, with no error badge (review finding 42)
        case .excludedFromSync: return NSFileProviderError(.excludedFromSync, userInfo: info) as NSError
        case .versionMismatch, .cannotSynchronize: return NSFileProviderError(.cannotSynchronize, userInfo: info) as NSError
        // VERIFY-ON-MAC (handoff VERIFY 20): the system treats NSUserCancelledError as "stopped", with no badge.
        case .userCancelled: return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError, userInfo: info)
        case .readOnly, .notAllowed, .encryptedLibrary:
            info[NSLocalizedDescriptionKey] = description(kind)
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: info)
        }
    }

    static func description(_ k: ProviderErrorKind) -> String {
        switch k {
        // what to do, not only what happened (finding 134)
        case .readOnly: PermissionText.readOnly
        case .notAllowed(let why): why
        case .encryptedLibrary: PermissionText.encrypted
        default: "\(k)"
        }
    }
}

// NSFileProviderSearchResult is declared here, in the module that owns the type, rather than as a
// retroactive conformance in the extension (Xcode 27 warning, Mac bring-up A3).
/// One item as the system sees it.
public final class FileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    public let item: ProviderItem

    public init(_ item: ProviderItem) { self.item = item }

    public var itemIdentifier: NSFileProviderItemIdentifier { item.id.fileProviderIdentifier }
    public var parentItemIdentifier: NSFileProviderItemIdentifier { item.parent.fileProviderIdentifier }
    public var filename: String { item.filename }
    /// A name macOS shows as a package (finding 198), the one rule for the item's type and for the
    /// engine, which then keeps what is inside a package out of every listing (finding 257).
    public static func isPackageName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let t = UTType(filenameExtension: ext, conformingTo: .directory) else { return false }
        return t.conforms(to: .package)
    }

    public var contentType: UTType {
        let ext = (item.filename as NSString).pathExtension
        if item.isDirectory {
            // a server folder named like a package (.rtfd, .pages, .band...) is shown as that package, as on
            // a local disk (finding 198); every other directory is a folder
            // the engine's decision (259): a folder the system made as one stays public.folder
            if item.isPackage, let t = UTType(filenameExtension: ext, conformingTo: .directory), t.conforms(to: .package) { return t }
            return .folder
        }
        return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
    }
    public var capabilities: NSFileProviderItemCapabilities { item.capabilities.fileProvider }
    public var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: item.contentVersion.isEmpty ? Data("0".utf8) : item.contentVersion,
                                  metadataVersion: item.metadataVersion.isEmpty ? Data("0".utf8) : item.metadataVersion)
    }
    public var documentSize: NSNumber? { item.isDirectory ? nil : NSNumber(value: item.size) }
    /// Every item has a date, libraries included: Finder shows a nil date as 31 Dec 1969 (finding 77b).
    /// Seafile keeps no creation time, so the creation date is the modification date (never the epoch).
    public var contentModificationDate: Date? { item.mtime }
    public var creationDate: Date? { item.mtime }
    /// Kept on this Mac (Seafile has nowhere to store them), so what Finder sets reads back (finding 46).
    /// `favoriteRank` has no item property on macOS (Mac Catalyst only): that field stays "handled".
    public var lastUsedDate: Date? { item.lastUsedDate }
    public var tagData: Data? { item.tagData }
    /// The quarantine for files (finding 79): the system sets these on the file it materializes. The
    /// value is the same in every enumeration (from the item's id and mtime).
    public var extendedAttributes: [String: Data] { item.extendedAttributes }
    /// Owner read/write for files, plus execute (traverse) for folders (finding 80).
    public var fileSystemFlags: NSFileProviderFileSystemFlags {
        var f: NSFileProviderFileSystemFlags = []
        if item.fileSystemFlags.contains(.userReadable) { f.insert(.userReadable) }
        if item.fileSystemFlags.contains(.userWritable) { f.insert(.userWritable) }
        if item.fileSystemFlags.contains(.userExecutable) { f.insert(.userExecutable) }
        return f
    }
    public var contentPolicy: NSFileProviderContentPolicy { item.contentPolicy.fileProvider }
    /// macOS 27 / iOS 27: lazy listing for libraries, eager for pinned folders. VERIFY-ON-MAC: Finder behaviour.
    @available(macOS 27.0, iOS 27.0, *)
    public var namespacePolicy: NSFileProviderNamespacePolicy { item.namespacePolicy.fileProvider }
    public var isUploaded: Bool { !item.hasLocalChanges }
    public var isUploading: Bool { item.hasLocalChanges }
    public var isShared: Bool { item.kind == .library && !item.isOwned }
    public var ownerNameComponents: PersonNameComponents? {
        guard isShared, let raw = item.ownerName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        #if !os(Linux)
        if !raw.contains("@"), let parsed = PersonNameComponentsFormatter().personNameComponents(from: raw),
           parsed.givenName != nil || parsed.familyName != nil || parsed.nickname != nil {
            return parsed
        }
        #endif
        var components = PersonNameComponents()
        components.nickname = raw
        return components
    }
    /// Read by the custom-action activation rules in the extension's Info.plist.
    public var userInfo: [AnyHashable: Any]? {
        ["pinned": item.pinned, "kind": "\(item.kind)", "readOnly": item.readOnly, "keptCopy": item.keptCopy]
    }
}

/// Wraps a value that crosses into a Task when the SDK doesn't mark it Sendable (completion handlers,
/// observers). Each wrapped value is used from one task only.
public struct Unchecked<T>: @unchecked Sendable {
    public let value: T
    public init(_ value: T) { self.value = value }
}

#if os(macOS) || os(Linux)
extension FileProviderItem: NSFileProviderSearchResult {}
#endif
