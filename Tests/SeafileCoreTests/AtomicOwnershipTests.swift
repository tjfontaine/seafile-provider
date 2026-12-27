import Foundation
import Testing
@testable import SeafileCore

@Suite(.serialized) struct AtomicOwnershipTests {
    @Test func concurrentGuardsAndConfirmationsSurviveRestart() async throws {
        let repo = LargeUploadTests.lib.id
        let ids = (0..<19).map { _ in ItemID.mint() }
        var rows = [ItemRecord]()
        for (i, id) in ids.enumerated() {
            let name = "Dir-\(i)"
            let dir = Dirent(id: LargeUploadTests.oldID, mode: 0o40000, mtime: 1, name: name)
            rows.append(ItemRecord(id: id, repo: repo, parent: .library(repo), path: "/" + name, entry: DirentSnapshot(dir)))
            var child = LargeUploadTests.existing()
            child.parent = id
            child.path = "/\(name)/v.bin"
            rows.append(child)
        }
        try await LargeUploadTests.withEnv(records: rows) { env in
            let other = try await LargeUploadTests.newEngine(env.server, storePath: env.storePath)
            let engine = env.engine
            await withTaskGroup(of: Void.self) { group in
                for (i, id) in ids.enumerated() {
                    let writer = i.isMultiple(of: 2) ? engine : other
                    group.addTask { await writer.noteOwner(id, template: id.raw, kind: .adopted) }
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for id in ids {
                    group.addTask {
                        do { try await engine.holdDeleteIfUnproven(id); Issue.record("unguarded delete") }
                        catch EngineError.notAllowed { }
                    }
                }
                try await group.waitForAll()
            }
            #expect(await other.heldDeletes().count == ids.count)
            await withTaskGroup(of: Void.self) { group in
                for id in ids.dropLast() { group.addTask { await other.confirmHeldDelete(id.raw) } }
            }
            let restarted = try await LargeUploadTests.newEngine(env.server, storePath: env.storePath)
            #expect(await restarted.heldDeletes().count == 1)
            for id in ids.dropLast() { #expect(await restarted.recordedOwner(of: id)?.kind == .confirmed) }
            let last = try #require(ids.last)
            await restarted.noteOwner(last, template: "new", kind: .adopted)
            await restarted.confirmHeldDelete(last.raw)
            #expect(await restarted.recordedOwner(of: last)?.kind == .adopted)
        }
    }

    @Test func adoptionHasOneWinnerAcrossConnections() async throws {
        try await LargeUploadTests.withEnv { env in
            let id = ItemID.mint(), first = env.engine
            let second = try await LargeUploadTests.newEngine(env.server, storePath: env.storePath)
            async let a = first.claimAdoption(id, template: "a")
            async let b = second.claimAdoption(id, template: "b")
            let results = try await (a, b)
            #expect(results.0 != results.1)
            let winner = results.0 ? "a" : "b"
            #expect(await second.recordedOwner(of: id) == Owner(template: winner, kind: .adopted))
            await first.noteOwner(id, template: winner, kind: .contents)
            #expect(try await second.claimAdoption(id, template: winner))
            #expect(await first.recordedOwner(of: id)?.kind == .contents)
        }
    }

    @Test func legacyMigrationAndRollback() async throws {
        try await LargeUploadTests.withEnv { env in
            let db = try SQLiteDB(path: env.storePath)
            try db.exec("""
                DROP TABLE create_owners;
                UPDATE meta SET value='13' WHERE key='schema';
                UPDATE meta SET value='1' WHERE key='schema_compat';
                INSERT INTO meta VALUES('create_owners', '{"x":"older","y":"newer\\tadopted"}');
                INSERT INTO meta VALUES('held_deletes', 'bad');
                """)
            #expect(throws: (any Error).self) { _ = try StateStore(path: env.storePath) }
            #expect(try db.query("SELECT value FROM meta WHERE key='create_owners'").count == 1)
            try db.exec("""
                UPDATE meta SET value='{"x":"2025-01-01T00:00:00Z"}' WHERE key='held_deletes';
                """)
            let e = try await LargeUploadTests.newEngine(env.server, storePath: env.storePath)
            #expect(await e.recordedOwner(of: ItemID(raw: "x")) == Owner(template: "older", kind: .unknown))
            #expect(await e.recordedOwner(of: ItemID(raw: "y")) == Owner(template: "newer", kind: .adopted))
            #expect(await e.heldDeletes()["x"] == ISO8601DateFormatter().date(from: "2025-01-01T00:00:00Z"))
            #expect(try await e.store.meta(SyncEngine.ownersKey) == nil)
            #expect(throws: StateStore.OpenError.self) { _ = try StateStore(path: env.storePath, schema: 13, compat: 1) }
        }
    }

    @Test func indexedOwnerBenchmark() async throws {
        try await LargeUploadTests.withEnv { env in
            let engine = env.engine
            let ids = (0..<4096).map { _ in ItemID.mint() }
            let old = Dictionary(uniqueKeysWithValues: ids.map { ($0.raw, "template\tmade") })
            try await engine.store.setMeta(SyncEngine.ownersKey, String(decoding: JSONEncoder().encode(old), as: UTF8.self))
            let clock = ContinuousClock()
            var hits = 0
            let elapsed = await clock.measure {
                for id in ids where await engine.recordedOwner(of: id)?.kind == .made { hits += 1 }
            }
            #expect(hits == ids.count)
            print("Ownership: \(hits) lookups in \(elapsed)")
        }
    }

    @Test func failedConfirmationIsRetryableAndClaimFailureThrows() async throws {
        try await LargeUploadTests.withEnv { env in
            let id = ItemID.mint(), e = env.engine
            let db = try SQLiteDB(path: env.storePath)
            try db.exec("""
                CREATE TRIGGER fail_claim BEFORE INSERT ON create_owners BEGIN SELECT RAISE(ABORT,'fault'); END;
                CREATE TRIGGER fail_confirm BEFORE UPDATE OF kind ON create_owners BEGIN SELECT RAISE(ABORT,'fault'); END;
                """)
            await #expect(throws: SQLiteError.self) { _ = try await e.claimAdoption(id, template: "a") }
            try db.exec("DROP TRIGGER fail_claim")
            #expect(try await e.claimAdoption(id, template: "a"))
            let owner = Owner(template: "a", kind: .adopted)
            #expect(try await e.store.holdDelete(id.raw, owner: owner))
            let before = await e.heldDeletes()
            #expect(try await !e.store.holdDelete(id.raw, owner: owner))
            await e.confirmHeldDelete(id.raw)
            #expect(await e.heldDeletes() == before)
            #expect(await e.recordedOwner(of: id) == owner)
            try db.exec("DROP TRIGGER fail_confirm")
            await e.confirmHeldDelete(id.raw)
            #expect(await e.heldDeletes().isEmpty)
            #expect(await e.recordedOwner(of: id)?.kind == .confirmed)
        }
    }

    @Test func concurrentOwners() async throws {
        try await LargeUploadTests.withEnv { env in
            let engine = env.engine
            let ids = (0..<64).map { _ in ItemID.mint() }
            await withTaskGroup(of: Void.self) { group in
                for id in ids {
                    group.addTask { await engine.noteOwner(id, template: id.raw, kind: .adopted) }
                }
            }
            #expect(await engine.owners().count == ids.count)
        }
    }
}
