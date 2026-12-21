import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 186: the house fork's stable server file ids. Fixtures are shaped exactly like the client
/// contract (docs: seafile-forks "Client contract"); stock answers keep today's behaviour.
@Suite struct FileIDClientTests {
    func client(_ t: FakeTransport) -> SeafileClient {
        SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: t), transport: t, accountToken: "acct", retry: fast)
    }
    static func json(_ s: String, status: Int = 200) -> HTTPResponse { HTTPResponse(status: status, body: Data(s.utf8)) }

    @Test func detectsTheFeatureOnlyWithVersionOne() async throws {
        let answers = [
            #"{"version":"13.0.32","features":["seafile-basic","file-id"],"file_id_version":1}"#: true,
            #"{"version":"13.0.32","features":["seafile-basic"]}"#: false,            // stock
            #"{"version":"13.0.32","features":["file-id"],"file_id_version":2}"#: false, // a later contract
            #"{"version":"13.0.32","features":["seafile-basic"],"file_id_version":1}"#: false,
        ]
        for (body, expected) in answers {
            let t = FakeTransport { r in pong(r) ?? Self.json(body) }
            #expect(try await client(t).serverInfo().supportsFileID == expected, "\(body)")
        }
    }

    @Test func ids() {
        #expect(ServerFileID("0f3c5c9e2b1d4a6f8e7d6c5b4a392817")?.raw == "0f3c5c9e2b1d4a6f8e7d6c5b4a392817")
        #expect(ServerFileID("0F3C5C9E-2B1D-4A6F-8E7D-6C5B4A392817")?.raw == "0f3c5c9e2b1d4a6f8e7d6c5b4a392817")
        #expect(ServerFileID("0f3c") == nil)
        #expect(ServerFileID("zz3c5c9e2b1d4a6f8e7d6c5b4a392817") == nil)
        #expect(ServerFileID("０f3c5c9e2b1d4a6f8e7d6c5b4a39281") == nil) // fullwidth digit
    }

    @Test func listingCarriesIdsAndNulls() async throws {
        let body = #"""
        {"user_perm":"rw","dir_id":"1111111111111111111111111111111111111111","dirent_list":[
          {"type":"dir","id":"2222222222222222222222222222222222222222","name":"Docs","mtime":1700000000,"permission":"rw","parent_dir":"/","dir_uuid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          {"type":"file","id":"3333333333333333333333333333333333333333","name":"a.txt","mtime":1700000001,"permission":"rw","parent_dir":"/","size":5,"modifier_email":"x@example.invalid","file_uuid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          {"type":"file","id":"4444444444444444444444444444444444444444","name":"b.txt","mtime":1700000002,"permission":"rw","parent_dir":"/","size":6,"file_uuid":null}
        ]}
        """#
        let t = FakeTransport { r in pong(r) ?? Self.json(body) }
        let list = try await client(t).listEntries(repo, path: "/")
        #expect(list.map(\.dirent.name) == ["Docs", "a.txt", "b.txt"])
        #expect(list.map(\.serverID?.raw) == ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", nil])
        // the listing callers that ignore ids see the same dirents as before
        #expect(try await client(t).listDirectory(repo, path: "/") == list.map(\.dirent))
    }

    @Test func changeLogPage() async throws {
        let body = #"""
        {"repo_id":"6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c","cursor":42,"has_more":true,"caught_up":false,"reset_required":false,
         "processed_commit_id":"cccccccccccccccccccccccccccccccccccccccc","head_commit_id":"dddddddddddddddddddddddddddddddddddddddd","limit":2,
         "changes":[
          {"seq":41,"commit_id":"cccccccccccccccccccccccccccccccccccccccc","op":"move","uuid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","is_dir":true,"path":"/New","old_path":"/Old","superseded":false},
          {"seq":42,"commit_id":"cccccccccccccccccccccccccccccccccccccccc","op":"modify","uuid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","is_dir":false,"path":"/New/a.txt","old_path":null,"superseded":false,"obj_id":"3333333333333333333333333333333333333333","size":5,"mtime":1700000003},
          {"seq":43,"commit_id":"cccccccccccccccccccccccccccccccccccccccc","op":"delete","uuid":null,"is_dir":false,"path":"/x.sdoc","old_path":null,"superseded":false},
          {"seq":44,"commit_id":"cccccccccccccccccccccccccccccccccccccccc","op":"rename-ish","uuid":null,"is_dir":false,"path":"/y","old_path":null,"superseded":false},
          {"seq":45,"commit_id":"cccccccccccccccccccccccccccccccccccccccc","op":"move","uuid":null,"is_dir":false,"path":"/z","superseded":false}
         ]}
        """#
        let t = FakeTransport { r in pong(r) ?? Self.json(body) }
        let page = try await client(t).fileIDChanges(repo, since: "40", limit: 2)
        let q = URLComponents(url: try #require(t.requests.last).url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(q.first { $0.name == "since" }?.value == "40" && q.first { $0.name == "limit" }?.value == "2")
        #expect(t.requests.last?.url.rawPath.hasSuffix("/api/v2.1/repos/\(repo.value)/file-ids/changes/") == true)
        #expect(page.cursor == "42" && page.hasMore && !page.caughtUp && !page.resetRequired)
        #expect(page.processedCommitID?.hex == String(repeating: "c", count: 40))
        #expect(page.changes.map(\.op) == [.move, .modify, .delete, .reset, .reset]) // unknown op and a move without old_path: reset
        #expect(page.changes[0].oldPath == "/Old" && page.changes[0].path == "/New" && page.changes[0].isDirectory)
        #expect(page.changes[1].objectID?.hex == String(repeating: "3", count: 40) && page.changes[1].size == 5)
        #expect(page.changes[2].uuid == nil)
    }

    @Test func firstCallTakesOnlyTheCursorAndAnEmptyLogStartsAtZero() async throws {
        let t = FakeTransport { r in
            pong(r) ?? Self.json(#"{"limit":500,"processed_commit_id":null,"head_commit_id":null,"caught_up":false,"reset_required":false,"has_more":false,"changes":[],"cursor":null,"repo_id":"x"}"#)
        }
        let page = try await client(t).fileIDChanges(repo, since: nil)
        #expect(page.cursor == "0" && page.changes.isEmpty)
        let q = URLComponents(url: try #require(t.requests.last).url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(!q.contains { $0.name == "since" })
    }

    @Test func resolve() async throws {
        let id = try #require(ServerFileID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
        let live = FakeTransport { r in
            pong(r) ?? Self.json(#"{"file_uuid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo_id":"6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c","path":"/New/a.txt","is_dir":false,"deleted":false}"#)
        }
        #expect(try await client(live).resolveFileID(id, repo: repo) == .live(repo: repo, path: "/New/a.txt", isDirectory: false))
        let q = URLComponents(url: try #require(live.requests.last).url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(q.first { $0.name == "repo_id" }?.value == repo.value)
        let gone = FakeTransport { r in
            pong(r) ?? Self.json(#"{"file_uuid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo_id":"6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c","path":"/a.txt","is_dir":false,"deleted":true}"#, status: 410)
        }
        #expect(try await client(gone).resolveFileID(id, repo: nil) == .deleted)
        let unknown = FakeTransport { r in pong(r) ?? Self.json(#"{"error_msg":"File id not found."}"#, status: 404) }
        #expect(try await client(unknown).resolveFileID(id, repo: nil) == .unknown)
    }
}

/// The pairing: a tree diff, the server's log for the same span, and the identity map afterwards.
@Suite struct FileIDPairingTests {
    static let c1 = ObjectID(String(repeating: "1", count: 40))!
    static let c2 = ObjectID(String(repeating: "2", count: 40))!
    static func u(_ n: Int) -> ServerFileID { ServerFileID(String(format: "%032x", n))! }
    static func ev(_ op: FileIDChange.Op, _ path: String, from: String? = nil, dir: Bool = false, commit: ObjectID = c1,
                   uuid: Int? = 1, superseded: Bool = false) -> FileIDChange {
        FileIDChange(seq: 0, commitID: commit, op: op, uuid: uuid.map(u), isDirectory: dir, path: path, oldPath: from, superseded: superseded)
    }

    struct Outcome {
        var before: [String: ItemID]
        var after: [String: ItemID]
        var update: IdentityUpdate
        var map: IdentityMap
        var paired: Int, split: Int
    }

    static func known(_ m: IdentityMap, hasServerID: (@Sendable (String) -> Bool)? = nil) -> FileIDPairing.Known {
        FileIDPairing.Known(kind: { p in m.id(repo: repo, path: p).flatMap { m.record($0) }?.entry.isDirectory },
                            below: { p in m.id(repo: repo, path: p).map { m.subtree(of: $0).map(\.path).filter { $0 != p } } ?? [] },
                            hasServerID: hasServerID)
    }

    /// Applies before, then the diff to after (rewritten with `log` unless nil), and returns ids by path.
    static func run(_ before: [String: String?], _ after: [String: String?], log: [FileIDChange]?,
                    dirty: [String] = [], hasServerID: (@Sendable (String) -> Bool)? = nil) async throws -> Outcome {
        let s = MemoryStore()
        let a = s.build(before), b = s.build(after)
        var m = IdentityMap()
        _ = m.apply(try await TreeDiff(source: s).diff(old: nil, new: a), repo: repo)
        for p in dirty { m.markDirty(try #require(m.id(repo: repo, path: p))) }
        let ids = { (m: IdentityMap) in Dictionary(uniqueKeysWithValues: m.records(inLibrary: repo).map { ($0.path, $0.id) }) }
        let before = ids(m)
        var changes = try await TreeDiff(source: s).diff(old: a, new: b)
        var paired = 0, split = 0
        if let log {
            let r = FileIDPairing.rewrite(changes, log: FileIDPairing.steps(log), known: known(m, hasServerID: hasServerID))
            changes = r.changes; paired = r.paired; split = r.split
        }
        let up = m.apply(changes, repo: repo)
        // what the map holds is exactly the new tree (nothing left behind under a moved folder)
        let tree = Set(try await flatten(s, b).keys)
        #expect(Set(m.records(inLibrary: repo).map(\.path)) == tree, "map and tree differ")
        #expect(m.pathsAreUnique)
        return Outcome(before: before, after: ids(m), update: up, map: m, paired: paired, split: split)
    }

    @Test func renameAndEditInOneCommitKeepsTheItem() async throws {
        let stock = try await Self.run(["/a.txt": "v1"], ["/b.txt": "v2, longer"], log: nil)
        #expect(stock.after["/b.txt"] != stock.before["/a.txt"]) // what a stock server gets: a new item
        let o = try await Self.run(["/a.txt": "v1"], ["/b.txt": "v2, longer"], log: [Self.ev(.move, "/b.txt", from: "/a.txt")])
        #expect(o.after["/b.txt"] == o.before["/a.txt"] && o.paired == 1)
        #expect(o.update.deleted.isEmpty)
    }

    @Test func folderMovedWhileItsContentsChanged() async throws {
        let before: [String: String?] = ["/F/x": "1", "/F/y": "2", "/F/gone": "3", "/F/sub/k": "4", "/F/mv": "6", "/keep": "7"]
        let after: [String: String?] = ["/G/x": "1", "/G/y": "2b", "/G/new": "5", "/G/sub/k": "4", "/H/mv2": "6b", "/keep": "7"]
        let log = [Self.ev(.move, "/G", from: "/F", dir: true, uuid: 1), Self.ev(.move, "/H/mv2", from: "/F/mv", uuid: 2),
                   Self.ev(.delete, "/F/gone", uuid: 3), Self.ev(.add, "/H", dir: true, uuid: 4), Self.ev(.add, "/G/new", uuid: 5),
                   Self.ev(.modify, "/G/y", uuid: 6), Self.ev(.modify, "/H/mv2", uuid: 2)]
        let o = try await Self.run(before, after, log: log)
        for (old, new) in [("/F", "/G"), ("/F/x", "/G/x"), ("/F/y", "/G/y"), ("/F/sub", "/G/sub"), ("/F/sub/k", "/G/sub/k"), ("/F/mv", "/H/mv2"), ("/keep", "/keep")] {
            #expect(o.after[new] == o.before[old], "\(old) -> \(new)")
        }
        let gNew = try #require(o.after["/G/new"]), h = try #require(o.after["/H"])
        #expect(!o.before.values.contains(gNew) && !o.before.values.contains(h))
        #expect(o.update.deleted == [try #require(o.before["/F/gone"])])
        // with the stock pairing the folder and everything in it would be new
        let stock = try await Self.run(before, after, log: nil)
        #expect(stock.after["/G"] != stock.before["/F"])
    }

    @Test func aCopyIsNotARename() async throws {
        // same content at a new path, the old one deleted: the diff pairs them, the server says new
        let stock = try await Self.run(["/a": "same"], ["/b": "same"], log: nil)
        #expect(stock.after["/b"] == stock.before["/a"])
        let o = try await Self.run(["/a": "same"], ["/b": "same"], log: [Self.ev(.delete, "/a", uuid: 1), Self.ev(.add, "/b", uuid: 2)])
        #expect(o.after["/b"] != o.before["/a"] && o.split == 1)
        #expect(o.update.deleted == [try #require(o.before["/a"])])
    }

    @Test func splittingNonEmptyDirectoryRenameNeverDropsSubtree() async throws {
        // Regression test caught by EdgeCaseScratchTests: when TreeDiff pairs a moved non-empty
        // folder (/l1/l2 -> /target/l2), it drops the children from `changes`. If the server's
        // file-id log reports delete+add instead of move, splitting the directory rename would
        // leave /target/l2 empty and delete /l1/l2's entire subtree from the local map.
        let o = try await Self.run(
            ["/l1/l2/l3/leaf.txt": "keep me"],
            ["/target/l2/l3/leaf.txt": "keep me"],
            log: [Self.ev(.delete, "/l1/l2", dir: true, uuid: 1), Self.ev(.add, "/target/l2", dir: true, uuid: 2)]
        )
        #expect(o.after["/target/l2/l3/leaf.txt"] == o.before["/l1/l2/l3/leaf.txt"])
        #expect(o.split == 0)
    }

    @Test func theLogSilentMeansTheDiffDecides() async throws {
        // an emoji name has no id: no event for it, so the diff's rename stands
        let o = try await Self.run(["/a": "same", "/z": "1"], ["/b": "same", "/z": "2"], log: [Self.ev(.modify, "/z")])
        #expect(o.after["/b"] == o.before["/a"])
        let empty = FileIDPairing.rewrite([.added(path: "/q", entry: Dirent(id: .empty, mode: Dirent.fileMode, mtime: 0, name: "q"))], log: [], known: .none)
        #expect(empty.changes.count == 1 && empty.paired == 0)
    }

    @Test func movesAcrossStepsCompose() async throws {
        // a long gap or a merge: one direct diff, the log's steps walked back in order
        let log = [Self.ev(.move, "/b", from: "/a", commit: Self.c1), Self.ev(.move, "/D/c", from: "/b", commit: Self.c2),
                   Self.ev(.add, "/D", dir: true, commit: Self.c1, uuid: 9), Self.ev(.modify, "/D/c", commit: Self.c2)]
        // log order within a commit: moves, deletes, adds, modifies; c1 first
        let ordered = [log[0], log[2], log[1], log[3]]
        let o = try await Self.run(["/a": "1"], ["/D/c": "2, edited"], log: ordered)
        #expect(o.after["/D/c"] == o.before["/a"])
    }

    @Test func aDifferentKindIsNeverTheSameItem() async throws {
        let o = try await Self.run(["/a": "file"], ["/b/inner": "x"], log: [Self.ev(.move, "/b", from: "/a", dir: true)])
        #expect(o.after["/b"] != o.before["/a"] && o.paired == 0)
    }

    @Test func supersededDeletesDoNotPair() async throws {
        let o = try await Self.run(["/a": "1"], ["/a": "2"], log: [Self.ev(.delete, "/a", uuid: 1, superseded: true), Self.ev(.add, "/a", uuid: 2)])
        // the same path, edited: the diff's modify stands, and the item keeps its identifier
        #expect(o.after["/a"] == o.before["/a"])
    }

    @Test func itemMovedInsideAMovedFolder() async throws {
        let o = try await Self.run(["/F/x": "1", "/F/z": "9"], ["/G/y": "1b", "/G/z": "9b"],
                                   log: [Self.ev(.move, "/G", from: "/F", dir: true, uuid: 1), Self.ev(.move, "/G/y", from: "/F/x", uuid: 2),
                                         Self.ev(.modify, "/G/y", uuid: 2), Self.ev(.modify, "/G/z", uuid: 3)])
        #expect(o.after["/G"] == o.before["/F"] && o.after["/G/y"] == o.before["/F/x"] && o.after["/G/z"] == o.before["/F/z"])
    }

    @Test func aFolderLeftWhileSomethingInItMovedOn() async throws {
        // /F -> /G; /F/sub is deleted except /F/sub/k, which moved to /k
        let o = try await Self.run(["/F/a": "1", "/F/sub/k": "2", "/F/sub/j": "3"], ["/G/a": "1b", "/k": "2b"],
                                   log: [Self.ev(.move, "/G", from: "/F", dir: true, uuid: 1), Self.ev(.move, "/k", from: "/F/sub/k", uuid: 2),
                                         Self.ev(.delete, "/F/sub", dir: true, uuid: 3), Self.ev(.modify, "/G/a", uuid: 4)])
        #expect(o.after["/G"] == o.before["/F"] && o.after["/k"] == o.before["/F/sub/k"] && o.after["/G/a"] == o.before["/F/a"])
        #expect(Set(o.update.deleted) == [try #require(o.before["/F/sub"])])
    }

    @Test func aServerEditUnderAMovedFolderStillConflictsWithALocalEdit() async throws {
        // rule 4: the pending local edit of /F/y is kept, whatever the folder did
        let o = try await Self.run(["/F/y": "2"], ["/G/y": "2b"],
                                   log: [Self.ev(.move, "/G", from: "/F", dir: true), Self.ev(.modify, "/G/y", uuid: 2)], dirty: ["/F/y"])
        #expect(o.after["/G/y"] == o.before["/F/y"])
        #expect(o.update.conflicts.map(\.id) == [try #require(o.before["/F/y"])])
    }

    @Test func groupsByCommit() {
        let s = FileIDPairing.steps([Self.ev(.add, "/a", commit: Self.c1), Self.ev(.add, "/b", commit: Self.c1), Self.ev(.add, "/c", commit: Self.c2)])
        #expect(s.map(\.commit) == [Self.c1, Self.c2] && s.map(\.changes.count) == [2, 1])
    }
}
