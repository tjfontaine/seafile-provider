import Foundation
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
    #endif
}
