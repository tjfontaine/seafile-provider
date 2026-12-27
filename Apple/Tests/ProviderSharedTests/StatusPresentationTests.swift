import Foundation
import Testing
import SeafileCore
#if canImport(AppKit)
import AppKit
#endif
@testable import ProviderShared

@Suite struct StatusPresentationTests {
    @Test func unknownPendingIsNotAGreenCheck() {
        let s = StatusSnapshot(accountID: "a", state: .upToDate).shown(serverUnreachable: false, systemPending: nil)
        #expect(StatusPresentation.shortLine(s, signedOut: false) == "Can’t verify pending changes")
        #expect(StatusPresentation.accountState(s, signedOut: false) == .cantSync)
    }

    @Test func panelSymbol_followsBadgeAndUpToDateIsACheck() {
        #expect(MenuBarState.upToDate.panelSymbol == "checkmark.circle.fill")
        for s in MenuBarState.allCases where s != .upToDate { #expect(s.panelSymbol == s.badgeSymbol) }
        #expect(Set(MenuBarState.allCases.map(\.panelSymbol)).count == MenuBarState.allCases.count)
    }
    @Test func tints() {
        #expect(MenuBarState.upToDate.tint == .ok); #expect(MenuBarState.syncing.tint == .active)
        for s in [MenuBarState.needsALook, .cantSync, .signedOut] { #expect(s.tint == .attention) }
        for s in [MenuBarState.offline, .notSetUp] { #expect(s.tint == .quiet) }
    }
    // a green check means synced: no status yet is starting and paused is paused, quiet both
    @Test func rowSymbolAndTint() {
        func snap(_ st: StatusSnapshot.State) -> StatusSnapshot { StatusSnapshot(accountID: "a", state: st) }
        #expect(StatusPresentation.rowSymbol(nil, signedOut: false) == MenuBarState.starting.panelSymbol)
        #expect(StatusPresentation.rowTint(nil, signedOut: false) == .quiet)
        #expect(StatusPresentation.rowSymbol(snap(.paused), signedOut: false) == "pause.circle.fill")
        #expect(StatusPresentation.rowTint(snap(.paused), signedOut: false) == .quiet)
        #expect(StatusPresentation.rowSymbol(nil, signedOut: true) == MenuBarState.signedOut.panelSymbol)
        #expect(StatusPresentation.rowTint(snap(.paused), signedOut: true) == .attention)
        #expect(StatusPresentation.rowSymbol(snap(.syncing), signedOut: false) == MenuBarState.syncing.panelSymbol)
        #expect(StatusPresentation.rowTint(snap(.syncing), signedOut: false) == .active)
        #expect(StatusPresentation.rowSymbol(snap(.upToDate), signedOut: false) == "checkmark.circle.fill")
        #expect(MenuBarState.starting.tint == .quiet && MenuBarState.paused.tint == .quiet)
    }
    @Test func shortLine_signedOutWins() {
        #expect(StatusPresentation.shortLine(nil, signedOut: true) == "Signed out")
        #expect(StatusPresentation.accountState(nil, signedOut: true) == .signedOut)
    }
    @Test func shortLine_states() {
        func l(_ st: StatusSnapshot.State, p: Int = 0, a: Int = 0) -> String {
            StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: st, pendingUploads: p, activeTransfers: a), signedOut: false) }
        #expect(StatusPresentation.shortLine(nil, signedOut: false) == "Starting…")
        #expect(l(.upToDate) == "Up to date")
        #expect(l(.upToDate, p: 3) == "3 items waiting to upload")
        #expect(l(.syncing, p: 6, a: 2) == "Syncing 6 items")
        #expect(l(.syncing, p: 1) == "Syncing 1 item")
        #expect(l(.offline, p: 3) == "Can't reach the server")
        #expect(l(.paused) == "Paused")
        #expect(l(.error) == "Can't sync right now")
    }
    @Test func shortLine_syncingZero() {
        #expect(StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: .syncing), signedOut: false) == "Syncing")
    }
    @Test func headerDetail_sumsSyncingAccounts() {
        let a = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 6, activeTransfers: 2)
        let b = StatusSnapshot(accountID: "b", state: .syncing, activeTransfers: 3)
        let c = StatusSnapshot(accountID: "c", state: .upToDate, pendingUploads: 9)
        #expect(StatusPresentation.headerDetail([a, b, c]) == "Syncing 9 items")
    }
    @Test func headerDetail_syncingZero() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .syncing)]) == nil) // the title already says Syncing
    }
    @Test func headerDetail_lastSynced() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let a = StatusSnapshot(accountID: "a", state: .upToDate, lastSync: now.addingTimeInterval(-180))
        let b = StatusSnapshot(accountID: "b", state: .upToDate, lastSync: now.addingTimeInterval(-7_200))
        #expect(StatusPresentation.headerDetail([a, b], now: now) == "Last synced " + RelativeTime.ago(now.addingTimeInterval(-180), now: now))
    }
    @Test func headerDetail_upToDateNeverSynced() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .upToDate)]) == nil)
    }
    @Test func headerDetail_nilWhenSomethingIsWrong() {
        #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .offline)]) == nil)
    }
    @Test func noticeLabels() {
        #expect(StatusPresentation.notice(.enableInSettings, platform: .macOS).label == "Turn on in System Settings")
        #expect(StatusPresentation.notice(.enableInSettings, platform: .iOS).label == "Turn on in Files")
        #expect(StatusPresentation.notice(.loginItem).label == "Allow in Login Items")
        #expect(StatusPresentation.notice(.addDomain, platform: .macOS).label == "Not in Finder")
        #expect(StatusPresentation.notice(.addDomain, platform: .iOS).label == "Not in Files")
        #expect(StatusPresentation.notice(.firstListing).label == "Waiting for the first sync")
        #expect(StatusPresentation.notice(.signIn).label == "Signed out")
        #expect(StatusPresentation.notice(.keychain).label == "Keychain problem")
        #expect(StatusPresentation.notice(.saveAccount).label == "Couldn't save the account")
    }
    @Test func libraries() {
        func lib(_ t: String, _ p: String, enc: Bool = false) -> Library {
            Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000001")!, name: "L", type: t, permission: p, encrypted: enc) }
        #expect(StatusPresentation.librarySymbol(lib("repo", "rw")) == "folder")
        #expect(StatusPresentation.librarySymbol(lib("srepo", "rw")) == "person.2")
        #expect(StatusPresentation.librarySymbol(lib("grepo", "rw")) == "person.3")
        #expect(StatusPresentation.librarySymbol(lib("grepo", "r")) == "lock")
        #expect(StatusPresentation.librarySymbol(lib("repo", "rw", enc: true)) == "lock.shield")
        #expect(StatusPresentation.libraryKind(lib("repo", "rw")) == "Your library")
        #expect(StatusPresentation.libraryKind(lib("srepo", "rw")) == "Shared with you")
        #expect(StatusPresentation.libraryKind(lib("grepo", "rw")) == "Group library")
        #expect(StatusPresentation.libraryKind(lib("srepo", "r")) == "Read-only")
        #expect(StatusPresentation.libraryKind(lib("repo", "rw", enc: true)) == "Encrypted")
    }
    // encrypted says so first, then whatever else is true of the library
    @Test func libraryKind_composesEncrypted() {
        func lib(_ t: String, _ p: String) -> Library {
            Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000001")!, name: "L", type: t, permission: p, encrypted: true) }
        #expect(StatusPresentation.libraryKind(lib("repo", "r")) == "Encrypted, read-only")
        #expect(StatusPresentation.libraryKind(lib("srepo", "r")) == "Encrypted, read-only")
        #expect(StatusPresentation.libraryKind(lib("srepo", "rw")) == "Encrypted, shared with you")
        #expect(StatusPresentation.libraryKind(lib("grepo", "rw")) == "Encrypted, group library")
        #expect(StatusPresentation.librarySymbol(lib("srepo", "r")) == "lock.shield")
    }
    // the bold title, and the location under it: library and parent folder, never the title again
    @Test func needsALookTitleAndLocation() {
        func item(_ k: NeedsALookItem.Kind, _ path: String, library: String = "My Library") -> NeedsALookItem {
            NeedsALookItem(id: "\(k.rawValue):\(path)", kind: k, library: library, path: path, itemID: "i", date: Date()) }
        let nested = item(.deleteRefused, "/Drafts/Book/Chapter 3.pages")
        #expect(StatusPresentation.lookTitle(nested, accountName: "Home") == "Chapter 3.pages")
        #expect(StatusPresentation.lookLocation(nested, accountName: "Home") == "My Library · /Drafts/Book")
        let atRoot = item(.keptBoth, "/Budget.numbers")
        #expect(StatusPresentation.lookLocation(atRoot, accountName: "Home") == "My Library")
        let noLibrary = item(.uploadFailed, "/Scans/receipt.pdf", library: "")
        #expect(StatusPresentation.lookLocation(noLibrary, accountName: "Home") == "/Scans")
        // account- and library-level rows: the title already says it, so no location line
        let signIn = item(.signInNeeded, "/", library: "")
        #expect(StatusPresentation.lookTitle(signIn, accountName: "Home") == "Home")
        #expect(StatusPresentation.lookLocation(signIn, accountName: "Home") == nil)
        let encrypted = item(.encryptedLibrary, "/", library: "Tax Records")
        #expect(StatusPresentation.lookTitle(encrypted, accountName: "Home") == "Tax Records")
        #expect(StatusPresentation.lookLocation(encrypted, accountName: "Home") == nil)
        let stuckRoot = item(.stuckFolder, "/", library: "Photos")
        #expect(StatusPresentation.lookLocation(stuckRoot, accountName: "Home") == nil)
    }
    @Test func moreSpeech() {
        #expect(StatusPresentation.moreActions("Budget.numbers") == "More Actions: Budget.numbers")
        #expect(StatusPresentation.more == "More")
    }
    @Test func groupedLibrariesAndBadges() {
        let own1 = Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000001")!, name: "Documents", type: "repo", permission: "rw", owner: "me@example.com")
        let sharedRW = Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000002")!, name: "Team", type: "srepo", permission: "rw", owner: "Alice")
        let sharedRO = Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000003")!, name: "Archive", type: "grepo", permission: "r", owner: "Ops")
        let own2 = Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000004")!, name: "Photos", type: "repo", permission: "rw")

        let groups = StatusPresentation.groupedLibraries([own1, sharedRW, sharedRO, own2])
        #expect(groups.count == 2)
        #expect(groups[0].kind == .owned)
        #expect(groups[0].title == "My Libraries")
        #expect(groups[0].libraries.map(\.name) == ["Documents", "Photos"])
        #expect(groups[1].kind == .shared)
        #expect(groups[1].title == "Shared with Me")
        #expect(groups[1].libraries.map(\.name) == ["Team", "Archive"])

        // Omits empty groups
        let ownedOnly = StatusPresentation.groupedLibraries([own1])
        #expect(ownedOnly.count == 1 && ownedOnly[0].kind == .owned)
        let sharedOnly = StatusPresentation.groupedLibraries([sharedRO])
        #expect(sharedOnly.count == 1 && sharedOnly[0].kind == .shared)
        #expect(StatusPresentation.groupedLibraries([]).isEmpty)

        // Permission badges and owner lines
        #expect(StatusPresentation.libraryPermissionBadge(sharedRW) == "Read-Write")
        #expect(StatusPresentation.libraryPermissionBadge(sharedRO) == "Read-Only")
        #expect(StatusPresentation.libraryOwnerLine(own1) == nil)
        #expect(StatusPresentation.libraryOwnerLine(sharedRW) == "Shared by Alice")
        #expect(StatusPresentation.libraryOwnerLine(sharedRO) == "Group · Ops")
        let noOwner = Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000005")!, name: "Anon", type: "srepo", permission: "r", owner: "   ")
        #expect(StatusPresentation.libraryOwnerLine(noOwner) == nil)
    }
    @Test func newLibraryPasswordValidation() {
        #expect(SettingsText.newLibraryPasswordProblem("", confirm: "", encrypted: false) == nil)
        #expect(SettingsText.newLibraryPasswordProblem("", confirm: "", encrypted: true) != nil)
        #expect(SettingsText.newLibraryPasswordProblem("short", confirm: "short", encrypted: true) != nil)
        #expect(SettingsText.newLibraryPasswordProblem("secret123", confirm: "secret124", encrypted: true) != nil)
        #expect(SettingsText.newLibraryPasswordProblem("secret123", confirm: "secret123", encrypted: true) == nil)
    }
    @Test func createLibraryEncodingAndDecoding() async throws {
        final class MockTransport: HTTPTransport, @unchecked Sendable {
            var lastRequest: HTTPRequest?
            var responseBody: Data
            init(_ body: Data) { self.responseBody = body }
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                if request.url.absoluteString.hasSuffix("/api2/ping/") {
                    return HTTPResponse(status: 200, headers: [:], body: Data("\"pong\"".utf8))
                }
                lastRequest = request
                return HTTPResponse(status: 200, headers: [:], body: responseBody)
            }
        }
        let repoID = "6f1c2d3e-0000-4000-8000-000000000099"
        let transport = MockTransport(Data("{\"repo_id\":\"\(repoID)\"}".utf8))
        let base = URL(string: "https://files.example.org")!
        let client = SeafileClient(
            endpoints: EndpointSelector(candidates: [base], transport: transport),
            transport: transport,
            accountToken: "tok"
        )

        // Plain library (no desc, no passwd)
        let id1 = try await client.createLibrary(name: "Notes")
        #expect(id1.value == repoID)
        #expect(transport.lastRequest?.method == "POST")
        #expect(transport.lastRequest?.url.absoluteString.hasSuffix("/api2/repos/") == true)
        let body1 = String(decoding: transport.lastRequest?.body ?? Data(), as: UTF8.self)
        #expect(body1 == "name=Notes")

        // Encrypted library with description
        let id2 = try await client.createLibrary(name: "Vault", description: "Private docs", password: "correct-horse-battery")
        #expect(id2.value == repoID)
        let body2 = String(decoding: transport.lastRequest?.body ?? Data(), as: UTF8.self)
        #expect(body2.contains("name=Vault"))
        #expect(body2.contains("desc=Private%20docs") || body2.contains("desc=Private+docs"))
        #expect(body2.contains("passwd=correct-horse-battery"))

        // Libraries decoding owner_name and owner fallback
        let listJSON = """
        [
          {"id":"6f1c2d3e-0000-4000-8000-000000000001","name":"Mine","type":"repo","permission":"rw","owner":"me@example.org"},
          {"id":"6f1c2d3e-0000-4000-8000-000000000002","name":"Shared","type":"srepo","permission":"r","owner":"alice@example.org","owner_name":"Alice"}
        ]
        """
        transport.responseBody = Data(listJSON.utf8)
        let libs = try await client.libraries()
        #expect(libs.count == 2)
        #expect(libs[0].isOwned && libs[0].owner == "me@example.org")
        #expect(!libs[1].isOwned && libs[1].isReadOnly && libs[1].owner == "Alice")
    }
    #if canImport(AppKit)
    @Test func everySymbolExists() {
        for name in StatusPresentation.allSymbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }
    #endif
}
