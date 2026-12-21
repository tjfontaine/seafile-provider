import Foundation
import Testing
@testable import SeafileCore

/// End-to-end tests filling fundamentals, polish, and performance coverage gaps against the scratch
/// Seafile server (`SEAFILE_TEST_URL=http://127.0.0.1:8092`). Skipped unless `Scratch.enabled`.
@Suite("World-class scratch E2E", .serialized)
struct WorldClassScratchTests {
    struct MemSource: UploadSource {
        let data: Data
        var size: Int64 { Int64(data.count) }
        func read(offset: Int64, count: Int) throws -> Data {
            let lo = Int(offset)
            let hi = min(data.count, lo + count)
            return data[lo..<hi]
        }
    }

    private static func deterministicPayload(size: Int, seed: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        var state = UInt64(seed) &+ 0x9e3779b97f4a7c15
        for i in 0..<size {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            bytes[i] = UInt8(truncatingIfNeeded: state)
        }
        return Data(bytes)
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

    // MARK: - Fundamentals: Multi-block Encrypted Library CRUD & Scrubbing

    @Test(.enabled(if: Scratch.enabled))
    func encryptedMultiBlockCRUDAndPartialReads() async throws {
        let client = try await Scratch.client()
        let password = "wc-vault-password-456!"
        let (repo, crypt) = try await Self.createEncryptedRepo(client, name: "wc-enc-\(UUID().uuidString.prefix(8))", password: password)
        do {
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "WC-Enc")
            await engine.setRepoCrypt(repo, crypt)
            _ = try await engine.refreshLibraries()
            #expect(await engine.isVisible(repo))

            // 10 MiB deterministic payload -> 2 AES-encrypted blocks (8 MiB + 2 MiB, each padded to % 16 == 0)
            let v1 = Self.deterministicPayload(size: 10 << 20, seed: 11)
            let up1 = try await client.upload(repo, parentDir: "/", name: "big-vault.bin", source: MemSource(data: v1), precondition: .mustNotExist)
            #expect(up1.size == Int64(v1.count))

            // Confirm every block on the server is ciphertext (multiple of 16, != plaintext)
            let layout = try await BlockReader(client: client, repo: repo).layout(file: up1.fileID)
            #expect(layout.blockIDs.count == 2)
            #expect(layout.plaintextSize == Int64(v1.count))
            for i in 0..<layout.blockIDs.count {
                let raw = try await client.block(repo, layout.blockIDs[i])
                #expect(raw.count % 16 == 0)
                let start = i * (8 << 20)
                let end = min(v1.count, (i + 1) * (8 << 20))
                let expectedPlain = v1[start..<end]
                #expect(raw != expectedPlain)
                #expect(try crypt.decrypt(raw) == expectedPlain)
            }

            // Sync & whole-file download check
            _ = try await engine.sync(repo)
            let item = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "big-vault.bin" })
            let tmpWhole = FileManager.default.temporaryDirectory.appendingPathComponent("wc-enc-whole-\(UUID().uuidString)")
            let tmpPart1 = FileManager.default.temporaryDirectory.appendingPathComponent("wc-enc-p1-\(UUID().uuidString)")
            let tmpPart2 = FileManager.default.temporaryDirectory.appendingPathComponent("wc-enc-p2-\(UUID().uuidString)")
            defer {
                try? FileManager.default.removeItem(at: tmpWhole)
                try? FileManager.default.removeItem(at: tmpPart1)
                try? FileManager.default.removeItem(at: tmpPart2)
            }
            _ = try await engine.fetchContents(item.id, to: tmpWhole)
            let gotWhole = try Data(contentsOf: tmpWhole)
            #expect(gotWhole.count == v1.count)
            #expect(SHA1.digest(gotWhole) == SHA1.digest(v1))

            // Partial read past the 8 MiB block boundary
            let (_, served1) = try await engine.fetchPartial(item.id, range: 0..<4096, alignment: 1, to: tmpPart1)
            #expect(served1.upperBound >= 4096)
            #expect(try Data(contentsOf: tmpPart1).prefix(4096) == v1.prefix(4096))

            let crossStart = (8 << 20) + 1024
            let crossEnd = crossStart + 4096
            let (_, served2) = try await engine.fetchPartial(item.id, range: Int64(crossStart)..<Int64(crossEnd), alignment: 1, to: tmpPart2)
            #expect(served2.upperBound >= Int64(crossEnd))
            let part2 = try Data(contentsOf: tmpPart2)
            #expect(part2[crossStart..<crossEnd] == v1[crossStart..<crossEnd])

