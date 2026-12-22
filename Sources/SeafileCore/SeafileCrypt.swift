import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// Metadata from `api2/repos/<repo_id>/download-info/` for an encrypted Seafile library.
public struct EncryptedRepoInfo: Codable, Sendable, Equatable {
    public var repoID: RepoID
    public var encVersion: Int
    public var salt: String
    public var magic: String
    public var randomKey: String
    public var pwdHash: String
    public var pwdHashAlgo: String
    public var pwdHashParams: String

    public init(
        repoID: RepoID,
        encVersion: Int,
        salt: String = "",
        magic: String = "",
        randomKey: String = "",
        pwdHash: String = "",
        pwdHashAlgo: String = "",
        pwdHashParams: String = ""
    ) {
        self.repoID = repoID
        self.encVersion = encVersion
        self.salt = salt
        self.magic = magic
        self.randomKey = randomKey
        self.pwdHash = pwdHash
        self.pwdHashAlgo = pwdHashAlgo
        self.pwdHashParams = pwdHashParams
    }
}

public enum SeafileCryptError: Error, Sendable, Equatable {
    case unsupportedVersion(Int)
    case invalidHex
    case invalidInputLength
    case wrongPassword
    case cryptoFailure(Int32)
    case unsupportedPlatform
}

/// Client-side Seafile library encryption matching `common/seafile-crypt.c`.
///
/// Key derivation and cipher selection per `enc_version`:
/// - v2: fixed 8-byte salt, PBKDF2-HMAC-SHA256 (1000 / 10), AES-256-CBC (PKCS7)
/// - v3: 32-byte hex `repo_salt`, PBKDF2-HMAC-SHA256 (1000 / 10), **AES-128-ECB** (PKCS7)
/// - v4: 32-byte hex `repo_salt`, PBKDF2-HMAC-SHA256 (1000 / 10), AES-256-CBC (PKCS7)
public struct SeafileCrypt: Codable, Sendable, Equatable {
    public static let keygenIterations: UInt32 = 1000
    public static let ivIterations: UInt32 = 10
    public static let blockSize = 16
    public static let fixedSaltV2: [UInt8] = [0xda, 0x90, 0x45, 0xc3, 0x06, 0xc7, 0xcc, 0x26]

    public let version: Int
    public let key: Data
    public let iv: Data

    public init(version: Int, key: Data, iv: Data) {
        self.version = version
        self.key = key
        self.iv = iv
    }

    /// Keychain key storing the derived `(version, key, iv)` JSON for an unlocked encrypted library.
    public static func keychainKey(repoID: RepoID) -> String {
        "enc-key.\(repoID.value)"
    }

    // MARK: - Key Derivation & Verification

    public static func deriveKey(data: Data, version: Int, repoSalt: String = "") throws -> (key: Data, iv: Data) {
        guard version == 2 || version == 3 || version == 4 else {
            throw SeafileCryptError.unsupportedVersion(version)
        }
        let saltBytes: [UInt8]
        if version >= 3 {
            guard let decoded = Hex.decode(repoSalt), decoded.count == 32 else {
                throw SeafileCryptError.invalidHex
            }
            saltBytes = Array(decoded)
        } else {
            saltBytes = fixedSaltV2
        }
        let key = try pbkdf2SHA256(password: Array(data), salt: saltBytes, iterations: keygenIterations, length: 32)
        let iv = try pbkdf2SHA256(password: key, salt: saltBytes, iterations: ivIterations, length: 16)
        return (Data(key), Data(iv))
    }

    public static func generateMagic(repoID: String, password: String, version: Int, repoSalt: String = "") throws -> String {
        let input = Data((repoID + password).utf8)
        let (key, _) = try deriveKey(data: input, version: version, repoSalt: repoSalt)
        return Hex.encode(key)
    }

    public static func verifyPassword(
        _ password: String,
        repoID: String,
        magic: String,
        version: Int,
        repoSalt: String = ""
    ) throws -> Bool {
        let computed = try generateMagic(repoID: repoID, password: password, version: version, repoSalt: repoSalt)
        return computed.lowercased() == magic.lowercased()
    }

