import CZlib
import Foundation

public enum ZlibError: Error, Equatable {
    case failed(code: Int32)
    case tooLarge
}

/// zlib (RFC 1950) compression as Seafile stores fs objects (repo version 1).
public enum Zlib {
    /// Upper bound for one inflated object; a directory of 10^5 entries is ~15 MB of JSON.
    public static let maxInflatedSize = 256 << 20

    public static func inflate(_ input: Data) throws -> Data {
        var stream = z_stream()
        var rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw ZlibError.failed(code: rc) }
        defer { inflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let inBytes = [UInt8](input)
        return try inBytes.withUnsafeBufferPointer { inp in
            stream.next_in = UnsafeMutablePointer(mutating: inp.baseAddress)
            stream.avail_in = uInt(inp.count)
            repeat {
                rc = chunk.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(buf.count)
                    return CZlib.inflate(&stream, Z_NO_FLUSH)
                }
                guard rc == Z_OK || rc == Z_STREAM_END else { throw ZlibError.failed(code: rc) }
                out.append(contentsOf: chunk[0..<(chunk.count - Int(stream.avail_out))])
                if out.count > maxInflatedSize { throw ZlibError.tooLarge }
                if rc == Z_OK && stream.avail_in == 0 && stream.avail_out != 0 {
                    throw ZlibError.failed(code: Z_BUF_ERROR) // truncated input
                }
            } while rc != Z_STREAM_END
            return out
        }
    }

    public static func deflate(_ input: Data, level: Int32 = Z_DEFAULT_COMPRESSION) throws -> Data {
        var stream = z_stream()
        var rc = deflateInit_(&stream, level, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw ZlibError.failed(code: rc) }
        defer { deflateEnd(&stream) }
        let inBytes = [UInt8](input)
        var out = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(inBytes.count))) + 16)
        rc = inBytes.withUnsafeBufferPointer { inp in
            out.withUnsafeMutableBufferPointer { o in
                stream.next_in = UnsafeMutablePointer(mutating: inp.baseAddress)
                stream.avail_in = uInt(inp.count)
                stream.next_out = o.baseAddress
                stream.avail_out = uInt(o.count)
                return CZlib.deflate(&stream, Z_FINISH)
            }
        }
        guard rc == Z_STREAM_END else { throw ZlibError.failed(code: rc) }
        return Data(out[0..<Int(stream.total_out)])
    }
}
