import Foundation
import Testing
import Synchronization
@testable import SeafileCore

/// Regression tests for the security findings of the 2026-12-18 review (finding numbers in the names).
/// Each failed on the code before its fix.
@Suite struct SecurityFixTests {
    // MARK: 17: credentials over plain http to the fallback address

    /// Allowing plain http for the primary must not let the password go in the clear to the alternate.
    @Test func f17_alternateHTTPNeedsItsOwnConsent() async throws {
        let primary = URL(string: "http://primary.example")!, alternate = URL(string: "http://alternate.example")!
        let t = FakeTransport { r in
            if r.url.host == "primary.example" { throw Down() }
            if let p = pong(r) { return p }
            return HTTPResponse(status: 200, body: Data(#"{"token":"t"}"#.utf8))
        }
        let a = AccountConfig(displayName: "x", primaryURL: primary, alternateURL: alternate, username: "u", deviceName: "d",
                              allowInsecureHTTP: true)
        #expect(throws: (any Error).self) { try a.validate() } // the alternate's http was never allowed
        let c = a.makeClient(transport: t)
        await #expect(throws: (any Error).self) { try await c.signIn(username: "u", password: "secret") }
        #expect(!t.requests.contains { $0.url.host == "alternate.example" && $0.formText.contains("secret") })

        // With its own consent the alternate is used.
        var b = a; b.allowInsecureHTTPAlternate = true
        try b.validate()
        let token = try await b.makeClient(transport: t).signIn(username: "u", password: "secret")
        #expect(token == "t")
    }

    /// An account saved before the per-address flag existed: http for the alternate is not consented.
    @Test func f17_savedAccountsDoNotCarryConsentToTheAlternate() throws {
        let json = #"[{"id":"a","displayName":"x","primaryURL":"http://p.example","alternateURL":"http://q.example","#
            + #""username":"u","deviceName":"d","allowInsecureHTTP":true,"hiddenLibraries":[]}]"#
        let a = try JSONDecoder().decode([AccountConfig].self, from: Data(json.utf8))[0]
        #expect(throws: (any Error).self) { try a.validate() }
        #expect(!a.makeClientPolicyAllows(URL(string: "http://q.example/api2/ping/")!))
        #expect(a.makeClientPolicyAllows(URL(string: "http://p.example/api2/ping/")!))
    }

    /// After falling back, the primary is tried again once it has been away long enough.
    @Test func f17_fallbackReturnsToThePrimary() async throws {
        let primaryUp = Mutex(false)
        let t = FakeTransport { r in
            if r.url.host == home.host && !primaryUp.withLock({ $0 }) { throw Down() }
            return pong(r) ?? HTTPResponse(status: 404)
        }
        let s = EndpointSelector(candidates: [home, tailnet], transport: t, preferPrimaryAfter: .zero)
        #expect(try await s.select() == tailnet)
        primaryUp.withLock { $0 = true }
        #expect(try await s.select() == home)
    }

    // MARK: 19: tokens in logs and error text

    @Test(arguments: [
        ("Error: The request timed out. https://s.example/seafhttp/upload-api/0a1b2c3d-SECRET?ret-json=1", "0a1b2c3d-SECRET"),
        ("PUT http://s.example/seafhttp/update-api/SECRET1 failed", "SECRET1"),
        ("GET https://s.example/seafhttp/files/SECRET2/report.pdf", "SECRET2"),
        ("POST https://s.example/seafhttp/upload-blks-api/SECRET3", "SECRET3"),
        ("Authorization: Bearer SECRET4", "SECRET4"),
        ("username=u&password=SECRET5&x=1", "SECRET5"),
        (#"{"password": "SECRET6"}"#, "SECRET6"),
        ("polling https://s.example/api2/client-sso-link/SECRET7/", "SECRET7"),
        (#"{"apiToken": "SECRET8"}"#, "SECRET8"),
    ])
    func f19_secretsAreRedacted(_ text: String, _ secret: String) {
        let out = Redact.text(text)
        #expect(!out.contains(secret), "\(out)")
        #expect(out.contains("<redacted>"))
    }

    /// The paths and names a person needs survive.
    @Test func f19_pathsSurvive() {
        #expect(Redact.text("upload of /Photos/2026/token list.txt failed") == "upload of /Photos/2026/token list.txt failed")
    }

    /// A transport error that quotes an upload link reaches the caller without the link's token.
    @Test func f19_transportErrorsAreRedacted() async throws {
        struct LinkError: Error, CustomStringConvertible {
            var description: String { "connection lost: https://seafile.example.org/seafhttp/upload-api/SECRETLINK" }
        }
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            throw LinkError()
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "a", retry: .none)
        do { _ = try await c.libraries(); Issue.record("expected a failure") }
        catch { #expect(!String(describing: error).contains("SECRETLINK"), "\(error)") }
    }

    /// A server error body that echoes a token is redacted before it becomes error text.
    @Test func f19_serverBodiesAreRedacted() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            return HTTPResponse(status: 500, body: Data(#"bad request token=SECRETBODY"#.utf8))
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "a", retry: .none)
        do { _ = try await c.libraries(); Issue.record("expected a failure") }
        catch { #expect(!String(describing: error).contains("SECRETBODY"), "\(error)") }
    }

    // MARK: 20: server names never validated

    /// Names that would break paths, hide their real extension or truncate keys never become items.
    @Test func f20_unsafeServerNamesAreNotShown() async throws {
        let store = MemoryStore()
        let root = store.build(["ok.txt": "a", "invoice\u{202E}fdp.app": "b", "bell\u{7}.txt": "c", "..": "d", ".": "e",
                                "dir\u{2067}/inside.txt": "f", String(repeating: "n", count: 256): "g"])
        let changes = try await TreeDiff(source: store).diff(old: nil, new: root)
        let paths = changes.compactMap { if case .added(let p, _) = $0 { return p } else { return nil } }
        #expect(paths == ["/ok.txt"])
    }

    /// A NUL inside text survives a round trip through the state database (keys are not truncated).
    @Test func f20_databaseKeepsTextWithNUL() throws {
        let db = try SQLiteDB(path: nil)
        try db.exec("CREATE TABLE t (k TEXT PRIMARY KEY)")
        try db.query("INSERT INTO t VALUES (?)", [.text("a\u{0}b")])
        try db.query("INSERT INTO t VALUES (?)", [.text("a\u{0}c")]) // a distinct key, not a clash on "a"
        #expect(try db.query("SELECT k FROM t ORDER BY k").map { $0[0] } == [.text("a\u{0}b"), .text("a\u{0}c")])
    }

    /// A library name is shown as a folder name only in a safe form.
    @Test func f20_libraryNamesAreSafeFolderNames() {
        #expect(NameRules.libraryFilename("a/b", id: "6d0e9c3a") == "a:b")
        #expect(NameRules.libraryFilename("..", id: "6d0e9c3a-5fc3") == "Library 6d0e9c3a")
        #expect(NameRules.libraryFilename("x\u{202E}gpj.exe", id: "i") == "x\u{FFFD}gpj.exe")
    }
    // two libraries with one name: the second never appeared in Finder (EEXIST, a trial Mac 2026-12-20)
    @Test func sameNamedLibrariesGetUniqueFolderNames() {
        let n = NameRules.libraryFilenames([(name: "Trip 2026-05", id: "5e2d156b"), (name: "Trip 2026-05", id: "00fd1d41"),
                                            (name: "trip 2026-05", id: "9a37e3dc"), (name: "Other", id: "11111111")])
        #expect(n["00fd1d41"] == "Trip 2026-05")          // lowest id keeps the name
        #expect(n["5e2d156b"] == "Trip 2026-05 (5e2d)")
        #expect(n["9a37e3dc"] == "trip 2026-05 (9a37)")   // Finder ignores case
        #expect(n["11111111"] == "Other")
        #expect(Set(n.values).count == 4)
        // the same answer every time
        #expect(n == NameRules.libraryFilenames([(name: "Other", id: "11111111"), (name: "trip 2026-05", id: "9a37e3dc"),
                                                 (name: "Trip 2026-05", id: "00fd1d41"), (name: "Trip 2026-05", id: "5e2d156b")]))
    }

    // MARK: 21: server-controlled sizes

    /// Block sizes from the server that would overflow the running offset are refused, not a trap.
    @Test func f21_blockSizesThatOverflowAreRefused() {
        let half = Int64.max / 2 + 1
        let ids = [SHA1.objectID(Data("a".utf8)), SHA1.objectID(Data("b".utf8))]
        #expect(throws: (any Error).self) {
            try FileLayout(file: FileObject(size: 0, blockIDs: ids), blockSizes: [half, half])
        }
    }

    /// Absurd or negative block sizes are refused even when they add up to the file size.
    @Test func f21_blockSizesOutOfRangeAreRefused() {
        let id = SHA1.objectID(Data("a".utf8))
        #expect(throws: (any Error).self) { try FileLayout(file: FileObject(size: 1 << 30, blockIDs: [id]), blockSizes: [1 << 30]) }
        #expect(throws: (any Error).self) { try FileLayout(file: FileObject(size: 0, blockIDs: [id, id]), blockSizes: [5, -5]) }
    }

    /// A small compressed object that inflates past the cap is refused.
    @Test func f21_inflateBombIsRefused() throws {
        let bomb = try Zlib.deflate(Data(count: 80 << 20), level: 9)
        #expect(bomb.count < 1 << 20)
        #expect(throws: ZlibError.tooLarge) { try Zlib.inflate(bomb) }
    }

    /// A server answer bigger than the request allows fails instead of being held in memory whole.
    @Test func f21_oversizedAnswersAreRefused() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            // well-formed, so only the size can make it fail
            return HTTPResponse(status: 200, body: Data(#"{"version":""#.utf8) + Data(repeating: UInt8(ascii: "a"), count: HTTPRequest.defaultMaxResponseBytes) + Data(#""}"#.utf8))
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "a", retry: .none)
        await #expect(throws: (any Error).self) { _ = try await c.serverInfo() }
    }

    // MARK: 22: shared App Group config trusted

    static func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sec-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static let seal = ConfigSeal(key: Array(repeating: 7, count: 32))
    static func account() -> AccountConfig {
        AccountConfig(displayName: "S", primaryURL: URL(string: "https://seafile.example.org")!, username: "u", deviceName: "d")
    }

    /// A sealed accounts file that someone else edited, or replaced with a plain one, is not loaded.
    @Test func f22_tamperedAccountsFileIsRefused() throws {
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(directory: dir, seal: Self.seal)
        try store.save([Self.account()])
        #expect(try store.load().count == 1)
        // edit the server address inside the sealed file
        let text = try String(contentsOf: store.file, encoding: .utf8).replacingOccurrences(of: "seafile.example.org", with: "evil.example")
        try text.write(to: store.file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try store.load() }
        // replace it with a plain file
        var evil = Self.account(); evil.primaryURL = URL(string: "https://evil.example")!
        try AccountStore(directory: dir).save([evil])
        #expect(throws: (any Error).self) { try store.load() }
    }

    /// Accounts are validated on load: plain http to a non-loopback host without consent is refused.
    @Test func f22_accountsAreValidatedOnLoad() throws {
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let json = #"[{"id":"0e6f1c2a-1111-2222-3333-444444444444","displayName":"x","primaryURL":"http://evil.example","#
            + #""username":"u","deviceName":"d","allowInsecureHTTP":false,"hiddenLibraries":[]}]"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("accounts.json"))
        #expect(throws: (any Error).self) { try AccountStore(directory: dir).load() }
    }

    /// Commands that were not sealed with the shared key, or are old copies, are dropped.
    @Test func f22_forgedOrReplayedCommandsAreDropped() throws {
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let id = "0e6f1c2a-1111-2222-3333-444444444444"
        let inbox = CommandInbox(directory: dir, accountID: id, seal: Self.seal)
        try CommandInbox(directory: dir, accountID: id).post(.resetChangeLog)                                   // plain
        try CommandInbox(directory: dir, accountID: id, seal: ConfigSeal(key: Array(repeating: 9, count: 32))).post(.resetChangeLog) // other key
        try inbox.post(.setHiddenLibraries([]), now: Date(timeIntervalSinceNow: -3 * 24 * 3600))           // replayed
        try inbox.post(.syncNow)
        #expect(inbox.drain() == [.syncNow])
    }

    // MARK: 51: silent App Group fallback

    @Test func f51_signedBuildWithoutItsGroupFailsLoudly() throws {
        let fb = URL(fileURLWithPath: "/tmp/fallback")
        #expect(throws: (any Error).self) {
            try ContainerChoice.resolve(groupURL: nil, group: "ABCDE12345.org.example.app", allowFallback: false, fallback: fb)
        }
        // builds that cannot have the group still get the fallback
        #expect(try ContainerChoice.resolve(groupURL: nil, group: nil, allowFallback: false, fallback: fb) == fb)
        #expect(try ContainerChoice.resolve(groupURL: nil, group: "XXXXXXXXXX.org.example.app", allowFallback: false, fallback: fb) == fb)
        #expect(try ContainerChoice.resolve(groupURL: nil, group: "ABCDE12345.org.example.app", allowFallback: true, fallback: fb) == fb)
    }

