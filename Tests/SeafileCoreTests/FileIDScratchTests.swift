import Foundation
import Testing
@testable import SeafileCore

/// Finding 186 end to end. Against the fork's scratch server (stable ids on) the engine keeps items'
/// identifiers where the server says they are the same item; against the stock scratch server every
/// test checks that nothing changed (no id calls, today's pairing). Point SEAFILE_TEST_URL at either.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(10)))
struct FileIDScratchTests {
    typealias E = EngineScratchTests

    static func onFork(_ env: E.Env) async throws -> Bool { try await env.client.serverInfo().supportsFileID }

    static func id(_ env: E.Env, _ path: String) async -> ItemID? { await env.engine.map.id(repo: env.repo, path: path) }

    static func put(_ env: E.Env, _ dir: String, _ name: String, _ text: String) async throws {
        _ = try await env.client.upload(env.repo, parentDir: dir, name: name, source: DataSource(Data(text.utf8)), precondition: .mustNotExist)
    }

    /// More commits than the change feed walks one by one: the next sync is one direct diff.
    static func pad(_ env: E.Env, _ n: Int = 70) async throws {
        try await env.client.makeDirectory(env.repo, path: "/pad")
        for i in 0..<n { try await env.client.makeDirectory(env.repo, path: "/pad/\(i)") }
    }

    @Test func renameMoveDeleteReuploadKeepIdentity() async throws {
        try await E.withEngine("fid-basic") { env in
            let fork = try await Self.onFork(env)
            try await env.client.makeDirectory(env.repo, path: "/A")
            try await env.client.makeDirectory(env.repo, path: "/B")
            try await Self.put(env, "/A", "doc.txt", "first\n")
            try await Self.put(env, "/A", "gone.txt", "bye\n")
            try await Self.put(env, "/", "again.txt", "same\n")
            _ = try await env.engine.sync(env.repo)
            let doc = try #require(await Self.id(env, "/A/doc.txt")), gone = try #require(await Self.id(env, "/A/gone.txt"))
            let again = try #require(await Self.id(env, "/again.txt"))
            let listed = try await env.client.listEntries(env.repo, path: "/A")
            #expect(listed.allSatisfy { ($0.serverID != nil) == fork })

            // rename, then move across folders, then edit; a delete; a delete and re-upload of the same name
            try await env.client.rename(env.repo, path: "/A/doc.txt", to: "notes.txt", isDirectory: false)
            try await env.client.move(env.repo, path: "/A/notes.txt", toRepo: env.repo, toDir: "/B")
            try await E.overwrite(env, "/B/notes.txt", Data("second, longer\n".utf8))
            try await env.client.delete(env.repo, path: "/A/gone.txt", isDirectory: false)
            try await env.client.delete(env.repo, path: "/again.txt", isDirectory: false)
            try await Self.put(env, "/", "again.txt", "same\n")
            _ = try await env.engine.sync(env.repo)
            let notes = await Self.id(env, "/B/notes.txt"), goneNow = await Self.id(env, "/A/gone.txt")
            let all = await env.engine.map.allRecords, againNow = await Self.id(env, "/again.txt")
            #expect(notes == doc) // per-commit pairing: both servers
            #expect(goneNow == nil && !all.contains { $0.id == gone })
            // the server made a new item at the path (it processed the delete first): a new identifier
            #expect(againNow != again)
            if fork {
                let u = try #require(try await env.client.listEntries(env.repo, path: "/B").first { $0.dirent.name == "notes.txt" }?.serverID)
                let learned = try await env.engine.store.serverID(doc), cur = try await env.engine.store.fileIDCursor(env.repo)
                #expect(learned == u) // learned from the log
                #expect(cur != nil)
            } else {
                let cur = try await env.engine.store.fileIDCursor(env.repo)
                #expect(cur == nil)
            }
        }
    }