    /// Matches `seafile_decrypt_repo_enc_key`:
    /// decrypts the 48-byte hex `random_key` to a 32-byte `secret_key`, then re-derives `(key, iv)` from `secret_key`.
    public static func decryptRepoKey(
        password: String,
        randomKey: String,
        version: Int,
        repoSalt: String = ""
    ) throws -> SeafileCrypt {
        guard version == 2 || version == 3 || version == 4 else {
            throw SeafileCryptError.unsupportedVersion(version)
        }
        guard let encRandomKey = Hex.decode(randomKey), encRandomKey.count == 48 else {
            throw SeafileCryptError.invalidHex
        }
        let (pwKey, pwIV) = try deriveKey(data: Data(password.utf8), version: version, repoSalt: repoSalt)
        let pwCrypt = SeafileCrypt(version: version, key: pwKey, iv: pwIV)
        let secretKey: Data
        do {
            secretKey = try pwCrypt.decrypt(Data(encRandomKey))
        } catch {
            throw SeafileCryptError.wrongPassword
        }
        guard secretKey.count == 32 else {
            throw SeafileCryptError.wrongPassword
        }
        let (finalKey, finalIV) = try deriveKey(data: secretKey, version: version, repoSalt: repoSalt)
        return SeafileCrypt(version: version, key: finalKey, iv: finalIV)
    }

    // MARK: - Encrypt / Decrypt

    public func encrypt(_ plaintext: Data) throws -> Data {
        guard version == 2 || version == 3 || version == 4 else {
            throw SeafileCryptError.unsupportedVersion(version)
        }
        return try crypt(operation: true, input: plaintext)
    }

    public func decrypt(_ ciphertext: Data) throws -> Data {
        guard version == 2 || version == 3 || version == 4 else {
            throw SeafileCryptError.unsupportedVersion(version)
        }
        guard !ciphertext.isEmpty, ciphertext.count % Self.blockSize == 0 else {
            throw SeafileCryptError.invalidInputLength
        }
        return try crypt(operation: false, input: ciphertext)
    }

    // MARK: - Platform Backend

    private static func pbkdf2SHA256(password: [UInt8], salt: [UInt8], iterations: UInt32, length: Int) throws -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: length)
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            salt.withUnsafeBytes { saltBuf in
                password.withUnsafeBytes { pwBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwBuf.bindMemory(to: Int8.self).baseAddress,
                        password.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        outBuf.bindMemory(to: UInt8.self).baseAddress,
                        length
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SeafileCryptError.cryptoFailure(status)
        }
        return out
        #else
        throw SeafileCryptError.unsupportedPlatform
        #endif
    }

    private func crypt(operation isEncrypt: Bool, input: Data) throws -> Data {
        #if canImport(CommonCrypto)
        // seafile-crypt.c: v3 uses EVP_aes_128_ecb (first 16 bytes of key); v2 and v4 use EVP_aes_256_cbc (32 bytes).
        let isECB = (version == 3)
        let keyLength = isECB ? kCCKeySizeAES128 : kCCKeySizeAES256
        guard key.count >= keyLength else {
            throw SeafileCryptError.invalidInputLength
        }
        if !isECB && iv.count < kCCBlockSizeAES128 {
            throw SeafileCryptError.invalidInputLength
        }
        let op = CCOperation(isEncrypt ? kCCEncrypt : kCCDecrypt)
        var options = CCOptions(kCCOptionPKCS7Padding)
        if isECB {
            options |= CCOptions(kCCOptionECBMode)
        }
        let outCapacity = input.count + kCCBlockSizeAES128
        var out = Data(count: outCapacity)
        var outLength = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                key.prefix(keyLength).withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            op,
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyBuf.baseAddress,
                            keyLength,
                            isECB ? nil : ivBuf.baseAddress,
                            inBuf.baseAddress,
                            input.count,
                            outBuf.baseAddress,
                            outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw SeafileCryptError.cryptoFailure(status)
        }
        out.count = outLength
        return out
        #else
        throw SeafileCryptError.unsupportedPlatform
        #endif
    }
}
