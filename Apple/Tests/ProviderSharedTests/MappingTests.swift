import Testing
@testable import ProviderShared

/// The translation layer between SeafileCore and FileProvider. Runs in Xcode on the Mac, and on Linux
/// against AppleStubs (only the value types are exercised there).
@Suite struct MappingTests {
    @Test func identifiersRoundTrip() {
        #expect(ItemID(NSFileProviderItemIdentifier.rootContainer) == .root)
        #expect(ItemID.root.fileProviderIdentifier == .rootContainer)
        #expect(ItemID(NSFileProviderItemIdentifier.trashContainer) == .trash)
        let i = ItemID.mint()
        #expect(ItemID(i.fileProviderIdentifier) == i)
    }

    @Test func capabilitiesAndFieldsMap() {
        let c = ItemCapabilities([.read, .write, .rename, .reparent, .delete, .evict]).fileProvider
        #expect(c.contains(.allowsReading) && c.contains(.allowsWriting) && c.contains(.allowsRenaming))
        #expect(c.contains(.allowsReparenting) && c.contains(.allowsDeleting))
        #expect(!ItemCapabilities([.read]).fileProvider.contains(.allowsDeleting))
        #expect(RootContainer.capabilities.fileProvider.contains(.allowsAddingSubItems))
        #expect(RootContainer.capabilities.fileProvider.contains(.allowsReading))
        #expect(RootContainer.capabilities.fileProvider.contains(.allowsContentEnumerating))
        // allowsEvicting is deprecated but still checked by evictItem and Finder's Remove Download (the
        // incident on a trial Mac): set for .evict by its value, 1 << 6, and only for it
        #expect(c.rawValue & (1 << 6) != 0)
        #expect(ItemCapabilities([.read, .write]).fileProvider.rawValue & (1 << 6) == 0)
        let f: NSFileProviderItemFields = [.contents, .filename, .parentItemIdentifier, .tagData]
        #expect(ItemFields(f) == [.contents, .filename, .parent, .tagData])
        #expect(ItemFields(f).fileProvider == f)
        #if os(macOS) || os(Linux)
        #expect(ContentPolicy.downloadEagerlyAndKeepDownloaded.fileProvider == .downloadEagerlyAndKeepDownloaded)
        #elseif os(iOS)
        #expect(ContentPolicy.downloadEagerlyAndKeepDownloaded.fileProvider == .downloadLazilyAndEvictOnRemoteUpdate)
        #endif
    }

    /// Finding 77b: libraries and every other item carry a modification and a creation date (the item's
    /// mtime); nil showed in Finder as 31 Dec 1969.
    @Test func f77b_everyItemHasDates() {
        let t = Date(timeIntervalSince1970: 1_797_548_640)
        for kind in [ProviderItem.Kind.library, .folder, .file] {
            let p = ProviderItem(id: kind == .library ? .library(RepoID("0f0e0d0c-0b0a-4908-8706-050403020100")!) : .mint(), parent: .root,
                                 filename: "x", kind: kind, size: 0, mtime: t, contentVersion: Data(), metadataVersion: Data(),
                                 readOnly: false, pinned: false, hasLocalChanges: false,
                                 repo: RepoID("0f0e0d0c-0b0a-4908-8706-050403020100"), path: kind == .library ? "/" : "/x", fileID: nil)
            let item = FileProviderItem(p)
            #expect(item.contentModificationDate == t)
            #expect(item.creationDate == t)
        }
    }

