#if DEBUG
/// Sample state for SwiftUI previews: accounts, status, Needs a Look rows, libraries and imports, with no
/// server, keychain, App Group or File Provider domain behind them. Each scenario is a fresh
/// `AppModel(preview:)`, so previews don't share or leak state.
///
/// Every string a person reads comes from the real code (`StatusSnapshot.line`, `Setup.notices`,
/// `AppProblem`, the Needs a Look wording); only the inputs are made up here.
@MainActor
enum PreviewData {
    // MARK: accounts

    static let home = AccountConfig(id: "0b3f6a6e-1111-4c1e-9a1e-000000000001", displayName: "Home",
                                    primaryURL: URL(string: "https://seafile.example.com")!,
                                    username: "pat@example.com", deviceName: "Pat's MacBook Air")
    static let work = AccountConfig(id: "0b3f6a6e-2222-4c1e-9a1e-000000000002", displayName: "Studio Shared Files",
                                    primaryURL: URL(string: "https://files.example.org")!,
                                    alternateURL: URL(string: "https://192.0.2.20")!,
                                    username: "pat", deviceName: "Pat's MacBook Air")
    static let lapsed = AccountConfig(id: "0b3f6a6e-3333-4c1e-9a1e-000000000003", displayName: "Old Server",
                                      primaryURL: URL(string: "https://old.example.net")!,
                                      username: "pat", deviceName: "Pat's MacBook Air")

    // MARK: libraries

    static func repo(_ n: Int) -> RepoID { RepoID(String(format: "6f1c2d3e-0000-4000-8000-%012d", n))! }

    static let libraries: [Library] = [
        Library(id: repo(1), name: "My Library", type: "repo", permission: "rw"),
        Library(id: repo(2), name: "Photos", type: "repo", permission: "rw"),
        Library(id: repo(3), name: "Team Docs", type: "srepo", permission: "rw"),
        Library(id: repo(4), name: "Handbook", type: "grepo", permission: "r"),
        Library(id: repo(5), name: "Tax Records", type: "repo", permission: "rw", encrypted: true),
    ]

    // MARK: Needs a Look

    static func look(_ kind: NeedsALookItem.Kind, _ path: String, library: String = "My Library",
                     copy: String? = nil, detail: String? = nil, minutesAgo: Double = 5) -> NeedsALookItem {
        NeedsALookItem(id: "\(kind.rawValue):\(path)", kind: kind, library: library, path: path, copyPath: copy,
                       itemID: "preview-\(path)", detail: detail, date: Date(timeIntervalSinceNow: -minutesAgo * 60))
    }

    /// One row of each kind a person is likely to meet.
    static let everyLook: [NeedsALookItem] = [
        look(.keptBoth, "/Budget 2027.numbers", copy: "/Budget 2027 (Pat's MacBook Air).numbers", minutesAgo: 2),
        look(.deleteRefused, "/Drafts/Chapter 3.pages", minutesAgo: 14),
        look(.uploadFailed, "/Video/Trip.mov", library: "Photos", detail: WriteFailure.quota.rawValue, minutesAgo: 30),
        look(.uploadFailed, "/Scans/receipt.pdf", detail: WriteFailure.unreachable.rawValue, minutesAgo: 41),
        look(.encryptedLibrary, "/", library: "Tax Records", minutesAgo: 60),
        look(.readOnlyEdit, "/Policies/Leave.docx", library: "Handbook", minutesAgo: 90),
        look(.caseTwin, "/Notes/readme.md", copy: "/Notes/README.md", minutesAgo: 120),
        look(.refusedHere, "/Logs/a:b.txt", detail: WriteFailure.badName.rawValue, minutesAgo: 180),
        look(.leftover, "/Projects/Site", minutesAgo: 240),
        look(.deleteHeld, "/Projects/Archive", minutesAgo: 300),
    ]

    // MARK: imports

    static func job(_ name: String, library: String = "Photos", done: Int, total: Int, mb: Int64, ofMB: Int64) -> ImportJob {
        var j = ImportJob(accountID: home.id, repo: repo(2).value, libraryName: library, destination: "/",
                          bookmark: Data(), displayName: name)
        j.filesDone = done; j.filesTotal = total
        j.bytesDone = mb * 1_000_000; j.bytesTotal = ofMB * 1_000_000
        return j
    }

