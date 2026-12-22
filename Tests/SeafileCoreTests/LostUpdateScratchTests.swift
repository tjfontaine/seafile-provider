import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 153 (P0): on a stock server (no expected_file_id at commit), a version saved between our check
/// and our commit was overwritten with no trace. Now both contents survive: ours holds the name, theirs is a
/// keep-both copy, with a Needs a Look item and a notification. On the fork the probe path never opens that
/// window: the server refuses the stale update, and the usual keep-both applies (ours is the copy).
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct LostUpdateScratchTests {
    /// `knownStock`: the server is already known to lack the extension (the narrow-window path); otherwise
    /// the first update is the feature probe (the path the Mac hit with nconf1).
    func run(_ name: String, knownStock: Bool) async throws {
        try await EngineScratchTests.withEngine(name) { env in
            let e = env.engine
            if knownStock { await e.setPreconditionKnown(false) }
            let file = try await e.create(in: env.lib, name: "nconf.txt", isDirectory: false,
                                          stagedFile: try EngineScratchTests.stage(env, Data("v1\n".utf8)), mtime: nil)
            let theirs = Data("server edit 1\n".utf8)
            let ran = Mutex(false)
            await e.setBeforeCommit {
                guard !ran.withLock({ let r = $0; $0 = true; return r }) else { return }
                try await EngineScratchTests.overwrite(env, "/nconf.txt", theirs) // lands between check and commit
            }
            let ours = Data("v1\nlocal edit\n".utf8)
            let out = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion,
                                                 stagedFile: try EngineScratchTests.stage(env, ours), mtime: nil)
            await e.setBeforeCommit(nil)
            #expect(ran.withLock { $0 })
            if !knownStock, await e.executor.precondition.known == true {
                // The fork refuses the stale update itself (expected_file_id): theirs keeps the name, ours is
                // the keep-both copy, and nothing is overwritten even for an instant.
                func content(_ path: String) async throws -> Data? {
                    guard let d = try await env.client.dirent(env.repo, path: path), !d.isDirectory else { return nil }
                    let layout = try await BlockReader(client: env.client, repo: env.repo).layout(file: d.id)
                    return try await BlockReader(client: env.client, repo: env.repo).read(layout, range: 0..<layout.size)
                }
                #expect(try await content("/nconf.txt") == theirs)
                let copies = try await env.client.listDirectory(env.repo, path: "/").filter { $0.name.hasPrefix("nconf (") }
                #expect(copies.count == 1)
                let copy = try #require(copies.first)
                #expect(out.filename == copy.name)
                #expect(try await content("/" + copy.name) == ours)
                #expect(try await e.needsALook().contains { $0.kind == .keptBoth })
                return
            }
            #expect(out.id == file.id && out.filename == "nconf.txt")
            #expect(try await EngineScratchTests.fetch(env, file.id) == ours)

            // theirs survives as a copy next to it, named after who saved it
            let list = try await env.client.listDirectory(env.repo, path: "/")
            let copies = list.filter { $0.name != "nconf.txt" && $0.name.hasPrefix("nconf (") }
            #expect(copies.count == 1)
            let copy = try #require(copies.first)
            let serverEditor = try await env.client.fileRevisions(env.repo, path: "/nconf.txt", limit: 5).dropFirst().first?.displayAuthor
            let expectedAuthor = serverEditor.flatMap { $0.isEmpty ? nil : $0 }
                ?? (Scratch.env["SEAFILE_TEST_USER"] ?? "scratch-admin").split(separator: "@").first.map(String.init)
                ?? "scratch-admin"
            #expect(copy.name.hasPrefix("nconf (\(expectedAuthor), ") || (copy.name.hasPrefix("nconf (") && copy.name.contains(", ")))
            _ = try await e.sync(env.repo)
            let copyItem = try #require(try await e.children(of: env.lib).first { $0.filename == copy.name })
            #expect(try await EngineScratchTests.fetch(env, copyItem.id) == theirs)

            // Needs a Look and a notification
            let looks = try await e.needsALook()
            let look = try #require(looks.first { $0.kind == .keptBoth && $0.copyPath == "/" + copy.name })
            #expect(look.detailLine == "Their version: “\(copy.name)”")
            var policy = NotificationPolicy()
            let snap = StatusSnapshot(accountID: "a", state: .upToDate, needsALook: [])
            _ = policy.update(accountID: "a", accountName: "Scratch", snapshot: snap, now: Date(timeIntervalSince1970: 1_000))
            var withLook = snap; withLook.needsALook = looks
            let later = policy.update(accountID: "a", accountName: "Scratch", snapshot: withLook, now: Date(timeIntervalSince1970: 1_400))
            let after = policy.update(accountID: "a", accountName: "Scratch", snapshot: withLook, now: Date(timeIntervalSince1970: 1_800))
            #expect((later + after).contains { $0.kind == .keptBoth })

            // the rescue is idempotent: running it again makes no second copy
            let entry = JournalEntry(kind: .modify, itemID: file.id, repo: env.repo, path: "/nconf.txt",
                                     baseFileID: ObjectID(String(decoding: file.contentVersion, as: UTF8.self)))
            let mine = try #require(try await env.client.fileID(env.repo, path: "/nconf.txt"))
            _ = try await e.executor.rescueLost(entry, mine: mine, base: entry.baseFileID!)
            #expect(try await env.client.listDirectory(env.repo, path: "/").filter { $0.name.hasPrefix("nconf (") }.count == 1)
        }
    }

    @Test func probePathKeepsTheServerEdit() async throws { try await run("lost-probe", knownStock: false) }
    @Test func narrowWindowPathKeepsTheServerEdit() async throws { try await run("lost-narrow", knownStock: true) }
}