            // Edit (v1 -> v2) with precondition check on encrypted repo
            let v2 = Data("Encrypted v2 updated content!".utf8)
            let up2 = try await client.upload(repo, parentDir: "/", name: "big-vault.bin", source: MemSource(data: v2), precondition: .expectFileID(up1.fileID))
            #expect(up2.fileID != up1.fileID)
            _ = try await engine.sync(repo)
            let itemV2 = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "big-vault.bin" })
            _ = try await engine.fetchContents(itemV2.id, to: tmpWhole)
            #expect(try Data(contentsOf: tmpWhole) == v2)

            // Rename encrypted file and verify still readable
            try await client.rename(repo, path: "/big-vault.bin", to: "vault-renamed.bin")
            _ = try await engine.sync(repo)
            let renamed = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "vault-renamed.bin" })
            _ = try await engine.fetchContents(renamed.id, to: tmpWhole)
            #expect(try Data(contentsOf: tmpWhole) == v2)

            // Re-lock hides repo and refuses further writes
            await engine.setRepoCrypt(repo, nil)
            #expect(await engine.isVisible(repo) == false)
            await #expect(throws: EngineError.encryptedLibrary) {
                _ = try await engine.children(of: .library(repo))
            }

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }

    // MARK: - Polish: Share Links, Version History & Restore, Activity, Search, Storage Quota

    @Test(.enabled(if: Scratch.enabled))
    func productivityAPIsEndToEnd() async throws {
        let client = try await Scratch.client()
        let repoName = "wc-polish-\(UUID().uuidString.prefix(8))"
        let repo = try await client.createLibrary(repoName)
        do {
            let uniqueMarker = "Needle\(UUID().uuidString.prefix(6))"
            let fileName = "\(uniqueMarker)-notes.txt"
            let v1 = Data("Version one body — \(uniqueMarker)".utf8)
            let v2 = Data("Version two edited body — \(uniqueMarker)".utf8)

            let up1 = try await client.upload(repo, parentDir: "/", name: fileName, source: MemSource(data: v1), precondition: .mustNotExist)
            let up2 = try await client.upload(repo, parentDir: "/", name: fileName, source: MemSource(data: v2), precondition: .expectFileID(up1.fileID))
            #expect(up2.fileID != up1.fileID)

            // Share Links: create -> list -> verify -> delete -> verify gone
            let created = try await client.createShareLink(repo: repo, path: "/\(fileName)", options: ShareLinkOptions(permissions: ShareLinkPermissions(canEdit: false, canDownload: true)))
            #expect(!created.token.isEmpty)
            let listed = try await client.listShareLinks(repo: repo, path: "/\(fileName)")
            #expect(listed.contains { $0.token == created.token })
            try await client.deleteShareLink(token: created.token)
            let afterDelete = try await client.listShareLinks(repo: repo, path: "/\(fileName)")
            #expect(!afterDelete.contains { $0.token == created.token })

            // Version History: verify >=2 revisions and revert back to v1
            let revisions = try await client.fileRevisions(repo, path: "/\(fileName)", limit: 20)
            #expect(revisions.count >= 2)
            let oldest = try #require(revisions.last)
            try await client.revertFile(repo, path: "/\(fileName)", commitID: oldest.commitID)

            // Verify reverted file matches v1 bytes
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "WC-Polish")
            _ = try await engine.refreshLibraries()
            _ = try await engine.sync(repo)
            let item = try #require((try await engine.children(of: .library(repo))).first { $0.filename == fileName })
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wc-rev-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            _ = try await engine.fetchContents(item.id, to: tmp)
            #expect(try Data(contentsOf: tmp) == v1)

            // Activity feed + Search + Account storage
            let activities = try await client.serverActivities(page: 1, perPage: 25)
            #expect(!activities.isEmpty)

            let lib = try #require((try await client.libraries()).first { $0.id == repo })
            let hits = try await client.searchFiles(in: lib, query: uniqueMarker)
            #expect(hits.contains { $0.name == fileName })

            let storage = try await client.accountStorage()
            #expect(storage.usage >= 0)

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }

    // MARK: - Performance: Block Dedup, Scattered Partial Reads, Bulk Directory Listing

    @Test(.enabled(if: Scratch.enabled))
    func blockDedupPartialScrubAndBulkListing() async throws {
        let client = try await Scratch.client()
        let repo = try await client.createLibrary("wc-perf-\(UUID().uuidString.prefix(8))")
        do {
            // 1. Upload 9 MiB file (2 blocks), then re-upload same bytes under a second name -> 0 missing blocks!
            let big = Self.deterministicPayload(size: 9 << 20, seed: 77)
            let first = try await client.uploadByBlocks(repo, parentDir: "/", name: "source.bin", source: MemSource(data: big))
            let hashed = try ContentHasher().hash(MemSource(data: big))
            #expect(hashed.blockIDs.count == 2)
            let missingOnDedup = try await client.missingBlocks(repo, hashed.blockIDs)
            #expect(missingOnDedup.isEmpty)

            let dedupStart = ContinuousClock.now
            let second = try await client.uploadByBlocks(repo, parentDir: "/", name: "copy.bin", source: MemSource(data: big))
            let dedupElapsed = ContinuousClock.now - dedupStart
            #expect(second.fileID == first.fileID)
            #expect(dedupElapsed < .seconds(5))

            // 2. Scattered 64 KiB partial reads (video scrubbing) at 4 offsets across the 9 MiB file
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "WC-Perf")
            _ = try await engine.refreshLibraries()
            _ = try await engine.sync(repo)
            let item = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "source.bin" })
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wc-scrub-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let offsets: [Int64] = [0, 2 << 20, 5 << 20, (8 << 20) + 128]
            for off in offsets {
                let wantEnd = off + (64 << 10)
                let (_, served) = try await engine.fetchPartial(item.id, range: off..<wantEnd, alignment: 4096, to: tmp)
                #expect(served.lowerBound <= off)
                #expect(served.upperBound >= wantEnd)
                let buf = try Data(contentsOf: tmp)
                let relLo = Int(off)
                let relHi = Int(wantEnd)
                #expect(buf[relLo..<relHi] == big[relLo..<relHi])
            }

            // 3. Bulk listing: 30 files in one folder
            try await client.makeDirectory(repo, path: "/bulk")
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<30 {
                    let payload = Data("file-\(i)".utf8)
                    group.addTask {
                        _ = try await client.upload(repo, parentDir: "/bulk", name: "item-\(i).txt", source: MemSource(data: payload), precondition: .mustNotExist)
                    }
                }
                try await group.waitForAll()
            }
            _ = try await engine.sync(repo)
            let bulkDir = try #require((try await engine.children(of: .library(repo))).first { $0.filename == "bulk" })
            let kids = try await engine.children(of: bulkDir.id)
            #expect(kids.count == 30)

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }
}