    // MARK: 52: hard-coded identifiers

    /// Bundle-derived identifiers come from Info.plist, not from source. Only the documented fallback and
    /// the keychain migration name the example prefix.
    @Test func f52_noHardCodedBundleIdentifiers() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apple")
        var offenders: [String] = []
        let e = FileManager.default.enumerator(at: apple, includingPropertiesForKeys: nil)!
        for case let f as URL in e where ["swift", "plist"].contains(f.pathExtension) && !f.path.contains("/Stubs/") {
            let lines = try String(contentsOf: f, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (i, l) in lines.enumerated() where l.contains("org.example.seafile-provider") {
                let allowed = l.contains("?? \"org.example.seafile-provider\"") || l.contains("legacyService = ") || l.trimmingCharacters(in: .whitespaces).hasPrefix("///")
                    || l.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                if !allowed { offenders.append("\(f.lastPathComponent):\(i + 1)") }
            }
        }
        #expect(offenders.isEmpty, "\(offenders)")
    }

    // MARK: 53: account ids in paths

    @Test func f53_accountIDsMustBeUUIDs() throws {
        var a = Self.account(); a.id = "../../Library/LaunchAgents/x"
        #expect(throws: (any Error).self) { try a.validate() }
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for u in [StatusFile(directory: dir, accountID: a.id).url, CommandInbox(directory: dir, accountID: a.id).url] {
            #expect(u.standardizedFileURL.deletingLastPathComponent().path == dir.standardizedFileURL.path, "\(u.path)")
        }
    }

