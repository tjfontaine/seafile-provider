import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// P0 2026-12-19 (production, build 7de4720): a .DS_Store that another client had put on the server was
/// listed like any file. Finder rewrote it, the system sent deleteItem for the server item, and delete()
/// sent DELETE ...?p=/.DS_Store in two libraries shared with the person. Now names that stay on each Mac
/// are never items in Finder, and a write to one finishes here with nothing sent. Libraries the person
/// doesn't own are read-only unless they allow changes.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct LocalOnlyNamesScratchTests {
    typealias R = ReviewScratchTests
    typealias P = PackageScratchTests

    /// The server's junk files, as another client leaves them. ("Icon\r" is not among them: the server
    /// stores it as "Icon", an ordinary name.)
    static let junk = [".DS_Store", "._photo.jpg", ".localized", ".~lock.report.odt#"]

    @Test func p0_serverJunkIsNeverListedNorWritten() async throws {
        try await R.withEngine("p0junk") { env in
            let e = env.engine
            try await env.other.makeDirectory(env.repo, path: "/Shared")
            for n in Self.junk { _ = try await R.put(env, "/Shared", n, Data("junk \(n)".utf8)) }
            _ = try await R.put(env, "/Shared", "real.txt", Data("real".utf8))
            let anchor = try await e.currentAnchor()
            _ = try await e.sync(env.repo)
            let folder = try #require(await e.allItems().first { $0.path == "/Shared" })
            // not listed: children, the working set, the item itself
            let kids = try await e.children(of: folder.id).map(\.filename)
            #expect(kids == ["real.txt"], "\(kids.map { $0.debugDescription })")
            #expect(await e.allItems().contains { Self.junk.contains($0.filename) } == false)
            let ds = try #require(await e.map.id(repo: env.repo, path: "/Shared/.DS_Store"), "the map keeps it")
            #expect(await e.item(ds) == nil)
            if case .changes(let up, _, _, _) = try await e.changes(after: anchor) {
                #expect(up.contains { Self.junk.contains($0.filename) } == false)
            }
            // the second line: whatever the system still holds, nothing reaches the server
            let before = env.hooks
            let sent = Mutex(0)
            before.set(before: { req in
                if req.method != "GET" { sent.withLock { $0 += 1 } }
                return .pass
            })
            #expect(try await e.delete(ds, baseContentVersion: nil, recursive: false))
            let staged = try R.stage(env, Data("finder's view settings".utf8))
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.modifyContents(ds, baseContentVersion: nil, stagedFile: staged, mtime: nil)
            }
            await #expect(throws: EngineError.excludedFromSync) { _ = try await e.move(ds, toParent: folder.id, newName: "renamed") }
            await #expect(throws: EngineError.excludedFromSync) { _ = try await e.move(ds, toParent: .trash, newName: ".DS_Store") }
            // nor is a file given such a name on the server
            let real = try #require(await e.map.id(repo: env.repo, path: "/Shared/real.txt"))
            await #expect(throws: EngineError.self) { _ = try await e.move(real, toParent: folder.id, newName: ".DS_Store") }
            // a create with such a name stays here, as before
            let staged2 = try R.stage(env, Data("new view settings".utf8))
            await #expect(throws: EngineError.excludedFromSync) {
                _ = try await e.create(in: folder.id, name: "._real.txt", isDirectory: false, stagedFile: staged2, mtime: nil)
            }
            before.clear()
            #expect(sent.withLock { $0 } == 0, "no write request at all")
            for n in Self.junk { #expect(try await R.content(env, "/Shared/" + n) == Data("junk \(n)".utf8)) }
            #expect(try await R.content(env, "/Shared/real.txt") == Data("real".utf8))
        }
    }

    /// Items an earlier build listed with such names are reported deleted once, so the system drops them.
    @Test func p0_junkListedBeforeIsDroppedOnce() async throws {
        try await R.withEngine("p0once") { env in
            let e = env.engine
            _ = try await R.put(env, "/", ".DS_Store", Data("x".utf8))
            _ = try await e.sync(env.repo)
            let ds = try #require(await e.map.id(repo: env.repo, path: "/.DS_Store"))
            let anchor = try await e.currentAnchor()
            try await e.store.setMeta(SyncEngine.junkHiddenKey, nil) // as after 7de4720
            await e.hideJunkOnce()
            guard case .changes(_, let del, _, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(del.contains(ds))
            let again = try await e.currentAnchor()
            await e.hideJunkOnce()
            guard case .changes(_, let del2, _, _) = try await e.changes(after: again) else { Issue.record("expired"); return }
            #expect(del2.isEmpty, "once")
        }
    }

    /// A package's local-only files are not sent, and the server's are not removed for being absent here.
    @Test func p0_packageJunkStaysWhereItIs() async throws {
        try await R.withEngine("p0pkg") { env in
            let e = env.engine
            let tree = try P.makeTree(env, ["TXT.rtf": "a", ".DS_Store": "local view", "._TXT.rtf": "fork"])
            let pkg = try await e.create(in: env.lib, name: "Note.rtfd", isDirectory: true, stagedFile: tree, mtime: nil)
            #expect(try await P.serverFiles(env, "/Note.rtfd") == ["TXT.rtf": "a"])
            _ = try await R.put(env, "/Note.rtfd", ".DS_Store", Data("server view".utf8))
            _ = try await e.sync(env.repo)
            let edit = try P.makeTree(env, ["TXT.rtf": "b"])
            _ = try await e.modifyContents(pkg.id, baseContentVersion: nil, stagedFile: edit, mtime: nil)
            #expect(try await P.serverFiles(env, "/Note.rtfd") == ["TXT.rtf": "b", ".DS_Store": "server view"])
        }
    }

    /// A library the person doesn't own (shared with them, read-write) is read-only in Finder, and no write
    /// reaches it, until they allow changes to it.
    @Test func p0_sharedLibraryIsReadOnlyUntilAllowed() async throws {
        try await R.withEngine("p0shared") { env in
            let e = env.engine
            _ = try await R.put(env, "/", "theirs.txt", Data("theirs".utf8))
            try await env.other.makeDirectory(env.repo, path: "/Existing")
            _ = try await R.put(env, "/Existing", "keep.txt", Data("keep".utf8))
            // the server lists this library as shared with the person ("srepo"), read-write
            let repo = env.repo.value, inner = env.hooks.inner
            env.hooks.set(before: { req in
                guard req.method == "GET", req.url.path.hasSuffix("api2/repos") || req.url.path.hasSuffix("api2/repos/") else { return .pass }
                var r = try await inner.send(req)
                if var list = try JSONSerialization.jsonObject(with: r.body) as? [[String: Any]] {
                    for i in list.indices where list[i]["id"] as? String == repo { list[i]["type"] = "srepo"; list[i]["permission"] = "rw" }
                    r.body = try JSONSerialization.data(withJSONObject: list)
                }
                return .answer(r)
            })
            _ = try await e.refreshLibraries()
            _ = try await e.sync(env.repo)
            let lib = try #require(await e.libraries[env.repo])
            #expect(!lib.isOwned && !lib.isReadOnly)
            #expect(await e.item(env.lib)?.readOnly == true)
            let original = try #require(await e.map.id(repo: env.repo, path: "/Existing"))
            let found = try await e.create(in: env.lib, name: "Existing", isDirectory: true, stagedFile: nil,
                                           mtime: nil, template: "import-folder", systemPackage: false, mayAlreadyExist: true)
            #expect(found.id == original && found.readOnly)
            await #expect(throws: EngineError.self) {
                _ = try await e.create(in: env.lib, name: "Existing", isDirectory: true, stagedFile: nil,
                                       mtime: nil, template: "different", systemPackage: false, mayAlreadyExist: true)
            }
            await #expect(throws: EngineError.self) {
                _ = try await e.create(in: env.lib, name: "Existing", isDirectory: true, stagedFile: nil,
                                       mtime: nil, template: "import-folder", systemPackage: true, mayAlreadyExist: true)
            }
            for name in ["Missing", "theirs.txt", "existing"] {
                await #expect(throws: EngineError.self) {
                    _ = try await e.create(in: env.lib, name: name, isDirectory: true, stagedFile: nil,
                                           mtime: nil, template: "other", systemPackage: false, mayAlreadyExist: true)
                }
            }
            #expect(try await R.content(env, "/Existing/keep.txt") == Data("keep".utf8))
            let f = try #require(await e.map.id(repo: env.repo, path: "/theirs.txt"))
            #expect(await e.item(f)?.readOnly == true)
            await #expect(throws: EngineError.self) { _ = try await e.delete(f, baseContentVersion: nil, recursive: false) }
            let staged = try R.stage(env, Data("mine".utf8))
            await #expect(throws: EngineError.self) {
                _ = try await e.create(in: env.lib, name: "mine.txt", isDirectory: false, stagedFile: staged, mtime: nil)
            }
            #expect(try await R.content(env, "/theirs.txt") == Data("theirs".utf8))
            #expect(try await R.content(env, "/mine.txt") == nil)
            // the message says why and where to change it, and is tagged for the public log
            do { try await e.checkWritable(env.repo) } catch EngineError.notAllowed(let why) {
                #expect(why.contains("shared with you") && why.contains("Allow Changes"))
                #expect(EngineError.reasonTag(why) == "shared read-only")
            }
            // allowed in Settings: writable
            await e.setWritableShared([env.repo])
            #expect(await e.item(f)?.readOnly == false)
            let staged2 = try R.stage(env, Data("mine".utf8))
            _ = try await e.create(in: env.lib, name: "mine.txt", isDirectory: false, stagedFile: staged2, mtime: nil)
            #expect(try await R.content(env, "/mine.txt") == Data("mine".utf8))
            env.hooks.clear()
        }
    }
}

