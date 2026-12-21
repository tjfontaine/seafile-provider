import Foundation
import Testing
@testable import SeafileCore

/// Brutal real-world edge-case E2E tests hunting for bugs in filenames, boundaries,
/// encryption lifecycle, conflicts, empty files, deep nesting, and special-char API paths.
@Suite("Edge-case scratch E2E", .serialized)
struct EdgeCaseScratchTests {
    struct MemSource: UploadSource {
        let data: Data
        var size: Int64 { Int64(data.count) }
        func read(offset: Int64, count: Int) throws -> Data {
            let lo = Int(offset)
            let hi = min(data.count, lo + count)
            return data[lo..<hi]
        }
    }

    private static func createEncryptedRepo(_ client: SeafileClient, name: String, password: String) async throws -> (RepoID, SeafileCrypt) {
        let createResp = try await client.send(
            "api2/repos/",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data("name=\(name)&passwd=\(password)".utf8),
            idempotent: false
        )
        let json = try #require(try JSONSerialization.jsonObject(with: createResp.body) as? [String: Any])
        let repo = try #require((json["repo_id"] as? String).flatMap(RepoID.init))
        let info = try #require(try await client.encryptedRepoInfo(repo))
        let crypt: SeafileCrypt
        if !info.randomKey.isEmpty {
            crypt = try SeafileCrypt.decryptRepoKey(password: password, randomKey: info.randomKey, version: info.encVersion, repoSalt: info.salt)
        } else {
            let (k, iv) = try SeafileCrypt.deriveKey(data: Data(password.utf8), version: info.encVersion, repoSalt: info.salt)
            crypt = SeafileCrypt(version: info.encVersion, key: k, iv: iv)
        }
        return (repo, crypt)
    }

    // MARK: - Encrypted Edge Cases: 0-byte, AES Block Boundaries, Deep Move, Revert, Conflict, Wrong Key

    @Test(.enabled(if: Scratch.enabled))
    func encryptedBoundariesEmptyRevertConflictAndWrongKey() async throws {
        let client = try await Scratch.client()
        let (repo, crypt) = try await Self.createEncryptedRepo(client, name: "ec-enc-\(UUID().uuidString.prefix(8))", password: "edge-case-password-99!")
        do {
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "EC-Enc")
            await engine.setRepoCrypt(repo, crypt)
            _ = try await engine.refreshLibraries()

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ec-enc-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }

            // 1. 0-byte empty file + exact AES block boundaries (1, 15, 16, 17, 31, 32, 33 bytes)
            let boundarySizes = [0, 1, 15, 16, 17, 31, 32, 33]
            var uploadedBySize: [Int: (Data, UploadResult)] = [:]
            for sz in boundarySizes {
                let data = Data((0..<sz).map { UInt8(($0 * 37 + sz) & 0xff) })
                let name = "sz-\(sz).bin"
                let up = try await client.upload(repo, parentDir: "/", name: name, source: MemSource(data: data), precondition: .mustNotExist)
                #expect(up.size == Int64(sz))
                uploadedBySize[sz] = (data, up)
            }

            _ = try await engine.sync(repo)
            let kids = try await engine.children(of: .library(repo))
            for sz in boundarySizes {
                let (expected, _) = try #require(uploadedBySize[sz])
                let item = try #require(kids.first { $0.filename == "sz-\(sz).bin" })
                _ = try await engine.fetchContents(item.id, to: tmp)
                #expect(try Data(contentsOf: tmp) == expected)

                // Empty file partial read must return 0..<0 without crashing
                if sz == 0 {
                    let (_, served) = try await engine.fetchPartial(item.id, range: 0..<16, alignment: 1, to: tmp)
                    #expect(served == 0..<0)
                }
            }

            // 2. Exact 8 MiB (1 block) and 8 MiB + 1 byte (2 blocks)
            for sz in [8 << 20, (8 << 20) + 1] {
                let data = Data(repeating: UInt8(sz & 0xff), count: sz)
                let name = "mb-\(sz).bin"
                let up = try await client.upload(repo, parentDir: "/", name: name, source: MemSource(data: data), precondition: .mustNotExist)
                let layout = try await BlockReader(client: client, repo: repo).layout(file: up.fileID)
                #expect(layout.plaintextSize == Int64(sz))
                #expect(layout.blockIDs.count == (sz == (8 << 20) ? 1 : 2))
                // Verify PKCS7 full-block padding on exact 8 MiB boundary (16 extra bytes!)
                if sz == (8 << 20) {
                    #expect(layout.size == Int64(sz + 16))
                }
                _ = try await engine.sync(repo)
                let item = try #require((try await engine.children(of: .library(repo))).first { $0.filename == name })
                _ = try await engine.fetchContents(item.id, to: tmp)
                let got = try Data(contentsOf: tmp)
                #expect(got.count == sz)
                #expect(SHA1.digest(got) == SHA1.digest(data))
            }

