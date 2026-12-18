import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// SHA-1, used only to verify content-addressed Seafile objects and blocks (not for security).
/// CryptoKit on Apple platforms; a small portable implementation elsewhere (Linux tests and tools).
public enum SHA1 {
    /// The SHA-1 of `data`, in hex. Not a hex encoder: for bytes as hex use `Hex.encode` (review
    /// finding 60: the seal key and MAC went through this and came out hashed).
    public static func hexDigest(_ data: some DataProtocol) -> String { Hex.encode(digest(data)) }

    public static func objectID(_ data: some DataProtocol) -> ObjectID {
        ObjectID(unchecked: hexDigest(data))
    }

    public static func digest(_ data: some DataProtocol) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(Insecure.SHA1.hash(data: Data(data)))
        #else
        var s = State()
        s.update(Array(data))
        return s.finish()
        #endif
    }

    struct State {
        var h: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0)
        var buffer: [UInt8] = []
        var length: UInt64 = 0

        mutating func update(_ bytes: [UInt8]) {
            length &+= UInt64(bytes.count)
            var i = 0
            if !buffer.isEmpty {
                let take = min(64 - buffer.count, bytes.count)
                buffer += bytes[0..<take]
                i = take
                if buffer.count == 64 { block(buffer[...]); buffer.removeAll(keepingCapacity: true) }
            }
            while i + 64 <= bytes.count { block(bytes[i..<i + 64]); i += 64 }
            if i < bytes.count { buffer += bytes[i...] }
        }

        mutating func finish() -> [UInt8] {
            let bits = length &* 8
            var pad: [UInt8] = [0x80]
            let rem = (buffer.count + 1) % 64
            pad += [UInt8](repeating: 0, count: rem <= 56 ? 56 - rem : 120 - rem)
            for s in stride(from: 56, through: 0, by: -8) { pad.append(UInt8(truncatingIfNeeded: bits >> UInt64(s))) }
            let saved = length
            update(pad)
            length = saved
            var out: [UInt8] = []
            for w in [h.0, h.1, h.2, h.3, h.4] {
                out += [UInt8(w >> 24), UInt8(truncatingIfNeeded: w >> 16), UInt8(truncatingIfNeeded: w >> 8), UInt8(truncatingIfNeeded: w)]
            }
            return out
        }

        private mutating func block(_ chunk: ArraySlice<UInt8>) {
            var w = [UInt32](repeating: 0, count: 80)
            let base = chunk.startIndex
            for t in 0..<16 {
                let j = base + t * 4
                w[t] = UInt32(chunk[j]) << 24 | UInt32(chunk[j + 1]) << 16 | UInt32(chunk[j + 2]) << 8 | UInt32(chunk[j + 3])
            }
            for t in 16..<80 {
                let x = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]
                w[t] = (x << 1) | (x >> 31)
            }
            var (a, b, c, d, e) = h
            for t in 0..<80 {
                let f: UInt32, k: UInt32
                switch t {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[t]
                e = d; d = c; c = (b << 30) | (b >> 2); b = a; a = temp
            }
            h = (h.0 &+ a, h.1 &+ b, h.2 &+ c, h.3 &+ d, h.4 &+ e)
        }
    }
}


/// Bytes as lowercase hex, and back.
public enum Hex {
    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 0x0f)]) }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ hex: String) -> [UInt8]? {
        let u = Array(hex.utf8)
        guard u.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: c - 0x30
            case 0x61...0x66: c - 0x61 + 10
            case 0x41...0x46: c - 0x41 + 10
            default: nil
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(u.count / 2)
        var i = 0
        while i < u.count {
            guard let hi = nibble(u[i]), let lo = nibble(u[i + 1]) else { return nil }
            out.append(hi << 4 | lo); i += 2
        }
        return out
    }
}
