import Foundation
import Synchronization
import Testing
@testable import SeafileCore

struct SeafileCryptTests {
    static let repoID = "6d0e9c3a-5fc3-4743-abba-b10ad6bbd97c"
    static let salt32 = String(repeating: "ab", count: 32) // 64 hex chars = 32 bytes

    #if canImport(CommonCrypto)
    @Test(arguments: [2, 3, 4])
    func roundTripAllVersions(version: Int) throws {
        let salt = version >= 3 ? Self.salt32 : ""
        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("correct horse battery staple".utf8), version: version, repoSalt: salt)
        let crypt = SeafileCrypt(version: version, key: key, iv: iv)

        let samples: [Data] = [
            Data(),
            Data("a".utf8),
            Data("0123456789abcdef".utf8), // exact 16-byte block
            Data(repeating: 0x42, count: 32), // exact 2 blocks
            Data("Seafile encrypted library test payload!".utf8),
            Data((0..<4099).map { UInt8($0 & 0xff) }),
        ]
        for sample in samples {
            let enc = try crypt.encrypt(sample)
            #expect(enc.count % SeafileCrypt.blockSize == 0)
            #expect(enc.count >= sample.count + 1) // PKCS7 always adds 1..16 bytes
            let dec = try crypt.decrypt(enc)
            #expect(dec == sample)
        }
    }

    @Test func version3UsesAES128ECB() throws {
        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("pw".utf8), version: 3, repoSalt: Self.salt32)
        let cryptV3 = SeafileCrypt(version: 3, key: key, iv: iv)
        let (key4, iv4) = try SeafileCrypt.deriveKey(data: Data("pw".utf8), version: 4, repoSalt: Self.salt32)
        let cryptV4 = SeafileCrypt(version: 4, key: key4, iv: iv4)

        let twoIdenticalBlocks = Data(repeating: 0x5a, count: 32)
        let ct3 = try cryptV3.encrypt(twoIdenticalBlocks)
        // ECB encrypts identical 16-byte blocks identically
        #expect(ct3.prefix(16) == ct3.dropFirst(16).prefix(16))

        let ct4 = try cryptV4.encrypt(twoIdenticalBlocks)
        // CBC chains blocks, so identical plaintext blocks differ in ciphertext
        #expect(ct4.prefix(16) != ct4.dropFirst(16).prefix(16))
    }

    @Test(arguments: [2, 3, 4])
    func verifyPasswordMagic(version: Int) throws {
        let salt = version >= 3 ? Self.salt32 : ""
        let magic = try SeafileCrypt.generateMagic(repoID: Self.repoID, password: "secret", version: version, repoSalt: salt)
        #expect(magic.count == 64)
        #expect(try SeafileCrypt.verifyPassword("secret", repoID: Self.repoID, magic: magic, version: version, repoSalt: salt))
        #expect(try SeafileCrypt.verifyPassword("secret", repoID: Self.repoID, magic: magic.uppercased(), version: version, repoSalt: salt))
        #expect(!(try SeafileCrypt.verifyPassword("wrong", repoID: Self.repoID, magic: magic, version: version, repoSalt: salt)))
    }

    @Test(arguments: [2, 3, 4])
    func decryptRepoKeyMatchesRederivation(version: Int) throws {
        let salt = version >= 3 ? Self.salt32 : ""
        let password = "vault-password"
        let secretKey = Data((0..<32).map { UInt8($0 + 1) })

        // Server generates random_key by encrypting 32-byte secret_key with key derived from password
        let (pwKey, pwIV) = try SeafileCrypt.deriveKey(data: Data(password.utf8), version: version, repoSalt: salt)
        let encryptedRandomKey = try SeafileCrypt(version: version, key: pwKey, iv: pwIV).encrypt(secretKey)
        #expect(encryptedRandomKey.count == 48)
        let randomKeyHex = Hex.encode(encryptedRandomKey)

        // Client decrypts random_key -> secret_key -> re-derives final (key, iv)
        let clientCrypt = try SeafileCrypt.decryptRepoKey(password: password, randomKey: randomKeyHex, version: version, repoSalt: salt)
        let (expectedKey, expectedIV) = try SeafileCrypt.deriveKey(data: secretKey, version: version, repoSalt: salt)
        #expect(clientCrypt.key == expectedKey)
        #expect(clientCrypt.iv == expectedIV)

        // Wrong password must throw
        #expect(throws: SeafileCryptError.wrongPassword) {
            _ = try SeafileCrypt.decryptRepoKey(password: "wrong-password", randomKey: randomKeyHex, version: version, repoSalt: salt)
        }
    }

    @Test func invalidInputsThrowCleanErrors() throws {
        #expect(throws: SeafileCryptError.unsupportedVersion(99)) {
            _ = try SeafileCrypt.deriveKey(data: Data("pw".utf8), version: 99)
        }
        #expect(throws: SeafileCryptError.invalidHex) {
            _ = try SeafileCrypt.deriveKey(data: Data("pw".utf8), version: 3, repoSalt: "short")
        }
        #expect(throws: SeafileCryptError.invalidHex) {
            _ = try SeafileCrypt.decryptRepoKey(password: "pw", randomKey: "deadbeef", version: 2)
        }
        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("pw".utf8), version: 2)
        let crypt = SeafileCrypt(version: 2, key: key, iv: iv)
        #expect(throws: SeafileCryptError.invalidInputLength) {
            _ = try crypt.decrypt(Data(repeating: 1, count: 15))
        }
        #expect(throws: SeafileCryptError.invalidInputLength) {
            _ = try crypt.decrypt(Data())
        }
    }

    @Test func clientParsesEncryptedDownloadInfo() async throws {
        struct CryptStubTransport: HTTPTransport {
            let handler: @Sendable (HTTPRequest) throws -> HTTPResponse
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                try handler(request)
            }
        }
        let repo = try #require(RepoID(Self.repoID))
        let home = try #require(URL(string: "http://127.0.0.1:8092"))
        let transport = CryptStubTransport { req in
            if req.url.path.contains("api2/ping") {
                return HTTPResponse(status: 200, headers: [:], body: Data("\"pong\"".utf8))
            }
            let payload: [String: Any] = [
                "token": "sync-tok-123",
                "encrypted": 1,
                "enc_version": 4,
                "salt": Self.salt32,
                "magic": String(repeating: "cd", count: 32),
                "random_key": String(repeating: "ef", count: 48),
                "pwd_hash": "hashval",
                "pwd_hash_algo": "argon2id",
                "pwd_hash_params": "m=65536",
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return HTTPResponse(status: 200, headers: [:], body: data)
        }
        let client = SeafileClient(
            endpoints: EndpointSelector(candidates: [home], transport: transport),
            transport: transport,
            accountToken: "api-tok",
            retry: .none
        )
        let info = try await client.encryptedRepoInfo(repo)
        #expect(info?.repoID == repo)
        #expect(info?.encVersion == 4)
        #expect(info?.salt == Self.salt32)
        #expect(info?.magic == String(repeating: "cd", count: 32))
        #expect(info?.randomKey == String(repeating: "ef", count: 48))
        #expect(info?.pwdHash == "hashval")
        #expect(info?.pwdHashAlgo == "argon2id")
    }

    @Test func fileLayoutEncryptedChecksBlockAlignmentAndOverhead() throws {
        let b1 = ObjectID(String(repeating: "1", count: 40))!
        let f = FileObject(version: 1, size: 100, blockIDs: [b1])
        // Valid: 112 is multiple of 16 and 100 <= 112 <= 116
        let layout = try FileLayout(file: f, blockSizes: [112], encrypted: true)
        #expect(layout.plaintextSize == 100)
        #expect(layout.size == 112)
        // Invalid: not multiple of 16
        #expect(throws: FileLayout.LayoutError.badBlockSize(105)) {
            _ = try FileLayout(file: f, blockSizes: [105], encrypted: true)
        }
        // Invalid: overhead > 16 bytes for 1 block
        #expect(throws: FileLayout.LayoutError.sizeMismatch(expected: 100, actual: 128)) {
            _ = try FileLayout(file: f, blockSizes: [128], encrypted: true)
        }
        // Unencrypted still requires exact match
        #expect(throws: FileLayout.LayoutError.sizeMismatch(expected: 100, actual: 112)) {
            _ = try FileLayout(file: f, blockSizes: [112], encrypted: false)
        }
    }

    @Test func blockReaderDecryptsVerifiedCiphertextBlocks() async throws {
        struct BlockStub: HTTPTransport {
            let cipher: Data
            let blockID: ObjectID
            func send(_ req: HTTPRequest) async throws -> HTTPResponse {
                if req.url.path.contains("api2/ping") {
                    return HTTPResponse(status: 200, headers: [:], body: Data("\"pong\"".utf8))
                }
                if req.url.path.contains("download-info") {
                    return HTTPResponse(status: 200, headers: [:], body: Data(#"{"token":"st"}"#.utf8))
                }
                if req.url.path.contains("/block/\(blockID.hex)") {
                    return HTTPResponse(status: 200, headers: [:], body: cipher)
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }
        let repo = try #require(RepoID(Self.repoID))
        let home = try #require(URL(string: "http://127.0.0.1:8092"))
        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("vault-pw".utf8), version: 4, repoSalt: Self.salt32)
        let crypt = SeafileCrypt(version: 4, key: key, iv: iv)
        let plain = Data("Hello encrypted BlockReader!".utf8)
        let cipher = try crypt.encrypt(plain)
        let bid = SHA1.objectID(cipher)
        let file = FileObject(version: 1, size: Int64(plain.count), blockIDs: [bid])
        let layout = try FileLayout(file: file, blockSizes: [Int64(cipher.count)], encrypted: true)

        let t = BlockStub(cipher: cipher, blockID: bid)
        let client = SeafileClient(
            endpoints: EndpointSelector(candidates: [home], transport: t),
            transport: t,
            accountToken: "api-tok",
            retry: .none
        )
        await client.setRepoCrypt(repo, crypt)

        actor Sink {
            var data = Data()
            func set(_ d: Data) { data = d }
        }
        let sink = Sink()
        try await BlockReader(client: client, repo: repo).fetch(layout, blocks: 0..<1) { _, d in
            await sink.set(d)
        }
        #expect(await sink.data == plain)
    }

    @Test func uploadEncryptsBlocksClientSideNeverSendsPlaintext() async throws {
        final class UploadCapture: HTTPTransport, @unchecked Sendable {
            struct State: Sendable {
                var uploadedBlock: Data?
                var commitBody: Data?
                var hitPlainUploadAPI = false
            }
            let state = Mutex(State())
            func send(_ req: HTTPRequest) async throws -> HTTPResponse {
                let path = req.url.path
                if path.contains("api2/ping") {
                    return HTTPResponse(status: 200, headers: [:], body: Data("\"pong\"".utf8))
                }
                if path.contains("download-info") {
                    return HTTPResponse(status: 200, headers: [:], body: Data(#"{"token":"st"}"#.utf8))
                }
                if path.contains("/file/detail/") || path.contains("api/v2.1/repos/\(SeafileCryptTests.repoID)/file/detail") {
                    return HTTPResponse(status: 404, headers: [:], body: Data())
                }
                if path.contains("/upload-link") {
                    state.withLock { $0.hitPlainUploadAPI = true }
                    return HTTPResponse(status: 200, headers: [:], body: Data(#""http://127.0.0.1:8092/seafhttp/upload-api/x""#.utf8))
                }
                if path.contains("/upload-blks-link") {
                    return HTTPResponse(status: 200, headers: [:], body: Data(#""http://127.0.0.1:8092/seafhttp/upload-blks-api/x""#.utf8))
                }
                if path.contains("/check-blocks") {
                    // Server says all requested blocks are missing
                    return HTTPResponse(status: 200, headers: [:], body: req.body ?? Data("[]".utf8))
                }
                if path.contains("/block/") && req.method == "PUT" {
                    let body = req.body
                    state.withLock { $0.uploadedBlock = body }
                    return HTTPResponse(status: 200, headers: [:], body: Data())
                }
                if path.contains("/upload-blks-api") {
                    let body = req.body ?? Data()
                    state.withLock { $0.commitBody = body }
                    // Echo back computed file id from blockids + file_size
                    let text = String(decoding: body, as: UTF8.self)
                    let blockHex = text.split(separator: "\"").first { $0.count == 40 && Hex.decode(String($0)) != nil }.map(String.init) ?? ""
                    let sizeMatch = text.components(separatedBy: "name=\"file_size\"\r\n\r\n").dropFirst().first?.components(separatedBy: "\r\n").first ?? "0"
                    let f = FSObject.file(FileObject(version: 1, size: Int64(sizeMatch) ?? 0, blockIDs: [ObjectID(blockHex)!]))
                    let resp = try JSONSerialization.data(withJSONObject: [["id": f.computedID.hex, "name": "secret.txt"]])
                    return HTTPResponse(status: 200, headers: [:], body: resp)
                }
                if path.contains("/dir") {
                    return HTTPResponse(status: 200, headers: [:], body: Data(#"{"dirent_list":[]}"#.utf8))
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }
        let repo = try #require(RepoID(Self.repoID))
        let home = try #require(URL(string: "http://127.0.0.1:8092"))
        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("vault-pw".utf8), version: 4, repoSalt: Self.salt32)
        let crypt = SeafileCrypt(version: 4, key: key, iv: iv)
        let plain = Data("TOP-SECRET-PLAINTEXT-MUST-NEVER-LEAVE-DEVICE".utf8)
        let capture = UploadCapture()
        let client = SeafileClient(
            endpoints: EndpointSelector(candidates: [home], transport: capture),
            transport: capture,
            accountToken: "api-tok",
            retry: .none
        )
        await client.setRepoCrypt(repo, crypt)

        struct MemSource: UploadSource {
            let data: Data
            var size: Int64 { Int64(data.count) }
            func read(offset: Int64, count: Int) throws -> Data {
                let lo = Int(offset)
                let hi = min(data.count, lo + count)
                return data[lo..<hi]
            }
        }
        let result = try await client.upload(repo, parentDir: "/", name: "secret.txt", source: MemSource(data: plain), precondition: .mustNotExist)
        let snap = capture.state.withLock { $0 }
        #expect(!snap.hitPlainUploadAPI)
        let uploadedCipher = try #require(snap.uploadedBlock)
        #expect(uploadedCipher != plain)
        #expect(try crypt.decrypt(uploadedCipher) == plain)
        #expect(result.size == Int64(plain.count))
    }

    @Test func syncEngineShowsEncryptedLibraryOnlyWhenUnlocked() async throws {
        struct RepoListStub: HTTPTransport {
            func send(_ req: HTTPRequest) async throws -> HTTPResponse {
                if req.url.path.contains("api2/ping") {
                    return HTTPResponse(status: 200, headers: [:], body: Data("\"pong\"".utf8))
                }
                if req.url.path.contains("api2/repos") {
                    let list = [["id": SeafileCryptTests.repoID, "name": "Vault", "type": "repo", "permission": "rw", "encrypted": true]]
                    return HTTPResponse(status: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: list))
                }
                return HTTPResponse(status: 404, headers: [:], body: Data())
            }
        }
        let repo = try #require(RepoID(Self.repoID))
        let home = try #require(URL(string: "http://127.0.0.1:8092"))
        let t = RepoListStub()
        let client = SeafileClient(
            endpoints: EndpointSelector(candidates: [home], transport: t),
            transport: t,
            accountToken: "api-tok",
            retry: .none
        )
        let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "Test")
        _ = try await engine.refreshLibraries()
        #expect(await engine.isVisible(repo) == false)

        let (key, iv) = try SeafileCrypt.deriveKey(data: Data("vault-pw".utf8), version: 4, repoSalt: Self.salt32)
        await engine.setRepoCrypt(repo, SeafileCrypt(version: 4, key: key, iv: iv))
        #expect(await engine.isVisible(repo) == true)

        await engine.setRepoCrypt(repo, nil)
        #expect(await engine.isVisible(repo) == false)
        await engine.shutdown()
    }

    @Test(.enabled(if: Scratch.enabled))
    func scratchEncryptedLibraryEndToEnd() async throws {
        let client = try await Scratch.client()
        let password = "scratch-vault-password-123!"
        let repoName = "enc-e2e-\(UUID().uuidString.prefix(8))"
        let createResp = try await client.send(
            "api2/repos/",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data("name=\(repoName)&passwd=\(password)".utf8),
            idempotent: false
        )
        let createJSON = try #require(try JSONSerialization.jsonObject(with: createResp.body) as? [String: Any])
        let repo = try #require((createJSON["repo_id"] as? String).flatMap(RepoID.init))
        do {
            // 1. Fetch real encryption metadata from server
            let info = try #require(try await client.encryptedRepoInfo(repo))
            #expect(info.repoID == repo)
            #expect(info.encVersion >= 2)
            #expect(!info.magic.isEmpty)

            // 2. Verify magic against real server (right & wrong password)
            #expect(try SeafileCrypt.verifyPassword(password, repoID: repo.value, magic: info.magic, version: info.encVersion, repoSalt: info.salt))
            #expect(!(try SeafileCrypt.verifyPassword("wrong-pw", repoID: repo.value, magic: info.magic, version: info.encVersion, repoSalt: info.salt)))

            // 3. Derive real repo key (random_key -> secret_key -> re-derive)
            let crypt: SeafileCrypt
            if !info.randomKey.isEmpty {
                crypt = try SeafileCrypt.decryptRepoKey(password: password, randomKey: info.randomKey, version: info.encVersion, repoSalt: info.salt)
            } else {
                let (k, iv) = try SeafileCrypt.deriveKey(data: Data(password.utf8), version: info.encVersion, repoSalt: info.salt)
                crypt = SeafileCrypt(version: info.encVersion, key: k, iv: iv)
            }

            // 4. SyncEngine hides while locked, reveals when unlocked
            let engine = try await SyncEngine(client: client, store: try StateStore(path: nil), deviceName: "EncE2E")
            _ = try await engine.refreshLibraries()
            #expect(await engine.isVisible(repo) == false)

            await engine.setRepoCrypt(repo, crypt)
            _ = try await engine.refreshLibraries()
            #expect(await engine.isVisible(repo) == true)

            // 5. Upload plaintext through client.upload (must encrypt client-side via uploadByBlocks)
            struct MemSource: UploadSource {
                let data: Data
                var size: Int64 { Int64(data.count) }
                func read(offset: Int64, count: Int) throws -> Data {
                    let lo = Int(offset)
                    return data[lo..<min(data.count, lo + count)]
                }
            }
            let plain = Data("Live encrypted Seafile E2E payload — \(UUID().uuidString)".utf8)
            let up = try await client.upload(repo, parentDir: "/", name: "hello-vault.txt", source: MemSource(data: plain), precondition: .mustNotExist)
            #expect(up.size == Int64(plain.count))

            // 6. Confirm server actually stored ciphertext (not plaintext)
            let layout = try await BlockReader(client: client, repo: repo).layout(file: up.fileID)
            #expect(layout.plaintextSize == Int64(plain.count))
            let rawBlock = try await client.block(repo, layout.blockIDs[0])
            #expect(rawBlock != plain)
            #expect(try crypt.decrypt(rawBlock) == plain)

            // 7. Sync and verify SyncEngine.fetchContents & fetchPartial return exact plaintext
            _ = try await engine.sync(repo)
            let kids = try await engine.children(of: .library(repo))
            let item = try #require(kids.first { $0.filename == "hello-vault.txt" })
            let tmpWhole = FileManager.default.temporaryDirectory.appendingPathComponent("enc-whole-\(UUID().uuidString)")
            let tmpPart = FileManager.default.temporaryDirectory.appendingPathComponent("enc-part-\(UUID().uuidString)")
            defer {
                try? FileManager.default.removeItem(at: tmpWhole)
                try? FileManager.default.removeItem(at: tmpPart)
            }
            _ = try await engine.fetchContents(item.id, to: tmpWhole)
            let fetchedWhole = try Data(contentsOf: tmpWhole)
            #expect(fetchedWhole == plain)

            let (_, served) = try await engine.fetchPartial(item.id, range: 0..<16, alignment: 1, to: tmpPart)
            let fetchedPart = try Data(contentsOf: tmpPart)
            #expect(served.upperBound >= 16)
            #expect(fetchedPart.prefix(16) == plain.prefix(16))

            await engine.shutdown()
        } catch {
            try? await client.deleteLibrary(repo)
            throw error
        }
        try? await client.deleteLibrary(repo)
    }
    #endif
}
