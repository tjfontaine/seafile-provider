import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 245b: Seahub 21aedca0e refuses a move, merge move or mkdir that lands on a case twin in a
/// case-insensitive library (409 name_collision, as renames), and the library lists carry
/// case_insensitive_names (the fork's client contract).
@Suite struct CaseTwinTests {
    // the client folds names as the fork does: the fork's own vectors (glib, x/text and Seahub agree on them)
    @Test func f245b_caseKeyMatchesTheForkVectors() throws {
        let o = try #require(try JSONSerialization.jsonObject(with: Fixtures.data("case_fold_vectors.json")) as? [String: Any])
        for g in o["groups"] as? [[String: Any]] ?? [] {
            let names = g["same"] as? [String] ?? []
            let keys = Set(names.map(NameRules.caseKey))
            #expect(keys.count == 1, "\(g["why"] ?? ""): \(names) -> \(keys)")
        }
        for d in o["distinct"] as? [[String: Any]] ?? [] {
            let a = d["a"] as? String ?? "", b = d["b"] as? String ?? ""
            #expect(NameRules.caseKey(a) != NameRules.caseKey(b), "\(d["why"] ?? ""): \(a) / \(b)")
        }
        #expect(NameRules.caseKey("\u{13A0}x.TXT") == NameRules.caseKey("\u{13A0}X.txt")) // folding around Cherokee still applies
    }

