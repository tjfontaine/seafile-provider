import CZlib
import Foundation
import Testing
@testable import SeafileCore

/// SyncEngine end to end against the scratch Seafile (see ScratchIntegrationTests.swift). Each test makes its
/// own library and deletes it afterwards. Skipped without SEAFILE_TEST_URL; refuses anything but 127.0.0.1.
@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct EngineScratchTests {
    struct Env {
        let client: SeafileClient
        let engine: SyncEngine
        let repo: RepoID
        let lib: ItemID
        let dir: URL
    }

    static func withEngine(_ name: String, _ body: (Env) async throws -> Void) async throws {
        let c = try await Scratch.client()
        let repo = try await c.createLibrary(name: "engine-\(name)-\(UInt32.random(in: 0...UInt32.max))")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("eng-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let store = try StateStore(path: dir.appendingPathComponent("state.db").path)
            let e = try await SyncEngine(client: c, store: store, deviceName: "Test Mac")
            _ = try await e.refreshLibraries()
            _ = try await e.sync(repo)
            try await body(Env(client: c, engine: e, repo: repo, lib: .library(repo), dir: dir))
        } catch {
            try? await c.deleteLibrary(repo)
            throw error
        }
        try await c.deleteLibrary(repo)
    }

    static func stage(_ env: Env, _ data: Data) throws -> String {
        let u = env.dir.appendingPathComponent("staged-\(UUID().uuidString)")
        try data.write(to: u)
        return u.path
    }

    /// Someone else's edit, straight to the server.
    static func overwrite(_ env: Env, _ path: String, _ data: Data) async throws {
        let cur = try #require(try await env.client.fileID(env.repo, path: path))
        let name = String(path.split(separator: "/").last!)
        let dir = String(path.dropLast(name.count + 1))
        _ = try await env.client.upload(env.repo, parentDir: dir.isEmpty ? "/" : dir, name: name, source: DataSource(data),
                                        precondition: .expectFileID(cur))
    }

    static func fetch(_ env: Env, _ id: ItemID) async throws -> Data {
        let u = env.dir.appendingPathComponent("fetched-\(UUID().uuidString)")
        _ = try await env.engine.fetchContents(id, to: u)
        return try Data(contentsOf: u)
    }

    @Test func createFetchModifyMoveDeleteRestore() async throws {
        try await Self.withEngine("crud") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "Docs", isDirectory: true, stagedFile: nil, mtime: nil)
            #expect(folder.kind == .folder && folder.parent == env.lib)

            let v1 = Data("first version\n".utf8)
            let file = try await e.create(in: folder.id, name: "Cafe\u{301}.txt", isDirectory: false,
                                          stagedFile: try Self.stage(env, v1), mtime: Date(timeIntervalSince1970: 1_700_000_000))
            #expect(file.filename == "Caf\u{e9}.txt") // stored NFC
            #expect(file.size == Int64(v1.count))
            #expect(try await Self.fetch(env, file.id) == v1)

            let v2 = Data("second version, longer\n".utf8)
            let edited = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion, stagedFile: try Self.stage(env, v2), mtime: nil)
            #expect(edited.id == file.id && edited.contentVersion != file.contentVersion)
            #expect(try await Self.fetch(env, file.id) == v2)

            // rename + move into the library root keeps the identifier
            let moved = try await e.move(file.id, toParent: env.lib, newName: "Notes.txt")
            #expect(moved.id == file.id && moved.parent == env.lib && moved.path == "/Notes.txt")
            #expect(try await env.client.dirent(env.repo, path: "/Notes.txt") != nil)
            #expect(try await env.client.dirent(env.repo, path: "/Docs/Caf\u{e9}.txt") == nil)

            // delete goes to the library trash and can come back
            #expect(try await e.delete(moved.id, baseContentVersion: moved.contentVersion))
            #expect(await e.item(moved.id) == nil)
            let trash = try await env.client.trash(env.repo)
            let t = try #require(trash.first { $0.name == "Notes.txt" })
            try await env.client.restoreFromTrash(env.repo, t)
            #expect(try await env.client.dirent(env.repo, path: "/Notes.txt") != nil)

            #expect(try await e.pendingItems().isEmpty)
            #expect(try await e.store.journal(states: [.pending, .sent, .failed]).isEmpty)
        }
    }

    // Mac results for 5ddf70f: an edit while paused, then a rename and a move: nothing reached the server
    // until Resume (the move waited for the edit). Now the move goes at once and the edit follows it.
    @Test func pausedMoveGoesAheadOfAHeldEdit() async throws {
        try await Self.withEngine("pausedmove") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "Sub", isDirectory: true, stagedFile: nil, mtime: nil)
            let v1 = Data("first\n".utf8), v2 = Data("edited while paused\n".utf8)
            let file = try await e.create(in: env.lib, name: "a.txt", isDirectory: false, stagedFile: try Self.stage(env, v1), mtime: nil)
            await e.setPaused(true)
            let edited = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion, stagedFile: try Self.stage(env, v2),
                                                    mtime: nil, background: true)
            #expect(edited.hasLocalChanges)
            let moved = try await e.move(file.id, toParent: folder.id, newName: "b.txt")
            #expect(moved.path == "/Sub/b.txt")
            // on the server now, still the old content: the edit waits for Resume
            #expect(try await env.client.dirent(env.repo, path: "/Sub/b.txt") != nil)
            #expect(try await env.client.dirent(env.repo, path: "/a.txt") == nil)
            let open = try await e.store.journal(states: [.pending, .sent])
            #expect(open.count == 1 && open[0].kind == .modify && open[0].path == "/Sub/b.txt")
            await e.setPaused(false)
            for _ in 0..<200 {
                if try await e.store.journal(states: [.pending, .sent]).isEmpty { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(try await e.store.journal(states: [.pending, .sent, .failed]).isEmpty)
            #expect(try await Self.fetch(env, file.id) == v2)
            #expect(try await env.client.dirent(env.repo, path: "/Sub/b.txt")?.size == Int64(v2.count))
        }
    }

    @Test func editedOnBothKeepsBoth() async throws {
        try await Self.withEngine("conflict") { env in
            let e = env.engine
            let file = try await e.create(in: env.lib, name: "Budget.csv", isDirectory: false,
                                          stagedFile: try Self.stage(env, Data("a,1\n".utf8)), mtime: nil)
            // someone else edits it on the server
            let theirs = Data("a,1\nb,2 (theirs)\n".utf8)
            try await Self.overwrite(env, "/Budget.csv", theirs)
            // we edit from the old base
            let ours = Data("a,1\nc,3 (ours)\n".utf8)
            let out = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion, stagedFile: try Self.stage(env, ours), mtime: nil)
            // ours lives on under a copy name; the original name holds theirs
            #expect(out.filename.hasPrefix("Budget (Test Mac, ") && out.filename.hasSuffix(").csv"))
            #expect(try await Self.fetch(env, out.id) == ours)
            _ = try await e.sync(env.repo)
            let original = try #require(try await e.children(of: env.lib).first { $0.filename == "Budget.csv" })
            #expect(try await Self.fetch(env, original.id) == theirs)
            let conflicts = try await e.conflicts()
            #expect(conflicts.contains { $0.reason == .editedOnBoth })
        }
    }

    @Test func deleteOfChangedFileIsRefused() async throws {
        try await Self.withEngine("delref") { env in
            let e = env.engine
            let file = try await e.create(in: env.lib, name: "keep.txt", isDirectory: false,
                                          stagedFile: try Self.stage(env, Data("v1".utf8)), mtime: nil)
            try await Self.overwrite(env, "/keep.txt", Data("v2 elsewhere".utf8))
            #expect(try await e.delete(file.id, baseContentVersion: file.contentVersion) == false)
            #expect(try await env.client.dirent(env.repo, path: "/keep.txt") != nil)
        }
    }

    @Test func largeFileGoesByBlocksDedupsAndReadsRanges() async throws {
        try await Self.withEngine("blocks") { env in
            let e = env.engine
            var big = pseudoRandom(40 << 20 + 12345, seed: 7)
            let file = try await e.create(in: env.lib, name: "big.bin", isDirectory: false, stagedFile: try Self.stage(env, big), mtime: nil)
            let predicted = try ContentHasher().hash(DataSource(big)).fileID
            #expect(file.fileID == predicted)
            #expect(try await Self.fetch(env, file.id) == big)

            // change the last block only: the server should already have every other block
            big.replaceSubrange((big.count - 10)..<big.count, with: Data(repeating: 0xEE, count: 10))
            let blocks = try ContentHasher().hash(DataSource(big)).blockIDs
            let missing = try await env.client.missingBlocks(env.repo, blocks)
            #expect(missing == [blocks.last!])
            let edited = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion, stagedFile: try Self.stage(env, big), mtime: nil)
            #expect(edited.fileID == (try ContentHasher().hash(DataSource(big)).fileID))

            // partial fetch: Apple's contract is checked in partialFetchIsSparseAlignedAndVersioned
            let want: Range<Int64> = 9_000_000..<9_000_100
            let u = env.dir.appendingPathComponent("partial")
            let (_, got) = try await e.fetchPartial(file.id, range: want, alignment: 4096, to: u)
            #expect(got.lowerBound <= want.lowerBound && got.upperBound >= want.upperBound)
            let part = try Data(contentsOf: u)
            #expect(part.count == Int(got.upperBound)) // the file ends where the range ends (finding 83)
            #expect(part[Int(got.lowerBound)..<Int(got.upperBound)] == big[Int(got.lowerBound)..<Int(got.upperBound)])
        }
    }

    /// Review finding 1: the partial file holds the bytes at their real offsets (sparse before, and it ends
    /// where the range ends, finding 83), the
    /// range is aligned to `alignment`, and the requested version is honoured (strict: refused if gone).
    @Test func partialFetchIsSparseAlignedAndVersioned() async throws {
        try await Self.withEngine("partial") { env in
            let e = env.engine
            let v1 = pseudoRandom(20 << 20 + 777, seed: 11)
            let file = try await e.create(in: env.lib, name: "p.bin", isDirectory: false, stagedFile: try Self.stage(env, v1), mtime: nil)
            let want: Range<Int64> = 9_000_000..<9_000_100
            let u = env.dir.appendingPathComponent("p1")
            let (item, got) = try await e.fetchPartial(file.id, range: want, alignment: 1 << 20, version: file.contentVersion, strictVersion: true, to: u)
            #expect(item.contentVersion == file.contentVersion)
            #expect(got.lowerBound <= want.lowerBound && got.upperBound >= want.upperBound)
            #expect(got.lowerBound % (1 << 20) == 0 && got.upperBound % (1 << 20) == 0)
            let part = try Data(contentsOf: u)
            #expect(part.count == Int(got.upperBound)) // ends where the range ends, sparse before it (finding 83)
            #expect(part[Int(got.lowerBound)..<Int(got.upperBound)] == v1[Int(got.lowerBound)..<Int(got.upperBound)])

            // tail range ends at end of file, not on the alignment
            let (_, tail) = try await e.fetchPartial(file.id, range: Int64(v1.count - 10)..<Int64(v1.count), alignment: 1 << 20, to: u)
            #expect(tail.upperBound == Int64(v1.count) && tail.lowerBound % (1 << 20) == 0)

            // after an edit, asking for the old version serves the old bytes and says so
            var v2 = v1; v2.replaceSubrange(9_000_000..<9_000_100, with: Data(repeating: 0xAB, count: 100))
            let edited = try await e.modifyContents(file.id, baseContentVersion: file.contentVersion, stagedFile: try Self.stage(env, v2), mtime: nil)
            let (old, _) = try await e.fetchPartial(file.id, range: want, alignment: 4096, version: file.contentVersion, strictVersion: true, to: u)
            #expect(old.contentVersion == file.contentVersion)
            #expect(try Data(contentsOf: u)[9_000_000..<9_000_100] == v1[9_000_000..<9_000_100])
            let (cur, _) = try await e.fetchPartial(file.id, range: want, alignment: 4096, version: edited.contentVersion, strictVersion: true, to: u)
            #expect(cur.contentVersion == edited.contentVersion)
            #expect(try Data(contentsOf: u)[9_000_000..<9_000_100] == v2[9_000_000..<9_000_100])

            // a version that never existed: strict refuses, lenient serves the current one
            let bogus = Data(String(repeating: "0", count: 39).appending("1").utf8)
            await #expect(throws: EngineError.versionNoLongerAvailable) {
                _ = try await e.fetchPartial(file.id, range: want, alignment: 4096, version: bogus, strictVersion: true, to: u)
            }
            let (lenient, _) = try await e.fetchPartial(file.id, range: want, alignment: 4096, version: bogus, to: u)
            #expect(lenient.contentVersion == edited.contentVersion)
        }
    }

    @Test func serverChangesFlowThroughTheChangeLog() async throws {
        try await Self.withEngine("changes") { env in
            let e = env.engine
            let anchor = try await e.currentAnchor()
            try await env.client.makeDirectory(env.repo, path: "/Server")
            _ = try await env.client.upload(env.repo, parentDir: "/Server", name: "a.txt", source: DataSource(Data("a".utf8)), precondition: .mustNotExist)
            #expect(try await e.sync(env.repo) > 0)
            guard case .changes(let up, let del, let next, _) = try await e.changes(after: anchor) else { Issue.record("expired"); return }
            #expect(Set(up.map(\.filename)).isSuperset(of: ["Server", "a.txt"]))
            #expect(del.isEmpty && ChangeAnchor(data: next)!.generation > ChangeAnchor(data: anchor)!.generation)
            let a = try #require(up.first { $0.filename == "a.txt" })

            try await env.client.rename(env.repo, path: "/Server/a.txt", to: "b.txt", isDirectory: false)
            _ = try await e.sync(env.repo)
            guard case .changes(let up2, let del2, _, _) = try await e.changes(after: next) else { Issue.record("expired"); return }
            #expect(up2.contains { $0.id == a.id && $0.filename == "b.txt" }) // a rename keeps the identifier
            #expect(del2.isEmpty)

            try await env.client.delete(env.repo, path: "/Server", isDirectory: true)
            let n3 = try await e.currentAnchor()
            _ = try await e.sync(env.repo)
            guard case .changes(_, let del3, _, _) = try await e.changes(after: n3) else { Issue.record("expired"); return }
            #expect(del3.contains(a.id))
        }
    }

    @Test func searchThumbnailAndPins() async throws {
        try await Self.withEngine("search") { env in
            let e = env.engine
            let folder = try await e.create(in: env.lib, name: "Pictures", isDirectory: true, stagedFile: nil, mtime: nil)
            let png = Self.png(width: 64, height: 64)
            let pic = try await e.create(in: folder.id, name: "gradient.png", isDirectory: false, stagedFile: try Self.stage(env, png), mtime: nil)
            let thumb = try await e.thumbnail(pic.id, size: 48)
            #expect(thumb.starts(with: [0x89, 0x50, 0x4E, 0x47]) || thumb.starts(with: [0xFF, 0xD8]))

            let hits = try await e.search("gradient")
            #expect(hits.contains { $0.id == pic.id })

            try await e.setPinned(folder.id, true)
            #expect(await e.item(pic.id)?.pinned == true) // pins are inherited
            try await e.setPinned(folder.id, false)
            #expect(await e.item(pic.id)?.pinned == false)
        }
    }

    @Test func interruptedWritesAreRecovered() async throws {
        try await Self.withEngine("recover") { env in
            let e = env.engine
            // 1. a create that reached the server but whose reply was lost
            let data = Data("made it".utf8)
            _ = try await env.client.upload(env.repo, parentDir: "/", name: "landed.txt", source: DataSource(data), precondition: .mustNotExist)
            var landed = JournalEntry(kind: .createFile, itemID: .mint(), repo: env.repo, path: "/landed.txt",
                                      stagedFile: try Self.stage(env, data), expectedFileID: try ContentHasher().hash(DataSource(data)).fileID)
            landed.state = .sent
            try await e.store.journalInsert(landed)
            // 2. a create that never left
            let data2 = Data("not yet".utf8)
            var pending = JournalEntry(kind: .createFile, itemID: .mint(), repo: env.repo, path: "/pending.txt",
                                       stagedFile: try Self.stage(env, data2), expectedFileID: try ContentHasher().hash(DataSource(data2)).fileID)
            pending.state = .sent
            try await e.store.journalInsert(pending)
            // 3. a move whose source is already gone and target exists (it happened)
            _ = try await env.client.upload(env.repo, parentDir: "/", name: "moved.txt", source: DataSource(Data("m".utf8)), precondition: .mustNotExist)
            var mv = JournalEntry(kind: .move, itemID: .mint(), repo: env.repo, path: "/was.txt", targetPath: "/moved.txt")
            mv.state = .sent
            try await e.store.journalInsert(mv)

            await e.recoverJournal()
            #expect(try await e.store.journal(states: [.pending, .sent]).isEmpty)
            let d = try #require(try await env.client.dirent(env.repo, path: "/pending.txt"))
            #expect(d.id == pending.expectedFileID)
            #expect(try await e.store.journalEntry(landed.opID)?.state == .done)
            #expect(try await e.store.journalEntry(mv.opID)?.state == .done)
        }
    }

    @Test func libraryCreatedFromRootAndRefreshSeesIt() async throws {
        let c = try await Scratch.client()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("eng-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let e = try await SyncEngine(client: c, store: try StateStore(path: nil), deviceName: "Test Mac")
        _ = try await e.refreshLibraries()
        let name = "engine-root-\(UUID().uuidString)"
        await #expect(throws: EngineError.self) {
            _ = try await e.create(in: .root, name: name, isDirectory: false, stagedFile: nil, mtime: nil)
        }
        let created = try await e.create(in: .root, name: name, isDirectory: true, stagedFile: nil, mtime: nil)
        let repo = try #require(created.repo)
        do {
            _ = try await e.refreshLibraries()
            let replay = try await e.create(in: .root, name: name, isDirectory: true, stagedFile: nil, mtime: nil)
            #expect(replay.kind == .library && replay.id == .library(repo))
            #expect(try await c.libraries().filter { $0.name == name }.count == 1)
            #expect(try await e.children(of: .root).contains { $0.id == created.id && $0.filename == name })
            #expect(try await e.delete(created.id, baseContentVersion: nil))
        } catch {
            try? await c.deleteLibrary(repo)
            throw error
        }
        _ = try await e.refreshLibraries()
        #expect(try await c.libraries().contains { $0.name == name } == false)
        #expect(await e.item(created.id) == nil)
    }

    @Test func importFolderIsResumableAndNeverOverwrites() async throws {
        try await Self.withEngine("import") { env in
            let root = env.dir.appendingPathComponent("src")
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Trip/Day 1"), withIntermediateDirectories: true)
            try Data("note".utf8).write(to: root.appendingPathComponent("Trip/readme.txt"))
            try pseudoRandom(300_000, seed: 3).write(to: root.appendingPathComponent("Trip/Day 1/photo.raw"))
            try Data().write(to: root.appendingPathComponent("Trip/.DS_Store"))
            // a different file already sits at one destination name: import keeps both
            try await env.client.makeDirectory(env.repo, path: "/Imported")
            try await env.client.makeDirectory(env.repo, path: "/Imported/Trip")
            _ = try await env.client.upload(env.repo, parentDir: "/Imported/Trip", name: "readme.txt",
                                            source: DataSource(Data("server copy".utf8)), precondition: .mustNotExist)

            let plan = try ImportPlan.scan(root)
            let manifest = env.dir.appendingPathComponent("manifest.json")
            let r1 = ImportRunner(client: env.client, repo: env.repo, destination: "/Imported/", root: root, manifest: manifest)
            let p1 = try await r1.run(plan)
            #expect(p1.filesDone == 2 && p1.failed == 0)
            let (_, files, _) = try await env.client.tree(env.repo)
            #expect(files["/Imported/Trip/Day 1/photo.raw"]?.size == 300_000)
            #expect(files.keys.contains { $0.hasPrefix("/Imported/Trip/readme (1)") || $0.hasPrefix("/Imported/Trip/readme(1)") })
            #expect(!files.keys.contains { $0.hasSuffix(".DS_Store") })

            // a second run with the manifest gone re-checks the server and uploads nothing new
            try? fm.removeItem(at: manifest)
            let r2 = ImportRunner(client: env.client, repo: env.repo, destination: "/Imported", root: root, manifest: manifest)
            let p2 = try await r2.run(plan)
            #expect(p2.skippedExisting >= 1 && p2.failed == 0)
        }
    }

    @Test func passwordSignInStoresTheToken() async throws {
        let env = Scratch.env
        let creds = InMemoryCredentialStore()
        let flow = SignInFlow(transport: URLSessionTransport(), credentials: creds)
        let a = AccountConfig(displayName: "Scratch", primaryURL: URL(string: "http://127.0.0.1:9")!,
                              alternateURL: URL(string: env["SEAFILE_TEST_URL"]!)!, username: env["SEAFILE_TEST_USER"]!, deviceName: "Test Mac")
        let summary = try await flow.inspect(a)
        #expect(summary.reachable == [a.alternateURL!] && !summary.version.isEmpty)
        let c = try await flow.signIn(a, password: env["SEAFILE_TEST_PASSWORD"]!)
        #expect(try creds.read(a.credentialKey) != nil)
        #expect(try await c.libraries().count >= 0)
    }

    /// A synthetic RGB gradient PNG (no fixtures needed).
    static func png(width: Int, height: Int) -> Data {
        var rows = Data()
        for y in 0..<height {
            rows.append(0)
            for x in 0..<width { rows.append(contentsOf: [UInt8((x * 4) & 255), UInt8((y * 4) & 255), 128]) }
        }
        func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
        func chunk(_ type: String, _ body: Data) -> Data {
            let td = Data(type.utf8) + body
            let crc = td.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(td.count))) }
            return be(UInt32(body.count)) + td + be(crc)
        }
        let ihdr = be(UInt32(width)) + be(UInt32(height)) + Data([8, 2, 0, 0, 0])
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", ihdr)
            + chunk("IDAT", try! Zlib.deflate(rows)) + chunk("IEND", Data())
    }
}