/// The three ways a server can't be reached, told apart (P1 2026-12-19).
@Suite struct NetworkFailureTests {
    @Test func p1_dnsRefusedAndDeniedAreTold() {
        let dns = NSError(domain: NSURLErrorDomain, code: -1003)
        #expect(SeafileError.network(dns, host: "h") == .hostNotFound("h"))
        #expect(SeafileError.network(NSError(domain: NSURLErrorDomain, code: -1006), host: "h") == .hostNotFound("h"))
        let refused = NSError(domain: NSURLErrorDomain, code: -1004,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED))])
        #expect(SeafileError.network(refused, host: "h") == .connectionRefused("h"))
        let cf = NSError(domain: NSURLErrorDomain, code: -1004,
                         userInfo: ["_kCFStreamErrorDomainKey": NSNumber(value: 1), "_kCFStreamErrorCodeKey": NSNumber(value: Int(ECONNREFUSED))])
        #expect(SeafileError.network(cf, host: "h") == .connectionRefused("h"))
        // a timeout is none of them
        #expect(SeafileError.network(NSError(domain: NSURLErrorDomain, code: -1001), host: "h") == nil)

        // each has its own sentence; only an unreachable local host gets the "may be" hint
        let nf = SignInProblem.message(SeafileError.hostNotFound("files.example.org"), host: "files.example.org", mayBeLocal: true)
        #expect(nf.contains("can't be found") && !nf.contains("Local Network"))
        let rf = SignInProblem.message(SeafileError.connectionRefused("files.example.org"), host: "files.example.org", mayBeLocal: true)
        #expect(rf.contains("refused the connection") && !rf.contains("Local Network"))
        let dn = SignInProblem.message(SeafileError.localNetworkDenied("files.example.org"), host: "files.example.org", mayBeLocal: true)
        #expect(dn.contains("blocking Seafile from your local network") && dn.contains("Privacy & Security › Local Network"))
        let un = SignInProblem.message(SeafileError.unreachable(["files.example.org"]), host: "files.example.org", mayBeLocal: true)
        #expect(un.contains(LocalNetwork.hint))
        #expect(Set([nf, rf, dn, un]).count == 4)
        // a raw URL error classifies the same way
        #expect(SignInProblem.cause(dns) == .hostNotFound)
        // an onboarding failure names its step and cause in the log
        #expect(Redact.code(OnboardingFailure(.signIn, dns)) == "OnboardingFailure.signIn(hostNotFound)")
    }
}

/// A name that doesn't resolve, against the real resolver: hostNotFound, not "unreachable".
@Suite struct NetworkFailureLiveTests {
    @Test func p1_aNameThatDoesNotResolveIsHostNotFound() async throws {
        let flow = SignInFlow(transport: URLSessionTransport(), credentials: InMemoryCredentialStore())
        let a = AccountConfig(displayName: "x", primaryURL: URL(string: "https://no-such-host.invalid")!, username: "u", deviceName: "d")
        do { _ = try await flow.inspect(a); Issue.record("resolved") }
        catch { #expect(error as? SeafileError == .hostNotFound("no-such-host.invalid"), "\(error)") }
        // a refused port on loopback
        let b = AccountConfig(displayName: "x", primaryURL: URL(string: "http://127.0.0.1:9")!, username: "u", deviceName: "d")
        do { _ = try await flow.inspect(b); Issue.record("connected") }
        catch { print("p1 loopback refused:", Redact.code(error)) }
    }
}