    // the library list's flag is used: no repo-info call per library
    @Test func f245b_libraryListCarriesTheFlag() async throws {
        let list = #"[{"id":"\#(repo.value)","name":"L","type":"repo","permission":"rw","encrypted":false,"head_commit_id":"\#(String(repeating: "a", count: 40))","version":1,"mtime":1,"case_insensitive_names":true}]"#
        let t = FakeTransport { r in
            if let p = pong(r) { return p }
            if r.url.rawPath.hasSuffix("/api2/repos/") { return HTTPResponse(status: 200, body: Data(list.utf8)) }
            return HTTPResponse(status: 404)
        }
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "x", retry: fast)
        #expect(try await c.libraries().first?.caseInsensitiveNames == true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ct-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let e = try await SyncEngine(client: c, store: try StateStore(path: dir.appendingPathComponent("s.db").path), deviceName: "Test Mac")
        _ = try await e.refreshLibraries()
        #expect(await e.caseInsensitive(repo))
        #expect(!t.requests.contains { $0.url.rawPath.hasSuffix("/api2/repos/\(repo.value)/") })
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct CaseTwinScratchTests {
    typealias R = ReviewScratchTests

    static func caseInsensitive(_ env: R.Env, _ repo: RepoID? = nil) async throws -> Bool {
        guard try await env.client.serverInfo().supportsCaseInsensitiveNames else { return false }
        let r = repo ?? env.repo
        _ = try await env.other.send("api/v2.1/repos/\(r.value)/name-case/", method: "PUT",
                                     headers: ["Content-Type": "application/json"], body: Data(#"{"case_insensitive": true}"#.utf8))
        return true
    }
    static func query(_ r: HTTPRequest, _ name: String) -> String? {
        URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
    static func names(_ env: R.Env, _ repo: RepoID, _ dir: String) async throws -> Set<String> {
        Set(try await env.other.listDirectory(repo, path: dir).map(\.name))
    }

    // a twin made between the engine's look and its mkdir: the 409 is taken as finding it, so the new
    // folder merges into the twin (before: the create failed with name_collision)
    @Test func f245b_mkdirRaceMergesIntoTheTwin() async throws {
        try await R.withEngine("f245b-mkdir") { env in
            guard try await Self.caseInsensitive(env) else { return }
            _ = try await env.engine.refreshLibraries()
            let once = Mutex(false), other = env.other, repo = env.repo
            env.hooks.set(before: { r in
                if r.method == "POST", r.formText.contains("operation=mkdir"), Self.query(r, "p") == "/docs",
                   once.withLock({ let f = !$0; $0 = true; return f }) {
                    try await other.makeDirectory(repo, path: "/Docs")
                }
                return .pass
            })
            let made = try await env.engine.create(in: env.lib, name: "docs", isDirectory: true, stagedFile: nil, mtime: nil)
            env.hooks.clear()
            #expect(made.filename == "Docs")
            #expect(try await Self.names(env, env.repo, "/") == ["Docs"])
        }
    }

    // a twin made at the target while a move to another folder is under way: the move is refused as a
    // rename is, and the item goes back to its own name and folder (before: it stayed parked in the
    // target under .sfp-moving-...)
    @Test func f245b_moveRaceLeavesTheItemWhereItWas() async throws {
        try await R.withEngine("f245b-move") { env in
            guard try await Self.caseInsensitive(env) else { return }
            try await env.other.makeDirectory(env.repo, path: "/a")
            try await env.other.makeDirectory(env.repo, path: "/dst")
            _ = try await R.put(env, "/a", "x.txt", Data("x".utf8))
            _ = try await env.engine.refreshLibraries()
            _ = try await env.engine.sync(env.repo)
            let e = env.engine
            let x = try #require(await e.map.id(repo: env.repo, path: "/a/x.txt"))
            let dst = try #require(await e.map.id(repo: env.repo, path: "/dst"))
            let once = Mutex(false), other = env.other, repo = env.repo
            env.hooks.set(before: { r in
                if r.method == "POST", r.formText.contains("operation=rename"), r.formText.contains("newname=x.txt"),
                   (Self.query(r, "p") ?? "").hasPrefix("/dst/.sfp-moving-"), once.withLock({ let f = !$0; $0 = true; return f }) {
                    _ = try await other.upload(repo, parentDir: "/dst", name: "X.txt", source: DataSource(Data("X".utf8)), precondition: .mustNotExist)
                }
                return .pass
            })
            await #expect(throws: (any Error).self) { _ = try await e.move(x, toParent: dst, newName: "x.txt") }
            env.hooks.clear()
            #expect(once.withLock { $0 }, "the final rename was not reached")
            #expect(try await Self.names(env, env.repo, "/a") == ["x.txt"])
            #expect(try await Self.names(env, env.repo, "/dst") == ["X.txt"])
        }
    }

    // the same for a move into another library whose rename meets a twin: it goes back to the source
    // library (before: it stayed in the target under its old name)
    @Test func f245b_moveAcrossRaceGoesBack() async throws {
        try await R.withEngine("f245b-across") { env in
            guard try await env.client.serverInfo().supportsCaseInsensitiveNames else { return }
            let target = try await env.other.createLibrary(name: "review-f245b-target-\(UInt32.random(in: 0...UInt32.max))")
            do {
                guard try await Self.caseInsensitive(env, target) else { return }
                _ = try await R.put(env, "/", "x.txt", Data("x".utf8))
                _ = try await env.engine.refreshLibraries()
                _ = try await env.engine.sync(env.repo)
                _ = try await env.engine.sync(target)
                let e = env.engine
                let x = try #require(await e.map.id(repo: env.repo, path: "/x.txt"))
                let once = Mutex(false), other = env.other
                env.hooks.set(before: { r in
                    if r.method == "POST", r.url.path.contains(target.value), r.formText.contains("operation=rename"),
                       r.formText.contains("newname=y.txt"), once.withLock({ let f = !$0; $0 = true; return f }) {
                        _ = try await other.upload(target, parentDir: "/", name: "Y.txt", source: DataSource(Data("Y".utf8)), precondition: .mustNotExist)
                    }
                    return .pass
                })
                await #expect(throws: (any Error).self) { _ = try await e.move(x, toParent: .library(target), newName: "y.txt") }
                env.hooks.clear()
                #expect(once.withLock { $0 }, "the rename in the target was not reached")
                #expect(try await Self.names(env, env.repo, "/") == ["x.txt"])
                #expect(try await Self.names(env, target, "/") == ["Y.txt"])
            } catch { env.hooks.clear(); try? await env.other.deleteLibrary(target); throw error }
            try await env.other.deleteLibrary(target)
        }
    }
}