    static var running: ImportJob { job("Camera Roll 2026", done: 128, total: 412, mb: 640, ofMB: 2_100) }
    static var stopped: ImportJob {
        var j = job("Family Videos", done: 3, total: 40, mb: 800, ofMB: 9_400)
        j.fail("the server couldn't be reached")
        return j
    }
    static var finished: ImportJob {
        var j = job("Old Documents", library: "My Library", done: 1_204, total: 1_204, mb: 380, ofMB: 380)
        j.skippedExisting = 17
        j.outcome = .completed; j.finished = .now.addingTimeInterval(-600)
        return j
    }

    // MARK: scenarios

    /// Nothing set up yet: the first launch.
    static func empty() -> AppModel { AppModel(preview: []) }

    static let previewStorage: [String: SeafileClient.AccountStorageInfo] = [
        home.id: SeafileClient.AccountStorageInfo(usage: 42_500_000_000, total: 100_000_000_000),
        work.id: SeafileClient.AccountStorageInfo(usage: 184_000_000_000, total: 200_000_000_000),
    ]

    /// Two accounts doing well: one up to date, one uploading.
    static func typical() -> AppModel {
        AppModel(preview: [home, work],
                 status: [home.id: StatusSnapshot(accountID: home.id, state: .upToDate, lastSync: .now.addingTimeInterval(-180)),
                          work.id: StatusSnapshot(accountID: work.id, state: .syncing, pendingUploads: 6, activeTransfers: 2)],
                 libraries: [home.id: libraries, work.id: Array(libraries.prefix(4))],
                 storage: previewStorage)
    }

    /// One account syncing with nothing counted yet: plain "Syncing", never "Syncing 0 items".
    static func syncing() -> AppModel {
        AppModel(preview: [home], status: [home.id: StatusSnapshot(accountID: home.id, state: .syncing)],
                 libraries: [home.id: libraries])
    }

    /// Just added: macOS hasn't turned the location on and the login item waits for approval.
    static func needsSetup() -> AppModel {
        let facts = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: false, extensionReported: false, enabledFor: nil)
        return AppModel(preview: [home], notices: [home.id: Setup.notices(facts, startAtLogin: true, loginItem: .requiresApproval)],
                        libraries: [home.id: libraries])
    }

    /// Everything going wrong at once: offline, signed out, a problem banner, rows to look at, imports.
    static func trouble() -> AppModel {
        AppModel(preview: [home, work, lapsed],
                 status: [home.id: StatusSnapshot(accountID: home.id, state: .upToDate, needsALook: Array(everyLook.prefix(6))),
                          work.id: StatusSnapshot(accountID: work.id, state: .offline, pendingUploads: 3,
                                                  lastSync: .now.addingTimeInterval(-7_200), needsALook: Array(everyLook.suffix(4))),
                          lapsed.id: StatusSnapshot(accountID: lapsed.id, state: .signedOut)],
                 signedIn: [home.id, work.id],
                 notices: [lapsed.id: Setup.notices(.init(signedIn: false, domainRegistered: true, userEnabled: true,
                                                          extensionReported: true, enabledFor: 3_600),
                                                    startAtLogin: true, loginItem: .enabled)],
                 problem: .loginItem,
                 libraries: [home.id: libraries],
                 imports: [running, stopped, finished])
    }

    /// Lots of rows, long names: for checking wrapping and scrolling.
    static func crowded() -> AppModel {
        let long = AccountConfig(id: "0b3f6a6e-4444-4c1e-9a1e-000000000004",
                                 displayName: "Northwest Regional Physiotherapy Clinic – Shared Patient Files",
                                 primaryURL: URL(string: "https://seafile.northwest-regional-physio.example.com")!,
                                 username: "front.desk", deviceName: "Reception iMac")
        let many = (1...30).map { look(.uploadFailed, "/Intake/Form \($0) – a rather long file name to see how it wraps.pdf",
                                       detail: WriteFailure.serverError.rawValue, minutesAgo: Double($0)) }
        return AppModel(preview: [long, home],
                        status: [long.id: StatusSnapshot(accountID: long.id, state: .error, needsALook: many,
                                                         message: "The server answered with an error. Seafile will try again."),
                                 home.id: StatusSnapshot(accountID: home.id, state: .paused)],
                        libraries: [long.id: libraries + (6...40).map { Library(id: repo($0), name: "Department \($0)", type: "grepo", permission: "rw") }])
    }
}
#endif
