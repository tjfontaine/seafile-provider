import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// Shared across extension domains in this process (same app-group volume).
/// Counts whole in-flight copies conservatively; finished copies are in the next
/// filesystem reading. Not a filesystem lock against downloads or other writers.
final class StagingBudget: Sendable {
    static let shared = StagingBudget { url in
        // Don't depend on purgeable storage being reclaimed during a write.
        guard let fs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let free = fs[.systemFreeSize] as? NSNumber, let total = fs[.systemSize] as? NSNumber else { return nil }
        return DiskReading(available: free.int64Value, total: total.int64Value)
    }
    // Leave 1 GiB beyond the download floor for chunk files and transport copies.
    static let transport = 16 * ChunkFiles.maximum
    private let pending = Mutex<Int64>(0)
    private let read: @Sendable (URL) -> DiskReading?

    init(read: @escaping @Sendable (URL) -> DiskReading?) { self.read = read }

    static func cloneOnly(_ source: URL, _ destination: URL) -> Bool {
        #if canImport(Darwin)
        return source.withUnsafeFileSystemRepresentation { src in
            destination.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return false }
                return clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0
            }
        }
        #else
        return false
        #endif
    }

    // File Provider hands packages over as directories. Count all descendants,
    // including hidden files and nested packages, without following symlinks.
    static func measure(_ url: URL) throws -> (bytes: Int64, regular: Bool) {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: url.path)
        if attrs[.type] as? FileAttributeType == .typeDirectory {
            var total: Int64 = 0
            for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                let size = try measure(child).bytes
                guard size <= Int64.max - total else { throw EngineError.lowDiskSpace }
                total += size
            }
            return (total, false)
        }
        guard let size = (attrs[.size] as? NSNumber)?.int64Value, size >= 0 else { throw EngineError.lowDiskSpace }
        return (size, attrs[.type] as? FileAttributeType == .typeRegular)
    }

    func withReservation<T>(at directory: URL, bytes: Int64, _ work: () throws -> T) throws -> T {
        try pending.withLock { held in
            guard bytes >= 0, let disk = read(directory), disk.total > 0, disk.available >= 0,
                  disk.available - DiskGuard.margin(total: disk.total) - Self.transport >= held,
                  disk.available - DiskGuard.margin(total: disk.total) - Self.transport - held >= bytes
            else { throw EngineError.lowDiskSpace }
            held += bytes
        }
        defer { pending.withLock { $0 -= bytes } }
        return try work()
    }
}