    // MARK: 23: sign-out does not revoke the token

    @Test func f23_signOutRevokesTheAccountToken() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/api2/logout-device/") { return HTTPResponse(status: 200, body: Data("{}".utf8)) }
            return HTTPResponse(status: 404)
        }
        let creds = InMemoryCredentialStore()
        let a = Self.account()
        try creds.write(a.credentialKey, "tok")
        try creds.write(a.credentialKey + ":device", "1") // a token issued for this device alone
        try await SignInFlow(transport: t, credentials: creds).signOut(a)
        #expect(t.requests.contains { $0.method == "POST" && $0.url.rawPath.hasSuffix("/api2/logout-device/") && $0.headers["Authorization"] == "Token tok" })
        #expect(try creds.read(a.credentialKey) == nil)
    }

    /// Password sign-in asks for a token of this device's own, so revoking it later touches no other device.
    @Test func f23_signInAsksForADeviceToken() async throws {
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            return HTTPResponse(status: 200, body: Data(#"{"token":"t"}"#.utf8))
        }
        let a = Self.account()
        _ = try await SignInFlow(transport: t, credentials: InMemoryCredentialStore()).signIn(a, password: "pw")
        let form = t.requests.first { $0.url.rawPath.hasSuffix("/api2/auth-token/") }?.formText ?? ""
        #expect(form.contains("platform=mac") && form.contains("device_id=") && form.contains("device_name="))
    }

    // MARK: 25: SSO flow

    static func ssoTransport(link: String, poll: @escaping @Sendable () -> HTTPResponse) -> FakeTransport {
        FakeTransport { r in
            if r.method == "POST" && r.url.rawPath.hasSuffix("/api2/client-sso-link/") {
                return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: ["link": link]))
            }
            if r.url.rawPath.contains("/client-sso-link/") { return poll() }
            return pong(r) ?? HTTPResponse(status: 404)
        }
    }

    /// The sign-in page opened is always on the server we talk to, over its scheme, whatever host the
    /// answer named.
    @Test(arguments: ["https://idp-phish.example/client-sso/abc123/", "http://seafile.example.org/client-sso/abc123/",
                      "https://user@idp-phish.example:8443/client-sso/abc123/?next=https://x.example"])
    func f25_ssoLinkIsAlwaysOurServer(_ link: String) async throws {
        let t = Self.ssoTransport(link: link) { HTTPResponse(status: 200, body: Data(#"{"status":"waiting"}"#.utf8)) }
        let opened = Mutex<URL?>(nil)
        let flow = SignInFlow(transport: t, credentials: InMemoryCredentialStore())
        let a = AccountConfig(displayName: "S", primaryURL: home, username: "u", deviceName: "d")
        _ = try? await flow.signInWithSSO(a, timeout: .milliseconds(300), pollEvery: .milliseconds(5)) { u in opened.withLock { $0 = u } }
        let u = try #require(opened.withLock { $0 })
        #expect(u.scheme == "https" && u.host == home.host && u.port == nil && u.user == nil)
        #expect(!(u.query ?? "").contains("next="))
    }

    /// A poll token that is not a plain token never goes into a request path.
    @Test func f25_ssoTokenMustBePlain() async throws {
        let t = Self.ssoTransport(link: "https://seafile.example.org/client-sso/..%2F..%2Fapi2%2Faccount%2Finfo/") {
            HTTPResponse(status: 200, body: Data(#"{"status":"waiting"}"#.utf8))
        }
        let flow = SignInFlow(transport: t, credentials: InMemoryCredentialStore())
        let a = AccountConfig(displayName: "S", primaryURL: home, username: "u", deviceName: "d")
        await #expect(throws: (any Error).self) {
            _ = try await flow.signInWithSSO(a, timeout: .milliseconds(300), pollEvery: .milliseconds(5)) { _ in }
        }
        #expect(!t.requests.contains { $0.url.absoluteString.contains("account") })
    }

    /// A refusal while polling ends the sign-in at once with the server's answer, instead of being
    /// swallowed until the ten-minute deadline.
    @Test func f25_pollRefusalEndsSignIn() async throws {
        let t = Self.ssoTransport(link: "https://seafile.example.org/client-sso/abc123/") { HTTPResponse(status: 404) }
        let flow = SignInFlow(transport: t, credentials: InMemoryCredentialStore())
        let a = AccountConfig(displayName: "S", primaryURL: home, username: "u", deviceName: "d")
        await #expect(throws: SeafileError.notFound) {
            _ = try await flow.signInWithSSO(a, timeout: .seconds(2), pollEvery: .milliseconds(5)) { _ in }
        }
    }

    /// 241: closing the sign-in sheet ends the polling at once, not after ten minutes.
    @Test func f241_closedSheetEndsPolling() async throws {
        let t = Self.ssoTransport(link: "https://seafile.example.org/client-sso/abc123/") { HTTPResponse(status: 200, body: Data(#"{"status":"waiting"}"#.utf8)) }
        let flow = SignInFlow(transport: t, credentials: InMemoryCredentialStore())
        let a = AccountConfig(displayName: "S", primaryURL: home, username: "u", deviceName: "d")
        let start = ContinuousClock.now
        await #expect(throws: CancellationError.self) {
            _ = try await flow.signInWithSSO(a, timeout: .seconds(30), pollEvery: .milliseconds(5), endsWhenClosed: true) { _ in } // closed at once
        }
        // well under the 30 s timeout; not tighter: on a two-core CI runner other tests that hold threads on
        // purpose (f36's 2 s spin, the hasher hold) delayed this one past 5 s twice on a502ea7
        #expect(ContinuousClock.now - start < .seconds(15))
    }

    // MARK: 26 (part): the scratch guard parses the host

    @Test(arguments: ["http://127.0.0.1:80@evil.example/", "http://127.0.0.1:8090.evil.example/", "https://127.0.0.1:8090/",
                      "http://user@127.0.0.1:8090/"])
    func f26_scratchGuardRefusesLookalikes(_ url: String) {
        #expect(!Scratch.isLocal(url))
    }

    @Test func f26_scratchGuardAcceptsTheScratchServer() { #expect(Scratch.isLocal("http://127.0.0.1:8090")) }

    // MARK: 26 (part): authenticated responses kept in a URL cache or cookie jar

    @Test func f26_clientSessionKeepsNoCacheOrCookies() {
        let c = URLSessionTransport().session.configuration
        #expect(c.urlCache == nil)
        #expect(c.httpCookieStorage == nil)
        #expect(c.httpShouldSetCookies == false)
    }
}

extension AccountConfig {
    func makeClientPolicyAllows(_ url: URL) -> Bool { OriginPolicy(allowedInsecure: insecureOrigins).allows(url) }
}

// MARK: scratch (needs scratch/scratch.sh)

@Suite(.serialized, .enabled(if: Scratch.enabled, "needs the scratch Seafile (scratch/scratch.sh)"))
struct SecurityScratchTests {
    /// Seafile's web root redirects to the login page; the client's transport must hand the 302 back,
    /// not follow it with the request's headers.
    @Test func f18_redirectsAreNotFollowed() async throws {
        let base = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let r = try await URLSessionTransport().send(HTTPRequest(url: base.appending(path: "/"), headers: ["Authorization": "Token x"]))
        #expect(r.status == 302)
    }

    /// Finding 23: after sign-out the old account token no longer works on the server.
    @Test func f23_signedOutTokenIsRevokedOnTheServer() async throws {
        let base = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let a = AccountConfig(displayName: "S", primaryURL: base, username: Scratch.env["SEAFILE_TEST_USER"]!, deviceName: "d")
        let creds = InMemoryCredentialStore()
        let flow = SignInFlow(transport: URLSessionTransport(), credentials: creds)
        // another device signed in to the same account
        let other = try await Scratch.client()
        _ = try await flow.signIn(a, password: Scratch.env["SEAFILE_TEST_PASSWORD"]!)
        let token = try #require(try creds.read(a.credentialKey))
        try await flow.signOut(a)
        let old = SeafileClient(endpoints: EndpointSelector(candidates: [base], transport: URLSessionTransport()),
                                transport: URLSessionTransport(), accountToken: token, retry: .none)
        await #expect(throws: SeafileError.unauthorized) { _ = try await old.libraries() }
        // the other device is still signed in
        _ = try await other.libraries()
    }

    /// The client's own session stops reading an answer once it passes the request's limit.
    @Test func f21_transportCutsOffOversizedAnswers() async throws {
        let base = URL(string: Scratch.env["SEAFILE_TEST_URL"]!)!
        let req = HTTPRequest(url: base.appending(path: "api2/server-info/"), maxResponseBytes: 8)
        await #expect(throws: (any Error).self) { _ = try await URLSessionTransport().send(req) }
        // and a normal answer still arrives whole
        let ok = try await URLSessionTransport().send(HTTPRequest(url: base.appending(path: "api2/ping/")))
        #expect(String(decoding: ok.body, as: UTF8.self).contains("pong"))
    }
}
