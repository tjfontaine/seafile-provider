import Foundation

/// Where each block of a file sits, from the file object plus `block-map` (the size of each block).
/// Seafile blocks here are at most 8 MiB, so a byte range maps to a few whole blocks: the block GET
/// ignores HTTP Range (checked on 13.0.32), so partial reads fetch whole blocks and slice.
public struct FileLayout: Sendable, Equatable {
    public let blockIDs: [ObjectID]
    /// Cumulative end offset of each block (exclusive).
    public let ends: [Int64]

    public enum LayoutError: Error, Equatable { case countMismatch, sizeMismatch(expected: Int64, actual: Int64) }

    public init(file: FileObject, blockSizes: [Int64]) throws {
        guard blockSizes.count == file.blockIDs.count else { throw LayoutError.countMismatch }
        var off: Int64 = 0
        var ends: [Int64] = []
        for s in blockSizes { off += s; ends.append(off) }
        guard off == file.size else { throw LayoutError.sizeMismatch(expected: file.size, actual: off) }
        blockIDs = file.blockIDs
        self.ends = ends
    }

    public var size: Int64 { ends.last ?? 0 }

    public func start(ofBlock i: Int) -> Int64 { i == 0 ? 0 : ends[i - 1] }

    /// Indexes of the blocks that cover `range` (clamped to the file).
    public func blocks(covering range: Range<Int64>) -> Range<Int> {
        let lo = max(0, range.lowerBound), hi = min(size, range.upperBound)
        guard lo < hi else { return 0..<0 }
        let first = firstIndex { $0 > lo }
        let last = firstIndex { $0 >= hi }
        return first..<(last + 1)
    }

    private func firstIndex(_ pred: (Int64) -> Bool) -> Int {
        var lo = 0, hi = ends.count
        while lo < hi { let m = (lo + hi) / 2; if pred(ends[m]) { hi = m } else { lo = m + 1 } }
        return lo
    }
}