    @Test func sharedLibraryIndicators() {
        let repo = RepoID("0f0e0d0c-0b0a-4908-8706-050403020100")!
        let t = Date(timeIntervalSince1970: 1_797_548_640)
        let owned = FileProviderItem(ProviderItem(
            id: .library(repo), parent: .root, filename: "Personal", kind: .library, size: 0, mtime: t,
            contentVersion: Data(), metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false,
            repo: repo, path: "/", fileID: nil, isOwned: true, ownerName: "Alice Smith"
        ))
        #expect(owned.isShared == false)
        #expect(owned.ownerNameComponents == nil)

        let sharedNamed = FileProviderItem(ProviderItem(
            id: .library(repo), parent: .root, filename: "Team Docs", kind: .library, size: 0, mtime: t,
            contentVersion: Data(), metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false,
            repo: repo, path: "/", fileID: nil, isOwned: false, ownerName: "Alice Smith"
        ))
        #expect(sharedNamed.isShared == true)
        #expect(sharedNamed.ownerNameComponents != nil)
        #if !os(Linux)
        #expect(sharedNamed.ownerNameComponents?.givenName == "Alice")
        #expect(sharedNamed.ownerNameComponents?.familyName == "Smith")
        #else
        #expect(sharedNamed.ownerNameComponents?.nickname == "Alice Smith")
        #endif

        let sharedEmail = FileProviderItem(ProviderItem(
            id: .library(repo), parent: .root, filename: "Shared", kind: .library, size: 0, mtime: t,
            contentVersion: Data(), metadataVersion: Data(), readOnly: true, pinned: false, hasLocalChanges: false,
            repo: repo, path: "/", fileID: nil, isOwned: false, ownerName: "bob@example.com"
        ))
        #expect(sharedEmail.isShared == true)
        #expect(sharedEmail.ownerNameComponents?.nickname == "bob@example.com")

        let sharedNoOwner = FileProviderItem(ProviderItem(
            id: .library(repo), parent: .root, filename: "Group", kind: .library, size: 0, mtime: t,
            contentVersion: Data(), metadataVersion: Data(), readOnly: true, pinned: false, hasLocalChanges: false,
            repo: repo, path: "/", fileID: nil, isOwned: false, ownerName: "   "
        ))
        #expect(sharedNoOwner.isShared == true)
        #expect(sharedNoOwner.ownerNameComponents == nil)
    }

    #if !os(Linux)
    @Test func errorsMapToFileProviderCodes() {
        let e = ProviderErrorMapping.nsError(SeafileError.unauthorized)
        #expect(e.domain == NSFileProviderErrorDomain && e.code == NSFileProviderError.Code.notAuthenticated.rawValue)
        let ro = ProviderErrorMapping.nsError(EngineError.notAllowed("Docs is read-only"))
        #expect(ro.domain == NSCocoaErrorDomain && ro.code == NSFileWriteNoPermissionError)
        // a cancellation is reported as one, not as an unreachable server (review finding 30)
        let c = ProviderErrorMapping.nsError(CancellationError())
        #expect(c.domain == NSCocoaErrorDomain && c.code == NSUserCancelledError)
        // paused: never serverUnreachable, which holds every read of the domain (081c225: an open timed
        // out). A held write is retried per item; a refused fetch fails at once. A full disk: out of space.
        let p = ProviderErrorMapping.nsError(EngineError.paused)
        #expect(p.domain == NSFileProviderErrorDomain && p.code == NSFileProviderError.Code.cannotSynchronize.rawValue)
        let pf = ProviderErrorMapping.nsError(EngineError.pausedFetch)
        #expect(pf.domain == NSCocoaErrorDomain && pf.code == NSFileReadUnknownError)
        let d = ProviderErrorMapping.nsError(EngineError.lowDiskSpace)
        #expect(d.domain == NSCocoaErrorDomain && d.code == NSFileWriteOutOfSpaceError)
    }

    @Test func itemAttributes() {
        let p = ProviderItem(id: .mint(), parent: .root, filename: "photo.jpg", kind: .file, size: 42, mtime: Date(timeIntervalSince1970: 1),
                             contentVersion: Data("abc".utf8), metadataVersion: Data("m".utf8), readOnly: false, pinned: true,
                             hasLocalChanges: false, repo: RepoID("0f0e0d0c-0b0a-4908-8706-050403020100"), path: "/photo.jpg", fileID: nil)
        let item = FileProviderItem(p)
        #expect(item.contentType.conforms(to: .image))
        #expect(item.documentSize == 42)
        #if os(macOS) || os(Linux)
        #expect(item.contentPolicy == .downloadEagerlyAndKeepDownloaded)
        #elseif os(iOS)
        #expect(item.contentPolicy == .downloadLazilyAndEvictOnRemoteUpdate)
        #endif
        #expect(item.itemVersion.contentVersion == Data("abc".utf8))
    }
    #endif
}