    @Test func aLongGapStillKnowsWhoIsWho() async throws {
        try await E.withEngine("fid-gap") { env in
            let fork = try await Self.onFork(env)
            try await env.client.makeDirectory(env.repo, path: "/F")
            try await Self.put(env, "/F", "x.txt", "x1\n")
            try await Self.put(env, "/F", "y.txt", "y1\n")
            try await Self.put(env, "/", "orig.txt", "copy me\n")
            _ = try await env.engine.sync(env.repo)
            let f = try #require(await Self.id(env, "/F")), x = try #require(await Self.id(env, "/F/x.txt"))
            let orig = try #require(await Self.id(env, "/orig.txt"))
            // folder renamed and a file in it edited; a copy made and the original deleted; then a long gap
            try await env.client.rename(env.repo, path: "/F", to: "G", isDirectory: true)
            try await E.overwrite(env, "/G/x.txt", Data("x2, longer\n".utf8))
            try await Self.put(env, "/", "copy.txt", "copy me\n")
            try await env.client.delete(env.repo, path: "/orig.txt", isDirectory: false)
            try await Self.pad(env)
            _ = try await env.engine.sync(env.repo)
            let g = await Self.id(env, "/G"), gx = await Self.id(env, "/G/x.txt"), copy = await Self.id(env, "/copy.txt")
            let unique = await env.engine.map.pathsAreUnique
            if fork {
                #expect(g == f && gx == x)
                // the same content uploaded and the original deleted: whatever the server decided (a move
                // when it caught up over several commits at once, a new item when commit by commit), the
                // client agrees with its log
                let log = try await env.client.fileIDChanges(env.repo, since: "0", limit: 1000).changes
                let serverMoved = log.contains { $0.op == .move && $0.oldPath == "/orig.txt" && $0.path == "/copy.txt" }
                #expect((copy == orig) == serverMoved)
            } else {
                // stock: one diff across the gap; the folder's content changed, so it can't pair
                #expect(g != f)
                #expect(copy == orig) // same content: the diff pairs them
            }
            #expect(unique)
        }
    }

    @Test func nullIdsAreNeverMadeUp() async throws {
        try await E.withEngine("fid-null") { env in
            guard try await Self.onFork(env) else { return }
            // a name outside the Basic Multilingual Plane has no id on the fork (Limits) while Seahub's tables
            // are utf8mb3; once they are utf8mb4 (server-info lists non-bmp-names, 245) it has one like any
            guard try await !env.client.serverInfo().supportsNonBMPNames else { return }
            do { try await Self.put(env, "/", "\u{1F600}.txt", "smile\n") } catch SeafileError.server(status: 400, _) {
                return // this server refuses such names outright, so there is nothing without an id to see
            }
            try await Self.put(env, "/", "plain.txt", "plain\n")
            _ = try await env.engine.sync(env.repo)
            let listed = try await env.client.listEntries(env.repo, path: "/")
            #expect(listed.first { $0.dirent.name == "\u{1F600}.txt" }?.serverID == nil)
            let smile = try #require(await Self.id(env, "/\u{1F600}.txt"))
            let smileID = try await env.engine.store.serverID(smile)
            #expect(smileID == nil)
            // a gap, with a sibling added (Seahub refuses renames to such names, stock too): no id, the
            // diff decides, and it is the same item at the same path
            try await Self.put(env, "/", "\u{1F600} 2.txt", "another\n")
            try await Self.pad(env, 66)
            _ = try await env.engine.sync(env.repo)
            let after = await Self.id(env, "/\u{1F600}.txt")
            let unique = await env.engine.map.pathsAreUnique
            let stillNone = try await env.engine.store.serverID(smile)
            #expect(after == smile && unique && stillNone == nil)
        }
    }

    @Test func aLogThatCannotVouchFallsBackToIdLookups() async throws {
        try await E.withEngine("fid-stale") { env in
            guard try await Self.onFork(env) else { return }
            try await env.client.makeDirectory(env.repo, path: "/A")
            try await Self.put(env, "/A", "keep.txt", "k1\n")
            _ = try await env.engine.sync(env.repo)
            // learn the id through a first listing of /A
            let listedA = try await env.client.listEntries(env.repo, path: "/A")
            await env.engine.learnListed(env.repo, folder: "/A", listedA)
            let keep = try #require(await Self.id(env, "/A/keep.txt"))
            let keepID = try await env.engine.store.serverID(keep)
            #expect(keepID != nil)
            try await env.client.rename(env.repo, path: "/A/keep.txt", to: "kept.txt", isDirectory: false)
            try await E.overwrite(env, "/A/kept.txt", Data("k2, longer\n".utf8))
            try await Self.pad(env)
            // a place in the log that doesn't match our anchor (as after a reset or a pruned log, where
            // the engine takes the same path): the log can't vouch for the span, so ids are looked up
            try await env.engine.store.setFileIDCursor(env.repo, "0", at: nil)
            _ = try await env.engine.sync(env.repo)
            // with no usable log, the lookup of the deleted item's id finds it at its new path
            let kept = await Self.id(env, "/A/kept.txt"), cur = try await env.engine.store.fileIDCursor(env.repo)
            #expect(kept == keep)
            #expect(cur?.cursor != "0")
        }
    }
}
