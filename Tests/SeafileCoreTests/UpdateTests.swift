import Foundation
import Testing
@testable import SeafileCore

/// Updates (ARCHITECTURE.md, "Updates"): the build's identity and User-Agent, the gate a Sparkle install
/// waits for, the channel and the quiet window, and the configuration the Mac build carries.
@Suite struct UpdateTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: versions and User-Agent

    @Test func buildInfoFromTheBundle() {
        let b = BuildInfo(info: ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "412", "SeafileGitCommit": "1a2b3c4"])
        #expect(b == BuildInfo(marketing: "0.2.0", build: "412", commit: "1a2b3c4"))
        #expect(b.userAgent == "seafile-provider/0.2.0 (412; 1a2b3c4)")
        #expect(b.line == "0.2.0 (412, 1a2b3c4)")
    }

    @Test func buildInfoFallsBackPerKey() {
        // tests, `swift run`, a build whose keys were never substituted
        #expect(BuildInfo(info: nil) == .fallback)
        #expect(BuildInfo.fallback.userAgent == "seafile-provider/0.0.0 (0; unknown)")
        let partial = BuildInfo(info: ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                                       "SeafileGitCommit": "  "])
        #expect(partial == BuildInfo(marketing: "0.1.0", build: "0", commit: "unknown"))
        #expect(BuildInfo(info: ["CFBundleVersion": 7]).build == "0") // not a string
    }

    @Test func clientSendsTheBuildsUserAgent() async {
        let t = URLSessionTransport() // never used: nothing is sent
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [URL(string: "https://files.example.org")!], transport: t), transport: t)
        #expect(c.userAgent == BuildInfo.current.userAgent)
        #expect(c.userAgent.hasPrefix("seafile-provider/") && c.userAgent.contains("; "))
    }

    @Test func unknownPendingNeverReportsClear() {
        for state in [StatusSnapshot(accountID: "a", state: .upToDate),
                      StatusSnapshot(accountID: "a", state: .syncing, updated: Self.t0)] {
            let shown = state.shown(serverUnreachable: false, systemPending: nil, writerAlive: false)
            #expect(shown.state == .error)
            #expect(!UpdateGate.decide([.init(state, systemPending: nil)]).isClear)
        }
    }

    @Test func pendingFailureRetainsOnlySafetyCounts() {
        var reading = PendingObservation()
        var summary = PendingSummary()
        summary.record(library: true, uploading: false, blocked: true)
        let idle = StatusSnapshot(accountID: "a", state: .upToDate)
        reading.record(summary)
        reading.record(nil)
        #expect(reading.current == nil)
        #expect(UpdateGate.decide([reading.domain("a", status: idle)]) == .wait([.pendingUnknown, .pendingWrites(1)]))
        reading.record(PendingSummary())
        #expect(UpdateGate.decide([reading.domain("a", status: nil)]) == .wait([.pendingUnknown]))
        #expect(UpdateGate.decide([reading.domain("a", status: idle)]) == .clear)
        reading.record(nil)
        #expect(reading.safetyCount == nil) // a stale zero cannot reassure the remove dialog
        reading.record(PendingSummary())
        #expect(reading.safetyCount == 0)
    }

    @Test func rootMigrationIsPerAccountAndResumesAfterReimport() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = RootCapabilityMigration("a", defaults: defaults)
        let b = RootCapabilityMigration("b", defaults: defaults)
        let idle = StatusSnapshot(accountID: "a", state: .upToDate)
        #expect(a.next == .reimport)
        #expect(!a.canReimport(status: nil, systemPending: 0))
        #expect(!a.canReimport(status: idle, systemPending: nil))
        #expect(!a.canReimport(status: idle, systemPending: 1))
        #expect(!a.canReimport(status: StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 2), systemPending: 0))
        #expect(!a.canReimport(status: StatusSnapshot(accountID: "a", state: .syncing, activeTransfers: 2), systemPending: 0))
        #expect(a.canReimport(status: idle, systemPending: 0))
        a.completed(.reimport)
        #expect(RootCapabilityMigration("a", defaults: defaults).next == .signal)
        a.completed(.signal)
        #expect(a.next == nil)
        #expect(b.next == .reimport)
    }

    // MARK: the gate

    static func domain(_ id: String = "a", pending: Int = 0, active: Int = 0, held: Int = 0, age: TimeInterval = 0) -> UpdateGate.Domain {
        UpdateGate.Domain(accountID: id, pendingWrites: pending, activeTransfers: active, heldDeletes: held, updated: t0 - age)
    }

    @Test func gateClearOnlyWhenNothingIsInFlight() {
        #expect(UpdateGate.decide([], now: Self.t0) == .clear)
        #expect(UpdateGate.decide([Self.domain(), Self.domain("b")], now: Self.t0) == .clear)
        #expect(UpdateGate.decide([Self.domain(pending: 2)], now: Self.t0) == .wait([.pendingWrites(2)]))
        #expect(UpdateGate.decide([Self.domain(active: 1)], now: Self.t0) == .wait([.transferInFlight(1)]))
        #expect(UpdateGate.decide([Self.domain(held: 1)], now: Self.t0) == .wait([.heldDelete(1)]))
        // summed over domains, every reason named
        let d = UpdateGate.decide([Self.domain(pending: 1, held: 1), Self.domain("b", pending: 3, active: 2)], now: Self.t0)
        #expect(d == .wait([.pendingWrites(4), .transferInFlight(2), .heldDelete(1)]))
        #expect(d.line == "update gate: wait (pending writes 4, transfers in flight 2, held deletes 1)")
        #expect(UpdateGate.Decision.clear.line == "update gate: clear")
    }

    @Test func staleTransferCountsDoNotHoldForever() {
        // a stopped extension's last "active" is not in flight; its journal and held deletes still count
        let old = UpdateGate.staleAfter + 1
        #expect(UpdateGate.decide([Self.domain(active: 3, age: old)], now: Self.t0) == .clear)
        #expect(UpdateGate.decide([Self.domain(active: 3, age: UpdateGate.staleAfter)], now: Self.t0) == .wait([.transferInFlight(3)]))
        #expect(UpdateGate.decide([Self.domain(pending: 1, active: 3, age: 86_400)], now: Self.t0) == .wait([.pendingWrites(1)]))
        #expect(UpdateGate.decide([Self.domain(held: 1, age: 86_400 * 30)], now: Self.t0) == .wait([.heldDelete(1)]))
    }

    @Test func gateFromTheStatusTheAppReads() {
        let held = NeedsALookItem(id: "h1", kind: .deleteHeld, library: "L", path: "/F", date: Self.t0)
        let kept = NeedsALookItem(id: "c1", kind: .keptBoth, library: "L", path: "/x", date: Self.t0)
        let s = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 1, activeTransfers: 2, needsALook: [held, kept], updated: Self.t0)
        let d = UpdateGate.Domain(s, systemPending: 5)
        #expect(d == UpdateGate.Domain(accountID: "a", pendingWrites: 5, activeTransfers: 2, heldDeletes: 1, updated: Self.t0))
        #expect(UpdateGate.Domain(s).pendingWrites == 1)
        // other Needs a look rows don't hold an update (only a delete the person still has to decide)
        let other = StatusSnapshot(accountID: "a", state: .upToDate, needsALook: [kept], updated: Self.t0)
        #expect(UpdateGate.decide([UpdateGate.Domain(other, systemPending: 0)], now: Self.t0) == .clear)
    }

    // MARK: channel and quiet window

    @Test func channelOverrideThenBuildThenStable() {
        #expect(UpdateChannel.resolve(info: nil, override: nil) == .stable)
        #expect(UpdateChannel.resolve(info: "beta", override: nil) == .beta)
        #expect(UpdateChannel.resolve(info: "beta", override: "stable") == .stable)
        #expect(UpdateChannel.resolve(info: "stable", override: " Beta ") == .beta)
        #expect(UpdateChannel.resolve(info: "$(UPDATE_CHANNEL)", override: "nightly") == .stable)
        #expect(UpdateChannel.resolve(info: "beta", override: 1) == .beta)
    }

    // a launch argument is saved so the channel outlives Sparkle's relaunch (Mac step 59)
    @Test func launchArgumentChannelIsSaved() {
        #expect(UpdateChannel.toPersist(argument: "beta", stored: nil) == .beta)
        #expect(UpdateChannel.toPersist(argument: " Beta ", stored: "stable") == .beta)
        #expect(UpdateChannel.toPersist(argument: "beta", stored: "beta") == nil)
        #expect(UpdateChannel.toPersist(argument: nil, stored: "beta") == nil)
        #expect(UpdateChannel.toPersist(argument: "nightly", stored: nil) == nil)
        #expect(UpdateChannel.toPersist(argument: "stable", stored: "beta") == .stable)
    }

    static func la() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }

    static func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ cal: Calendar = la()) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    @Test func quietWindowIsTwoToSixLocal() {
        let cal = Self.la()
        #expect(!UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 1, 59), calendar: cal))
        #expect(UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 2, 0), calendar: cal))
        #expect(UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 5, 59), calendar: cal))
        #expect(!UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 6, 0), calendar: cal))
        #expect(!UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 14, 0), calendar: cal))
        // the Mac's local time, not UTC: 03:00 in Los Angeles is 11:00 UTC
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(!UpdatePolicy.inQuietWindow(Self.at(2026, 12, 20, 3, 0), calendar: utc))
        // the spring-forward night (02:00 doesn't exist on 2027-03-14): 03:30 is still in the window
        #expect(UpdatePolicy.inQuietWindow(Self.at(2027, 3, 14, 3, 30), calendar: cal))
    }

    @Test func stableInstallsInTheWindowBetaWhenClear() {
        let cal = Self.la()
        let night = Self.at(2026, 12, 20, 3, 15), day = Self.at(2026, 12, 20, 15, 0)
        let busy = UpdateGate.Decision.wait([.pendingWrites(1)])
        #expect(UpdatePolicy.installNow(channel: .stable, gate: .clear, now: night, calendar: cal))
        #expect(!UpdatePolicy.installNow(channel: .stable, gate: .clear, now: day, calendar: cal))
        #expect(!UpdatePolicy.installNow(channel: .stable, gate: busy, now: night, calendar: cal))
        #expect(UpdatePolicy.installNow(channel: .beta, gate: .clear, now: day, calendar: cal))
        #expect(!UpdatePolicy.installNow(channel: .beta, gate: busy, now: night, calendar: cal))
    }

    @Test func nextQuietStart() {
        let cal = Self.la()
        #expect(UpdatePolicy.nextQuietStart(after: Self.at(2026, 12, 20, 15, 0), calendar: cal) == Self.at(2026, 12, 21, 2, 0))
        #expect(UpdatePolicy.nextQuietStart(after: Self.at(2026, 12, 20, 1, 0), calendar: cal) == Self.at(2026, 12, 20, 2, 0))
        #expect(UpdatePolicy.nextQuietStart(after: Self.at(2026, 12, 20, 2, 0), calendar: cal) == Self.at(2026, 12, 21, 2, 0))
    }

    @Test func updatedFromLineOnceAtANewBuild() {
        let b = BuildInfo(marketing: "0.2.0", build: "413", commit: "abcdef0")
        #expect(UpdateRecord.launched(previous: "412", current: b) == "updated from 412 to 413 (abcdef0)")
        #expect(UpdateRecord.launched(previous: "413", current: b) == nil)
        #expect(UpdateRecord.launched(previous: nil, current: b) == nil)
    }

    // MARK: feed configuration

    @Test func placeholderFeedsAndKeysTurnUpdatesOff() {
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let stable = "https://updates.example.org/app/stable/appcast.xml", beta = "https://updates.example.org/app/beta/appcast.xml"
        #expect(UpdateFeed.feed(channel: .stable, stable: stable, beta: beta, publicKey: key)?.absoluteString == stable)
        #expect(UpdateFeed.feed(channel: .beta, stable: stable, beta: beta, publicKey: key)?.absoluteString == beta)
        #expect(UpdateFeed.feed(channel: .beta, stable: stable, beta: "", publicKey: key)?.absoluteString == stable)
        // the public repo's placeholders, an unsubstituted value, plain http, a missing or short key
        #expect(UpdateFeed.feed(channel: .stable, stable: "https://updates.example.invalid/seafile-app/stable/appcast.xml", beta: nil, publicKey: key) == nil)
        #expect(UpdateFeed.feed(channel: .stable, stable: "$(FEED_URL)", beta: nil, publicKey: key) == nil)
        #expect(UpdateFeed.feed(channel: .stable, stable: "http://updates.example.org/a.xml", beta: nil, publicKey: key) == nil)
        #expect(UpdateFeed.feed(channel: .stable, stable: stable, beta: beta, publicKey: "") == nil)
        #expect(UpdateFeed.feed(channel: .stable, stable: stable, beta: beta, publicKey: Data(count: 16).base64EncodedString()) == nil)
        #expect(UpdateFeed.feed(channel: .stable, stable: stable, beta: beta, publicKey: nil) == nil)
    }

    /// What the Mac build carries, read from the files (the Xcode build is the real check).
    @Test func macBuildConfiguration() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func read(_ p: String) throws -> String { try String(contentsOf: root.appendingPathComponent(p), encoding: .utf8) }
        let info = try read("Apple/App/Info.plist")
        for k in ["<key>SUEnableInstallerLauncherService</key><true/>", "<key>SUAutomaticallyUpdate</key><true/>",
                  "<key>SUEnableAutomaticChecks</key><true/>", "<key>SUScheduledCheckInterval</key><integer>86400</integer>",
                  "<key>SUFeedURL</key><string>$(FEED_URL)</string>", "<key>SUPublicEDKey</key><string>$(SPARKLE_PUBLIC_ED_KEY)</string>",
                  "<key>SeafileGitCommit</key><string>$(SEAFILE_GIT_COMMIT)</string>",
                  "<key>SeafileUpdateChannel</key><string>$(UPDATE_CHANNEL)</string>"] {
            #expect(info.contains(k), "\(k)")
        }
        #expect(!info.contains("SUEnableDownloaderService")) // the app has network.client (Sparkle's guide)
        // the extensions name the build in their User-Agent too
        for p in ["Apple/Extension/Info.plist", "Apple/FileProviderUI/Info.plist"] {
            #expect(try read(p).contains("<key>SeafileGitCommit</key><string>$(SEAFILE_GIT_COMMIT)</string>"), "\(p)")
        }
        let ent = try read("Apple/App/App.entitlements")
        #expect(ent.contains("""
        	<key>com.apple.security.temporary-exception.mach-lookup.global-name</key>
        	<array>
        		<string>$(PRODUCT_BUNDLE_IDENTIFIER)-spks</string>
        		<string>$(PRODUCT_BUNDLE_IDENTIFIER)-spki</string>
        	</array>
        """))
        for p in ["Apple/Extension/Extension.entitlements", "Apple/FileProviderUI/FileProviderUI.entitlements"] {
            #expect(!(try read(p)).contains("-spks"), "\(p)")
        }
        // Sparkle 2.7.3 or later, linked by the app target only
        let yml = try read("Apple/project.yml")
        let pinned = try #require(yml.firstMatch(of: /url: https:\/\/github.com\/sparkle-project\/Sparkle\n\s+exactVersion: (\d+)\.(\d+)\.(\d+)/))
        let v = (Int(pinned.1)!, Int(pinned.2)!, Int(pinned.3)!)
        #expect(v.0 == 2 && (v.1, v.2) >= (7, 3))
        #expect(yml.components(separatedBy: "package: Sparkle").count == 2)
        let appTarget = try #require(yml.range(of: "  SeafileProvider:\n    type: application"))
        #expect(yml.range(of: "package: Sparkle")!.lowerBound > appTarget.lowerBound)
        // placeholders in git: a build from the public repo never checks a real feed
        let x = try read("Apple/Config/Updates.xcconfig")
        #expect(x.contains("FEED_URL = https:/$()/updates.example.invalid/") && x.contains("SPARKLE_PUBLIC_ED_KEY =\n"))
        #expect(try read("Apple/Config/Signing.xcconfig").contains("#include \"Updates.xcconfig\"\n"))
    }
}

/// Rollback (ARCHITECTURE.md, "Updates"): Sparkle never downgrades, so a rollback is the old code under a
/// new build number, which then opens the store the newer build wrote. Additive changes must open; a
/// store marked as needing a newer reader is refused before anything in it changes.
@Suite struct StoreCompatibilityTests {
    static func tempStore() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("store-compat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.db")
    }
    static let repo = RepoID("11111111-2222-3333-4444-555555555555")!

    static func raw(_ url: URL, _ sql: String) throws {
        let db = try SQLiteDB(path: url.path)
        try db.exec(sql)
    }

    static func meta(_ url: URL, _ key: String) throws -> String? {
        let db = try SQLiteDB(path: url.path, readOnly: true)
        return try db.query("SELECT value FROM meta WHERE key=?", [.text(key)]).first?[0].text
    }

    /// A store as schema 8 wrote it (before journal.upload_session), with a write still pending.
    @Test func currentOpensThePreviousSchema() async throws {
        let url = try Self.tempStore()
        try Self.raw(url, """
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        INSERT INTO meta VALUES('schema', '8');
        CREATE TABLE libraries(repo TEXT PRIMARY KEY, name TEXT NOT NULL, type TEXT NOT NULL, permission TEXT NOT NULL,
            encrypted INTEGER NOT NULL, version INTEGER NOT NULL, head TEXT, mtime INTEGER);
        CREATE TABLE items(id TEXT PRIMARY KEY, repo TEXT NOT NULL, parent TEXT NOT NULL, path TEXT NOT NULL, fs_id TEXT NOT NULL,
            mode INTEGER NOT NULL, mtime INTEGER NOT NULL, size INTEGER NOT NULL, dirty INTEGER NOT NULL DEFAULT 0, path_key TEXT);
        CREATE TABLE journal(op_id TEXT PRIMARY KEY, kind TEXT NOT NULL, item_id TEXT NOT NULL, repo TEXT NOT NULL, path TEXT NOT NULL,
            target_path TEXT, base_fs_id TEXT, staged_file TEXT, expected_fs_id TEXT, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
            created REAL NOT NULL, updated REAL NOT NULL, last_error TEXT, result_fs_id TEXT, result_name TEXT, target_repo TEXT,
            template_id TEXT, fail_reason TEXT);
        INSERT INTO journal VALUES('op-8', 'createFile', 'i-8', '\(Self.repo.value)', '/kept.txt', NULL, NULL, 'staged-8', NULL,
            'pending', 1, 1000, 1001, 'timed out', NULL, NULL, NULL, 'tmpl-8', 'unreachable');
        """)
        let store = try StateStore(path: url.path)
        let pending = try await store.journal(states: [.pending])
        #expect(pending.count == 1)
        let e = try #require(pending.first)
        #expect(e.opID == "op-8" && e.path == "/kept.txt" && e.stagedFile == "staged-8" && e.templateID == "tmpl-8")
        #expect(e.failReason == .unreachable && e.uploadSession == nil && e.attempts == 1)
        // and it writes on: the migrated column takes the new field
        try await store.setUploadSession("op-8", "sess")
        #expect(try await store.journalEntry("op-8")?.uploadSession == "sess")
        #expect(try await store.meta("schema") == String(StateStore.schemaVersion))
        #expect(try await store.meta("schema_compat") == String(StateStore.compatVersion))
    }

    /// The build before a later one (this code) opens that build's additive store: a new column and table,
    /// a raised schema. It reads and writes its journal, and lowers no marker.
    @Test func previousBuildOpensANewerAdditiveStore() async throws {
        let url = try Self.tempStore()
        do {
            let s = try StateStore(path: url.path)
            var e = JournalEntry(kind: .createFile, itemID: .mint(), repo: Self.repo, path: "/pending.txt", stagedFile: "staged-1")
            e.opID = "op-1"
            try await s.journalInsert(e)
        }
        let next = StateStore.schemaVersion + 1
        try Self.raw(url, """
        ALTER TABLE journal ADD COLUMN future_note TEXT;
        CREATE TABLE future_things(id TEXT PRIMARY KEY);
        INSERT INTO future_things VALUES('kept');
        UPDATE journal SET future_note='theirs' WHERE op_id='op-1';
        INSERT OR REPLACE INTO meta VALUES('schema', '\(next)');
        INSERT OR REPLACE INTO meta VALUES('schema_compat', '1');
        """)
        do {
            let s = try StateStore(path: url.path)
            #expect(try await s.journal(states: [.pending]).map(\.opID) == ["op-1"])
            // positional inserts failed here ("table journal has 21 columns but 20 values were supplied")
            var e2 = JournalEntry(kind: .modify, itemID: .mint(), repo: Self.repo, path: "/b.txt")
            e2.opID = "op-2"
            try await s.journalInsert(e2)
            var e1 = try #require(try await s.journalEntry("op-1"))
            e1.state = .done
            try await s.journalUpdate(e1)
            try await s.setPinned(ItemID(raw: "i-pin"), true)
            try await s.setMeta("k", "v")
            #expect(try await s.journal(states: [.pending]).map(\.opID) == ["op-2"])
        }
        #expect(try Self.meta(url, "schema") == String(next))
        #expect(try Self.meta(url, "schema_compat") == "1")
        let db = try SQLiteDB(path: url.path, readOnly: true)
        #expect(try db.query("SELECT id FROM future_things").first?[0].text == "kept")
        // the replace kept the row and its newer column (named columns: an unnamed one takes its default)
        #expect(try db.query("SELECT state FROM journal WHERE op_id='op-1'").first?[0].text == "done")
    }

    /// A later build that changed something an older one would misread raises the compat marker; this
    /// build refuses the store with a clear error, and changes nothing in it.
    @Test func olderSchemaRefusesANewerStoreCleanly() async throws {
        let url = try Self.tempStore()
        let later = StateStore.schemaVersion + 2
        do {
            let s = try StateStore(path: url.path, schema: later, compat: later - 1)
            var e = JournalEntry(kind: .createFile, itemID: .mint(), repo: Self.repo, path: "/a.txt")
            e.opID = "op-later"
            try await s.journalInsert(e)
        }
        #expect(try Self.meta(url, "schema") == String(later))
        let before = try Data(contentsOf: url)
        let expected = StateStore.OpenError.newerStore(stored: later, needs: later - 1, current: StateStore.schemaVersion)
        #expect(throws: expected) { _ = try StateStore(path: url.path) }
        #expect(expected.description.contains("newer version of Seafile") && expected.description.contains("nothing was changed"))
        #expect(try Data(contentsOf: url) == before)
        #expect(try Self.meta(url, "schema") == String(later))
        #expect(try Self.meta(url, "schema_compat") == String(later - 1))
        // the later build still opens its own store, with its write pending
        let s = try StateStore(path: url.path, schema: later, compat: later - 1)
        #expect(try await s.journal(states: [.pending]).map(\.opID) == ["op-later"])
        // a reader at exactly the compat version opens it
        _ = try StateStore(path: url.path, schema: later - 1, compat: 1)
    }
}