            // 3. Conflict on encrypted file: stale expectFileID throws .conflict without clobbering server
            let v1 = Data("enc-v1".utf8)
            let v2 = Data("enc-v2-winner".utf8)
            let vStale = Data("enc-stale-loser".utf8)
            let u1 = try await client.upload(repo, parentDir: "/", name: "conflict.txt", source: MemSource(data: v1), precondition: .mustNotExist)
            let u2 = try await client.upload(repo, parentDir: "/", name: "conflict.txt", source: MemSource(data: v2), precondition: .expectFileID(u1.fileID))
            await #expect(throws: SeafileError.conflict(serverFileID: u2.fileID)) {
                _ = try await client.upload(repo, parentDir: "/", name: "conflict.txt", source: MemSource(data: vStale), precondition: .expectFileID(u1.fileID))
            }

            // 4. Encrypted Version History & revertFile back to v1
            let revs = try await client.fileRevisions(repo, path: "/conflict.txt", limit: 10)
            #expect(revs.count >= 2)
            let oldest = try #require(revs.last)
            try await client.revertFile(repo, path: "/conflict.txt", commitID: oldest.commitID)
            _ = try await engine.sync(repo)
            let reverted = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "conflict.txt" })
            _ = try await engine.fetchContents(reverted.id, to: tmp)
            #expect(try Data(contentsOf: tmp) == v1)

            // 5. Wrong encryption key must fail cleanly and NOT leave a half-written file behind
            let (badKey, badIV) = try SeafileCrypt.deriveKey(data: Data("totally-wrong-password".utf8), version: crypt.version, repoSalt: String(repeating: "00", count: 32))
            await engine.setRepoCrypt(repo, SeafileCrypt(version: crypt.version, key: badKey, iv: badIV))
            try? FileManager.default.removeItem(at: tmp)
            do {
                _ = try await engine.fetchContents(reverted.id, to: tmp)
                Issue.record("Expected decryption failure with wrong key")
            } catch {
                #expect(!FileManager.default.fileExists(atPath: tmp.path))
            }

            // 6. Deep nested encrypted folders + move + delete
            await engine.setRepoCrypt(repo, crypt)
            try await client.makeDirectory(repo, path: "/d1")
            try await client.makeDirectory(repo, path: "/d1/d2")
            try await client.makeDirectory(repo, path: "/d1/d2/d3")
            try await client.makeDirectory(repo, path: "/dest")
            let deep = Data("deep-secret".utf8)
            _ = try await client.upload(repo, parentDir: "/d1/d2/d3", name: "deep.txt", source: MemSource(data: deep), precondition: .mustNotExist)
            try await client.move(repo, path: "/d1/d2/d3/deep.txt", toRepo: repo, toDir: "/dest")
            _ = try await engine.sync(repo)
            let destDir = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "dest" })
            let moved = try #require((try await engine.children(of: destDir.id)).first { $0.filename == "deep.txt" })
            _ = try await engine.fetchContents(moved.id, to: tmp)
            #expect(try Data(contentsOf: tmp) == deep)

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }

    // MARK: - Tricky Filenames Across Every API Surface (Spaces, Unicode, Emoji, #, %, +, &, Parens)

    @Test(.enabled(if: Scratch.enabled))
    func trickyFilenamesAcrossUploadShareHistoryAndSearch() async throws {
        let client = try await Scratch.client()
        let repo = try await client.createLibrary("ec-names-\(UUID().uuidString.prefix(8))")
        do {
            let names = [
                "café notes.txt",
                "📄 Report 2026.txt",
                "draft #1 (100% done) + notes & more.txt",
                "file;with=chars,and[brackets].txt",
            ]
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "EC-Names")
            _ = try await engine.refreshLibraries()
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ec-names-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }

            for name in names {
                let v1 = Data("v1 for \(name)".utf8)
                let v2 = Data("v2 for \(name)".utf8)
                let up1 = try await client.upload(repo, parentDir: "/", name: name, source: MemSource(data: v1), precondition: .mustNotExist)
                let up2 = try await client.upload(repo, parentDir: "/", name: name, source: MemSource(data: v2), precondition: .expectFileID(up1.fileID))
                #expect(up2.fileID != up1.fileID)

                // Share link create -> list -> delete
                let sl = try await client.createShareLink(repo: repo, path: "/\(name)", options: ShareLinkOptions(permissions: ShareLinkPermissions(canEdit: false, canDownload: true)))
                let listed = try await client.listShareLinks(repo: repo, path: "/\(name)")
                #expect(listed.contains { $0.token == sl.token })
                try await client.deleteShareLink(token: sl.token)

                // Revision history -> revert back to v1
                let revs = try await client.fileRevisions(repo, path: "/\(name)", limit: 10)
                #expect(revs.count >= 2)
                try await client.revertFile(repo, path: "/\(name)", commitID: revs.last!.commitID)
            }

            _ = try await engine.sync(repo)
            let kids = try await engine.children(of: .library(repo))
            for name in names {
                let item = try #require(kids.first { $0.filename == name })
                _ = try await engine.fetchContents(item.id, to: tmp)
                #expect(try Data(contentsOf: tmp) == Data("v1 for \(name)".utf8))
            }

            // Special-character search queries must never throw or crash
            let lib = try #require((try await client.libraries()).first { $0.id == repo })
            for q in ["", "   ", "#1", "100%", "café", "a&b=c", "'\"<>"] {
                _ = try await client.searchFiles(in: lib, query: q)
            }

            // Identical repeated 8 MiB block inside a single 16 MiB file (dedup within one file!)
            let chunk = Data((0..<(8 << 20)).map { UInt8($0 & 0xff) })
            let repeated = chunk + chunk
            let dupUp = try await client.uploadByBlocks(repo, parentDir: "/", name: "repeated-16m.bin", source: MemSource(data: repeated))
            let layout = try await BlockReader(client: client, repo: repo).layout(file: dupUp.fileID)
            #expect(layout.blockIDs.count == 2)
            #expect(layout.blockIDs[0] == layout.blockIDs[1]) // deduplicated block ID!
            _ = try await engine.sync(repo)
            let repItem = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "repeated-16m.bin" })
            _ = try await engine.fetchContents(repItem.id, to: tmp)
            #expect(try Data(contentsOf: tmp).count == repeated.count)
            #expect(SHA1.digest(try Data(contentsOf: tmp)) == SHA1.digest(repeated))

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }

    // MARK: - Unencrypted 0-Byte File, Deep Nesting & Folder Move

    @Test(.enabled(if: Scratch.enabled))
    func emptyFileDeepNestingAndFolderMove() async throws {
        let client = try await Scratch.client()
        let repo = try await client.createLibrary("ec-tree-\(UUID().uuidString.prefix(8))")
        do {
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "EC-Tree")
            _ = try await engine.refreshLibraries()
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ec-tree-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }

            // 0-byte file
            let emptyUp = try await client.upload(repo, parentDir: "/", name: "empty.txt", source: MemSource(data: Data()), precondition: .mustNotExist)
            #expect(emptyUp.size == 0)
            _ = try await engine.sync(repo)
            let emptyItem = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "empty.txt" })
            _ = try await engine.fetchContents(emptyItem.id, to: tmp)
            #expect(try Data(contentsOf: tmp).isEmpty)
            let (_, served) = try await engine.fetchPartial(emptyItem.id, range: 0..<0, alignment: 1, to: tmp)
            #expect(served == 0..<0)

            // 5-level deep folder, move entire subtree, verify child intact
            try await client.makeDirectory(repo, path: "/l1")
            try await client.makeDirectory(repo, path: "/l1/l2")
            try await client.makeDirectory(repo, path: "/l1/l2/l3")
            try await client.makeDirectory(repo, path: "/l1/l2/l3/l4")
            try await client.makeDirectory(repo, path: "/l1/l2/l3/l4/l5")
            try await client.makeDirectory(repo, path: "/target")
            let body = Data("five levels deep!".utf8)
            _ = try await client.upload(repo, parentDir: "/l1/l2/l3/l4/l5", name: "leaf.txt", source: MemSource(data: body), precondition: .mustNotExist)

            try await client.move(repo, path: "/l1/l2", toRepo: repo, toDir: "/target")
            _ = try await engine.sync(repo)
            var cur = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "target" })
            for segment in ["l2", "l3", "l4", "l5"] {
                cur = try #require((try await engine.children(of: cur.id)).first { $0.filename == segment })
            }
            let leaf = try #require((try await engine.children(of: cur.id)).first { $0.filename == "leaf.txt" })
            _ = try await engine.fetchContents(leaf.id, to: tmp)
            #expect(try Data(contentsOf: tmp) == body)

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }
}
