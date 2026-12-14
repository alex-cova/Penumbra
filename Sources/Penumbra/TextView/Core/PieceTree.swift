import Foundation

struct PieceNodeID: RedBlackTreeNodeID {
    let id = UUID()
}

final class PieceNodeData {
    var piece: PieceTree.Piece
    var nodeTotalLineFeedCount: Int

    init(_ piece: PieceTree.Piece) {
        self.piece = piece
        self.nodeTotalLineFeedCount = piece.lineFeedCount
    }
}

final class PieceChildrenUpdater: RedBlackTreeChildrenUpdater<PieceNodeID, Int, PieceNodeData> {
    override func updateAfterChangingChildren(of node: Node) -> Bool {
        var lineFeeds = node.data.piece.lineFeedCount
        if let left = node.left {
            lineFeeds += left.data.nodeTotalLineFeedCount
        }
        if let right = node.right {
            lineFeeds += right.data.nodeTotalLineFeedCount
        }
        if lineFeeds != node.data.nodeTotalLineFeedCount {
            node.data.nodeTotalLineFeedCount = lineFeeds
            return true
        }
        return false
    }
}

typealias PieceNode = RedBlackTreeNode<PieceNodeID, Int, PieceNodeData>
typealias PieceNodeTree = RedBlackTree<PieceNodeID, Int, PieceNodeData>

/// Immutable copy of piece-tree buffers for EIP ranged reads off the editor thread.
struct PieceTreeContentSnapshot: Sendable, FindTextSource {
    struct PieceCopy: Sendable {
        var sourceIsOriginal: Bool
        var utf8Offset: Int
        var utf8Length: Int
        var utf16Length: Int
        var originalUTF16Start: Int
    }

    let original: FileMapping?
    let addBuffer: Data
    let pieces: [PieceCopy]
    let originalCheckpoints: [UTF8DocumentScanner.Checkpoint]
    let utf16Length: Int
    let utf8Length: Int

    var contiguousNSString: NSString? { nil }

    func substring(utf16Offset: Int, length: Int) -> String {
        let location = max(0, utf16Offset)
        let take = max(0, min(length, utf16Length - location))
        guard take > 0 else {
            return ""
        }
        let units = utf16Units(in: NSRange(location: location, length: take))
        return String(utf16CodeUnits: units, count: units.count)
    }

    func prefetch(utf16Range: NSRange) {
        guard let original else {
            return
        }
        let location = max(0, utf16Range.location)
        let length = min(max(utf16Range.length, 0), max(0, utf16Length - location))
        guard length > 0 else {
            return
        }
        var remainingCap = PieceTree.prefetchByteCap
        var cursor = location
        let end = location + length
        var utf16 = 0
        for piece in pieces {
            if remainingCap <= 0 || cursor >= end {
                break
            }
            let pieceEnd = utf16 + piece.utf16Length
            if piece.sourceIsOriginal, cursor < pieceEnd, end > utf16 {
                let local = max(cursor, utf16) - utf16
                let take = min(end, pieceEnd) - (utf16 + local)
                if take > 0 {
                    withUTF8(of: piece) { bytes in
                        let utf8Start = piece.utf8Offset + utf8Offset(in: piece, localUTF16: local, bytes: bytes)
                        let utf8End = piece.utf8Offset + utf8EndOffset(in: piece, localUTF16: local + take, bytes: bytes)
                        let count = min(max(utf8End - utf8Start, 0), remainingCap)
                        if count > 0 {
                            original.prefetch(byteOffset: utf8Start, count: count)
                            remainingCap -= count
                        }
                    }
                    cursor += take
                }
            } else if cursor < pieceEnd {
                cursor = pieceEnd
            }
            utf16 = pieceEnd
        }
    }

    private func utf16Units(in range: NSRange) -> [unichar] {
        var result: [unichar] = []
        result.reserveCapacity(max(range.length, 0))
        var remaining = range.length
        var location = range.location
        var utf16 = 0
        for piece in pieces {
            let pieceEnd = utf16 + piece.utf16Length
            if location < pieceEnd && remaining > 0 {
                let local = location - utf16
                let take = min(remaining, piece.utf16Length - local)
                withUTF8(of: piece) { bytes in
                    appendUTF16Units(of: piece, localUTF16: local, take: take, bytes: bytes, into: &result)
                }
                remaining -= take
                location += take
            }
            utf16 = pieceEnd
            if remaining <= 0 {
                break
            }
        }
        return result
    }

    private func appendUTF16Units(
        of piece: PieceCopy,
        localUTF16: Int,
        take: Int,
        bytes: UnsafeRawBufferPointer,
        into result: inout [unichar]
    ) {
        if !piece.sourceIsOriginal || originalCheckpoints.isEmpty {
            UTF8DocumentScanner.appendUTF16Units(from: bytes, utf16Offset: localUTF16, length: take, into: &result)
            return
        }
        let targetUTF16 = piece.originalUTF16Start + localUTF16
        var startUTF8 = piece.utf8Offset
        var baseUTF16 = piece.originalUTF16Start
        if let checkpoint = lastCheckpoint(utf16Offset: targetUTF16),
           checkpoint.utf8Offset >= piece.utf8Offset,
           checkpoint.utf16Offset <= targetUTF16 {
            startUTF8 = checkpoint.utf8Offset
            baseUTF16 = checkpoint.utf16Offset
        }
        let limit = piece.utf8Offset + piece.utf8Length
        let extraBytes = UnsafeRawBufferPointer(
            start: bytes.baseAddress.map { $0 + (startUTF8 - piece.utf8Offset) },
            count: max(limit - startUTF8, 0)
        )
        UTF8DocumentScanner.appendUTF16Units(
            from: extraBytes,
            utf16Offset: targetUTF16 - baseUTF16,
            length: take,
            into: &result
        )
    }

    private func utf8Offset(in piece: PieceCopy, localUTF16: Int, bytes: UnsafeRawBufferPointer) -> Int {
        resolveUTF8Offset(in: piece, localUTF16: localUTF16, bytes: bytes, end: false)
    }

    private func utf8EndOffset(in piece: PieceCopy, localUTF16: Int, bytes: UnsafeRawBufferPointer) -> Int {
        resolveUTF8Offset(in: piece, localUTF16: localUTF16, bytes: bytes, end: true)
    }

    private func resolveUTF8Offset(
        in piece: PieceCopy,
        localUTF16: Int,
        bytes: UnsafeRawBufferPointer,
        end: Bool
    ) -> Int {
        if localUTF16 <= 0 {
            return 0
        }
        if localUTF16 >= piece.utf16Length {
            return piece.utf8Length
        }
        if !piece.sourceIsOriginal || originalCheckpoints.isEmpty {
            if end {
                return UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: localUTF16, in: bytes)
            }
            return UTF8DocumentScanner.utf8Offset(forUTF16Offset: localUTF16, in: bytes)
        }
        let targetUTF16 = piece.originalUTF16Start + localUTF16
        var startUTF8 = piece.utf8Offset
        var utf16 = piece.originalUTF16Start
        if let checkpoint = lastCheckpoint(utf16Offset: targetUTF16),
           checkpoint.utf8Offset >= piece.utf8Offset,
           checkpoint.utf16Offset <= targetUTF16 {
            startUTF8 = checkpoint.utf8Offset
            utf16 = checkpoint.utf16Offset
        }
        let limit = piece.utf8Offset + piece.utf8Length
        let extraBytes = UnsafeRawBufferPointer(
            start: bytes.baseAddress.map { $0 + (startUTF8 - piece.utf8Offset) },
            count: max(limit - startUTF8, 0)
        )
        let relative = targetUTF16 - utf16
        let extra = end
            ? UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: relative, in: extraBytes)
            : UTF8DocumentScanner.utf8Offset(forUTF16Offset: relative, in: extraBytes)
        return (startUTF8 + extra) - piece.utf8Offset
    }

    private func lastCheckpoint(utf16Offset: Int) -> UTF8DocumentScanner.Checkpoint? {
        guard !originalCheckpoints.isEmpty else {
            return nil
        }
        var low = 0
        var high = originalCheckpoints.count
        while low < high {
            let mid = (low + high) / 2
            if originalCheckpoints[mid].utf16Offset <= utf16Offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let index = low - 1
        guard index >= 0 else {
            return originalCheckpoints.first
        }
        return originalCheckpoints[index]
    }

    func withUTF8<T>(of piece: PieceCopy, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        if piece.sourceIsOriginal {
            guard let original, let base = original.baseAddress else {
                return try body(UnsafeRawBufferPointer(start: nil, count: 0))
            }
            return try body(UnsafeRawBufferPointer(start: base + piece.utf8Offset, count: piece.utf8Length))
        }
        return try addBuffer.withUnsafeBytes { raw in
            let start = raw.baseAddress.map { $0 + piece.utf8Offset }
            return try body(UnsafeRawBufferPointer(start: start, count: piece.utf8Length))
        }
    }
}

/// VS Code-style piece tree: read-only original UTF-8 mapping + append-only add buffer.
///
/// Pieces live in an order-statistics red-black tree keyed by UTF-16 length. Sequential
/// typing at one caret extends the last add-buffer piece without splitting.
final class PieceTree {
    enum Source: Sendable {
        case original
        case add
    }

    struct Piece {
        var source: Source
        var utf8Offset: Int
        var utf8Length: Int
        var utf16Length: Int
        /// UTF-16 offset of this piece's first unit in the original mapping. 0 for add-buffer pieces.
        var originalUTF16Start: Int
        var lineFeedCount: Int
        /// Checkpoints are local to an add-buffer piece. Original pieces use
        /// ``PieceTree.originalCheckpoints`` instead.
        var checkpoints: [UTF8DocumentScanner.Checkpoint]
    }

    static let prefetchByteCap = 256 * 1024

    private var original: FileMapping? {
        didSet {
            originalReadCursor = nil
        }
    }
    /// Where the last read from `original` started, in original-buffer coordinates. The mapping is
    /// immutable, so this stays valid across edits; it lets sequential reads (layout top to
    /// bottom, captures in document order) resume here instead of at a checkpoint up to 64KB
    /// back. Guarded, like the rest of the tree, by `StringView`'s lock.
    private var originalReadCursor: (utf8Offset: Int, utf16Offset: Int)?
    private var addBuffer = Data()
    private let tree: PieceNodeTree
    private var originalCheckpoints: [UTF8DocumentScanner.Checkpoint]
    private(set) var utf16Length = 0
    private var cachedNode: PieceNode?
    private var cachedPieceUTF16Start = 0
    /// Resume point for the last forward `.add`-buffer UTF-16→UTF-8 offset resolution — see
    /// ``addBufferUTF8Offset(in:localUTF16:bytes:)``.
    private var addBufferOffsetCursor: (pieceUTF8Offset: Int, localUTF16: Int, utf8Offset: Int)?
    private(set) var materializeCount = 0
    /// Bytes walked by checkpoint (re)computation for add-buffer pieces and by `split`'s offset
    /// resolution. Tests assert these stay bounded by the edit, not by the piece or file size.
    private(set) var checkpointScanByteCount = 0
    var addBufferByteCount: Int {
        addBuffer.count
    }

    var isEmpty: Bool {
        utf16Length == 0
    }

    var byteCount: ByteCount {
        ByteCount(utf16Length: utf16Length)
    }

    var pieceCount: Int {
        utf16Length == 0 ? 0 : tree.root.nodeTotalCount
    }

    var lastPrefetchByteCount: Int {
        original?.lastPrefetchByteCount ?? 0
    }

    var isFileMapped: Bool {
        original != nil
    }

    init() {
        original = nil
        originalCheckpoints = []
        let empty = Piece(
            source: .add,
            utf8Offset: 0,
            utf8Length: 0,
            utf16Length: 0,
            originalUTF16Start: 0,
            lineFeedCount: 0,
            checkpoints: []
        )
        tree = PieceNodeTree(minimumValue: 0, rootValue: 0, rootData: PieceNodeData(empty))
        tree.childrenUpdater = PieceChildrenUpdater()
    }

    /// In-memory document: all text lives in the add buffer (no file mapping).
    ///
    /// Seeds the add buffer from `string`'s UTF-8 in a single pass. Routing this through
    /// ``replaceText(in:with:)`` instead would copy the text four more times before any line
    /// indexing: a `[UInt8]` of the whole document, then a fresh `String` and a second `[UInt8]`
    /// for every 64 KiB chunk.
    convenience init(string: String) {
        self.init()
        guard !string.isEmpty else {
            return
        }
        var text = string
        text.withUTF8 { utf8 in
            seed(utf8: UnsafeRawBufferPointer(utf8))
        }
    }

    /// Appends `utf8` to the add buffer as one block, then covers it with bounded pieces.
    ///
    /// Piece sizes match what ``insert(_:atUTF16:)`` produces, so later edits split and extend
    /// exactly as they would have, and boundaries are placed the same way:
    ///
    /// - Never inside a scalar. Each piece's `utf16Length` comes from scanning its own bytes, so a
    ///   stranded continuation byte would be counted as a whole unit and the tree's offsets would
    ///   drift (a halved `😀` measures 4 units instead of 2).
    /// - Never inside a CRLF, which keeps per-piece `lineFeedCount` honest — each half would
    ///   otherwise count its own feed. Only the `lineFeedCount == 0` skip in
    ///   ``rangeOfNextNewLine(startingAt:)`` reads that, and over-counting merely disables the
    ///   skip, so this one is accuracy rather than correctness: ``lineMetrics()`` carries a pending
    ///   CR across buffers and is right either way.
    private func seed(utf8: UnsafeRawBufferPointer) {
        guard let base = utf8.baseAddress, !utf8.isEmpty else {
            return
        }
        let addBase = addBuffer.count
        addBuffer.append(base.assumingMemoryBound(to: UInt8.self), count: utf8.count)
        var offset = 0
        while offset < utf8.count {
            var end = min(offset + UTF8DocumentScanner.checkpointStride, utf8.count)
            while end < utf8.count, utf8[end] & 0xC0 == 0x80 {
                end += 1
            }
            if end < utf8.count, end > offset, utf8[end - 1] == 0x0D, utf8[end] == 0x0A {
                end += 1
            }
            let slice = UnsafeRawBufferPointer(rebasing: utf8[offset..<end])
            let scanned = UTF8DocumentScanner.scan(
                slice,
                onLine: nil,
                onProgress: nil,
                checkpointStride: Self.addCheckpointStride
            )
            let piece = Piece(
                source: .add,
                utf8Offset: addBase + offset,
                utf8Length: end - offset,
                utf16Length: scanned.utf16Length,
                originalUTF16Start: 0,
                lineFeedCount: scanned.lineFeedCount,
                checkpoints: scanned.checkpoints
            )
            if utf16Length == 0 {
                replaceRoot(with: piece)
            } else {
                _ = tree.insertNode(
                    value: piece.utf16Length,
                    data: PieceNodeData(piece),
                    after: tree.root.rightMost
                )
            }
            utf16Length += piece.utf16Length
            offset = end
        }
        invalidateCache()
    }

    /// One original piece covering `mapping` after an optional UTF-8 BOM.
    init(mapping: FileMapping, scan: UTF8DocumentScanner.Scan? = nil) {
        self.original = mapping
        let raw = mapping.bytes()
        let stripped = UTF8DocumentScanner.stripBOM(from: raw)
        let bomBytes = raw.count - stripped.count
        let resolved = scan ?? UTF8DocumentScanner.scan(stripped)
        originalCheckpoints = resolved.checkpoints.map { checkpoint in
            UTF8DocumentScanner.Checkpoint(
                utf8Offset: checkpoint.utf8Offset + bomBytes,
                utf16Offset: checkpoint.utf16Offset,
                lineCount: checkpoint.lineCount
            )
        }
        let empty = Piece(
            source: .add,
            utf8Offset: 0,
            utf8Length: 0,
            utf16Length: 0,
            originalUTF16Start: 0,
            lineFeedCount: 0,
            checkpoints: []
        )
        tree = PieceNodeTree(minimumValue: 0, rootValue: 0, rootData: PieceNodeData(empty))
        tree.childrenUpdater = PieceChildrenUpdater()
        if stripped.count > 0 {
            let piece = Piece(
                source: .original,
                utf8Offset: bomBytes,
                utf8Length: stripped.count,
                utf16Length: resolved.utf16Length,
                originalUTF16Start: 0,
                lineFeedCount: resolved.lineFeedCount,
                checkpoints: []
            )
            replaceRoot(with: piece)
        }
        utf16Length = resolved.utf16Length
    }

    /// Per-line UTF-16 lengths for the whole document, read from the pieces' UTF-8.
    ///
    /// Walks pieces in document order and threads ``UTF8DocumentScanner/LineScanState`` across the
    /// boundaries, so a CRLF or a multi-byte NEL/LS/PS delimiter straddling two pieces is still
    /// counted once. This never reads a UTF-16 unit, which is what makes it viable on a large
    /// document: ``LineManager/rebuild()``'s `rangeOfNextNewLine` walk costs one
    /// ``utf16Units(in:)`` allocation plus a checkpoint-relative byte walk *per UTF-16 unit*.
    ///
    /// Unlike the previous implementation this reflects edits — it reads the piece tree rather than
    /// rescanning the whole original mapping.
    func lineMetrics() -> [LineMetric] {
        var metrics: [LineMetric] = []
        metrics.reserveCapacity(tree.root.data.nodeTotalLineFeedCount + 1)
        var state = UTF8DocumentScanner.LineScanState()
        if utf16Length > 0 {
            var node = tree.root.leftMost
            let last = tree.root.rightMost
            while true {
                withUTF8(of: node.data.piece) { bytes in
                    UTF8DocumentScanner.scanLines(bytes, state: &state) { metrics.append($0) }
                }
                if node === last {
                    break
                }
                node = node.next
            }
        }
        UTF8DocumentScanner.finishLineScan(state: &state) { metrics.append($0) }
        return metrics
    }

    /// UTF-16 offsets of every U+0085, U+2028 and U+2029, read from the UTF-8 bytes. Pieces
    /// without a line break are skipped.
    func unicodeLineBreakOffsets() -> [Int] {
        var offsets: [Int] = []
        guard utf16Length > 0 else {
            return offsets
        }
        var node = tree.root.leftMost
        let last = tree.root.rightMost
        var pieceStart = 0
        while true {
            let piece = node.data.piece
            if piece.lineFeedCount > 0 {
                withUTF8(of: piece) { bytes in
                    UTF8DocumentScanner.appendUnicodeLineBreakOffsets(in: bytes, utf16Base: pieceStart, to: &offsets)
                }
            }
            pieceStart += piece.utf16Length
            if node === last {
                break
            }
            node = node.next
        }
        return offsets
    }

    func replaceText(in range: NSRange, with string: String) {
        let location = max(0, range.location)
        let length = max(0, min(range.length, max(0, utf16Length - location)))
        deleteUTF16(location: location, length: length)
        if !string.isEmpty {
            insert(string, atUTF16: location)
        }
    }

    func substring(in range: NSRange) -> String? {
        guard range.location >= 0, range.upperBound <= utf16Length else {
            return nil
        }
        if range.length == 0 {
            return ""
        }
        let units = utf16Units(in: range)
        return String(utf16CodeUnits: units, count: units.count)
    }

    func character(at location: Int) -> Character? {
        guard location >= 0, location < utf16Length else {
            return nil
        }
        if let scalar = Unicode.Scalar(utf16Unit(at: location)) {
            return Character(scalar)
        }
        return nil
    }

    func unichar(at location: Int) -> unichar? {
        guard location >= 0, location < utf16Length else {
            return nil
        }
        return utf16Unit(at: location)
    }

    func bytes(in range: ByteRange) -> StringViewBytesResult? {
        guard range.lowerBound.value >= 0, range.upperBound <= byteCount else {
            return nil
        }
        let utf16Range = NSRange(location: range.location.utf16Length, length: range.length.utf16Length)
        let units = utf16Units(in: utf16Range)
        let byteLength = units.count * 2
        let buffer = UnsafeMutablePointer<Int8>.allocate(capacity: max(byteLength, 1))
        if byteLength > 0 {
            units.withUnsafeBytes { raw in
                buffer.update(from: raw.bindMemory(to: Int8.self).baseAddress!, count: byteLength)
            }
        }
        return StringViewBytesResult(bytes: UnsafePointer(buffer), length: ByteCount(byteLength))
    }

    func rangeOfNextNewLine(startingAt location: Int) -> NSRange? {
        var index = max(0, location)
        var pendingCR = false
        while index < utf16Length {
            guard let node = nodeContaining(index) else {
                break
            }
            let piece = node.data.piece
            let pieceStart = cachedPieceUTF16Start
            if !pendingCR, piece.lineFeedCount == 0 {
                index = pieceStart + piece.utf16Length
                continue
            }
            let unit = utf16Unit(at: index)
            if pendingCR {
                if unit == 0x000A {
                    return NSRange(location: index - 1, length: 2)
                }
                return NSRange(location: index - 1, length: 1)
            }
            if unit == 0x000A || unit == 0x0085 || unit == 0x2028 || unit == 0x2029 {
                return NSRange(location: index, length: 1)
            }
            if unit == 0x000D {
                pendingCR = true
            }
            index += 1
        }
        if pendingCR {
            return NSRange(location: utf16Length - 1, length: 1)
        }
        return nil
    }

    func paragraphStart(before location: Int) -> Int {
        if location <= 0 {
            return 0
        }
        if let unit = unichar(at: location - 1), Self.isNewlineUTF16(unit) {
            return location
        }
        let searchLength = location - 1
        guard searchLength > 0 else {
            return 0
        }
        let found = rangeOfCharacter(
            from: .newlines,
            options: .backwards,
            range: NSRange(location: 0, length: searchLength)
        )
        if found.location == NSNotFound {
            return 0
        }
        return found.location + found.length
    }

    func rangeOfCharacter(from set: CharacterSet, options: NSString.CompareOptions, range: NSRange) -> NSRange {
        let location = max(0, range.location)
        let end = min(utf16Length, max(location, NSMaxRange(range)))
        guard location < end else {
            return NSRange(location: NSNotFound, length: 0)
        }
        let backwards = options.contains(.backwards)
        let window = 4_096
        if backwards {
            var cursor = end
            while cursor > location {
                let sliceStart = max(location, cursor - window)
                let sliceLength = cursor - sliceStart
                guard let text = substring(in: NSRange(location: sliceStart, length: sliceLength)) else {
                    break
                }
                let ns = text as NSString
                let found = ns.rangeOfCharacter(from: set, options: options, range: NSRange(location: 0, length: ns.length))
                if found.location != NSNotFound {
                    return NSRange(location: sliceStart + found.location, length: found.length)
                }
                cursor = sliceStart
            }
            return NSRange(location: NSNotFound, length: 0)
        }
        var cursor = location
        while cursor < end {
            let take = min(window, end - cursor)
            guard let text = substring(in: NSRange(location: cursor, length: take)) else {
                break
            }
            let ns = text as NSString
            let found = ns.rangeOfCharacter(from: set, options: options, range: NSRange(location: 0, length: ns.length))
            if found.location != NSNotFound {
                return NSRange(location: cursor + found.location, length: found.length)
            }
            cursor += take
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    private static func isNewlineUTF16(_ unit: unichar) -> Bool {
        unit == 0x000A || unit == 0x000D || unit == 0x0085 || unit == 0x2028 || unit == 0x2029
    }

    func rangeOfComposedCharacterSequence(at location: Int) -> NSRange {
        let capped = min(max(location, 0), max(utf16Length - 1, 0))
        guard utf16Length > 0 else {
            return NSRange(location: 0, length: 0)
        }
        var radius = 16
        while true {
            let windowStart = max(0, capped - radius)
            let windowEnd = min(utf16Length, capped + radius)
            let window = NSRange(location: windowStart, length: max(windowEnd - windowStart, 0))
            guard window.length > 0, let text = substring(in: window) else {
                return NSRange(location: capped, length: 1)
            }
            let local = capped - windowStart
            let composed = (text as NSString).customRangeOfComposedCharacterSequence(at: local)
            let hitsStart = composed.location == 0 && windowStart > 0
            let hitsEnd = NSMaxRange(composed) == window.length && windowEnd < utf16Length
            if (!hitsStart && !hitsEnd) || radius >= utf16Length {
                return NSRange(location: windowStart + composed.location, length: composed.length)
            }
            radius *= 2
        }
    }

    func prefetch(utf16Range: NSRange) {
        guard let original else {
            return
        }
        let location = max(0, utf16Range.location)
        let length = min(max(utf16Range.length, 0), max(0, utf16Length - location))
        guard length > 0 else {
            return
        }
        var remainingCap = Self.prefetchByteCap
        var cursor = location
        let end = location + length
        while cursor < end, remainingCap > 0, let node = nodeContaining(cursor) {
            let piece = node.data.piece
            let pieceStart = cachedPieceUTF16Start
            if piece.source == .original {
                let local = cursor - pieceStart
                let take = min(end - cursor, piece.utf16Length - local)
                let utf8Start = piece.utf8Offset + utf8Offset(in: piece, localUTF16: local)
                let utf8End = piece.utf8Offset + utf8EndOffset(in: piece, localUTF16: local + take)
                let count = min(max(utf8End - utf8Start, 0), remainingCap)
                if count > 0 {
                    original.prefetch(byteOffset: utf8Start, count: count)
                    remainingCap -= count
                }
                cursor += take
            } else {
                cursor = pieceStart + piece.utf16Length
            }
        }
    }

    func materializeNSString() -> NSMutableString {
        materializeCount += 1
        PieceTreeCopyStatistics.note()
        if utf16Length == 0 {
            return NSMutableString()
        }
        let units = utf16Units(in: NSRange(location: 0, length: utf16Length))
        return NSMutableString(string: String(utf16CodeUnits: units, count: units.count))
    }

    func contentSnapshot() -> PieceTreeContentSnapshot {
        var copies: [PieceTreeContentSnapshot.PieceCopy] = []
        copies.reserveCapacity(max(pieceCount, 1))
        if utf16Length > 0 {
            var node = tree.root.leftMost
            let last = tree.root.rightMost
            while true {
                let piece = node.data.piece
                copies.append(PieceTreeContentSnapshot.PieceCopy(
                    sourceIsOriginal: piece.source == .original,
                    utf8Offset: piece.utf8Offset,
                    utf8Length: piece.utf8Length,
                    utf16Length: piece.utf16Length,
                    originalUTF16Start: piece.originalUTF16Start
                ))
                if node === last {
                    break
                }
                node = node.next
            }
        }
        return PieceTreeContentSnapshot(
            original: original,
            addBuffer: addBuffer,
            pieces: copies,
            originalCheckpoints: originalCheckpoints,
            utf16Length: utf16Length,
            utf8Length: copies.reduce(0) { $0 + $1.utf8Length }
        )
    }

    /// Replace original+delta with a single original piece covering `mapping`.
    /// Caller guarantees `mapping` bytes equal the concatenation of the current pieces.
    func compact(mapping: FileMapping, footer: DocumentWriteFooter) {
        PenumbraSignposts.interval("PieceTree.compact") {
            original = mapping
            originalCheckpoints = footer.checkpoints
            addBuffer = Data()
            let piece = Piece(
                source: .original,
                utf8Offset: 0,
                utf8Length: footer.utf8Length,
                utf16Length: footer.utf16Length,
                originalUTF16Start: 0,
                lineFeedCount: footer.lineFeedCount,
                checkpoints: []
            )
            replaceRoot(with: piece)
            utf16Length = footer.utf16Length
        }
    }

    // MARK: - Edits

    private func insert(_ string: String, atUTF16 location: Int) {
        let utf8 = Array(string.utf8)
        guard !utf8.isEmpty else {
            return
        }
        if utf8.count > UTF8DocumentScanner.checkpointStride {
            var offset = 0
            var at = location
            while offset < utf8.count {
                var end = min(offset + UTF8DocumentScanner.checkpointStride, utf8.count)
                while end < utf8.count, utf8[end] & 0xC0 == 0x80 {
                    end += 1
                }
                if end < utf8.count, end > offset, utf8[end - 1] == 0x0D, utf8[end] == 0x0A {
                    end += 1
                }
                let chunk = String(decoding: utf8[offset..<end], as: UTF8.self)
                insertSmall(chunk, atUTF16: at)
                at += (chunk as NSString).length
                offset = end
            }
            return
        }
        insertSmall(string, atUTF16: location)
    }

    private func insertSmall(_ string: String, atUTF16 location: Int) {
        let utf8 = Array(string.utf8)
        let utf16 = (string as NSString).length
        guard !utf8.isEmpty else {
            return
        }
        let lineFeeds = utf8.withUnsafeBytes { UTF8DocumentScanner.lineFeedCount(in: $0) }
        if let extendNode = extendableAddNode(endingAtUTF16: location),
           extendNode.data.piece.utf8Length + utf8.count <= UTF8DocumentScanner.checkpointStride {
            addBuffer.append(contentsOf: utf8)
            extendNode.data.piece.utf8Length += utf8.count
            extendNode.data.piece.utf16Length += utf16
            extendNode.data.piece.lineFeedCount += lineFeeds
            extendNode.data.piece.checkpoints = extendedCheckpoints(
                for: extendNode.data.piece,
                previous: extendNode.data.piece.checkpoints
            )
            extendNode.value = extendNode.data.piece.utf16Length
            tree.updateAfterChangingChildren(of: extendNode)
            utf16Length += utf16
            return
        }
        let addOffset = addBuffer.count
        addBuffer.append(contentsOf: utf8)
        let newPiece = Piece(
            source: .add,
            utf8Offset: addOffset,
            utf8Length: utf8.count,
            utf16Length: utf16,
            originalUTF16Start: 0,
            lineFeedCount: lineFeeds,
            checkpoints: utf8.withUnsafeBytes {
                UTF8DocumentScanner.scan($0, onLine: nil, onProgress: nil, checkpointStride: Self.addCheckpointStride).checkpoints
            }
        )
        if utf16Length == 0 {
            replaceRoot(with: newPiece)
            utf16Length = utf16
            return
        }
        switch split(atUTF16: location) {
        case .end:
            _ = tree.insertNode(value: utf16, data: PieceNodeData(newPiece), after: tree.root.rightMost)
        case .node(let node):
            _ = tree.insertNode(value: utf16, data: PieceNodeData(newPiece), before: node)
        }
        utf16Length += utf16
        invalidateCache()
    }

    private func deleteUTF16(location: Int, length: Int) {
        guard length > 0, utf16Length > 0 else {
            return
        }
        let end = location + length
        _ = split(atUTF16: location)
        _ = split(atUTF16: end)
        var remaining = length
        while remaining > 0, utf16Length > 0 {
            guard let node = nodeContaining(location) else {
                break
            }
            let pieceLength = node.value
            guard pieceLength > 0, pieceLength <= remaining else {
                break
            }
            if tree.root.nodeTotalCount == 1 {
                replaceRoot(with: Piece(
                    source: .add,
                    utf8Offset: 0,
                    utf8Length: 0,
                    utf16Length: 0,
                    originalUTF16Start: 0,
                    lineFeedCount: 0,
                    checkpoints: []
                ))
                utf16Length = 0
                remaining = 0
                break
            }
            tree.remove(node)
            invalidateCache()
            utf16Length -= pieceLength
            remaining -= pieceLength
        }
    }

    private enum SplitPoint {
        case node(PieceNode)
        case end
    }

    /// Split so a piece boundary exists at `utf16Offset`. Returns the node that starts there, or `.end`.
    @discardableResult
    private func split(atUTF16 utf16Offset: Int) -> SplitPoint {
        if utf16Offset <= 0 {
            return .node(tree.root.leftMost)
        }
        if utf16Offset >= utf16Length {
            return .end
        }
        guard let node = nodeContaining(utf16Offset) else {
            return .end
        }
        let pieceStart = cachedPieceUTF16Start
        if utf16Offset == pieceStart {
            return .node(node)
        }
        let piece = node.data.piece
        let localUTF16 = utf16Offset - pieceStart
        // Resolve through the piece's checkpoints (or the original-file checkpoints) so only the
        // distance from the nearest checkpoint is walked, not the whole piece. A split inside a
        // surrogate pair moves to the end of the scalar, which is one more UTF-16 unit.
        let beginUTF8 = utf8Offset(in: piece, localUTF16: localUTF16)
        let endUTF8 = utf8EndOffset(in: piece, localUTF16: localUTF16)
        let splitsScalar = endUTF8 != beginUTF8
        let localUTF8 = splitsScalar ? endUTF8 : beginUTF8
        let actualLeftUTF16 = splitsScalar ? localUTF16 + 1 : localUTF16
        if actualLeftUTF16 <= 0 {
            return .node(node)
        }
        if actualLeftUTF16 >= piece.utf16Length {
            if node === tree.root.rightMost {
                return .end
            }
            return .node(node.next)
        }
        let leftFeeds = lineFeedCount(in: piece, utf8Length: localUTF8)
        var left = Piece(
            source: piece.source,
            utf8Offset: piece.utf8Offset,
            utf8Length: localUTF8,
            utf16Length: actualLeftUTF16,
            originalUTF16Start: piece.originalUTF16Start,
            lineFeedCount: leftFeeds,
            checkpoints: []
        )
        var right = Piece(
            source: piece.source,
            utf8Offset: piece.utf8Offset + localUTF8,
            utf8Length: piece.utf8Length - localUTF8,
            utf16Length: piece.utf16Length - actualLeftUTF16,
            originalUTF16Start: piece.source == .original
                ? piece.originalUTF16Start + actualLeftUTF16
                : 0,
            lineFeedCount: piece.lineFeedCount - leftFeeds,
            checkpoints: []
        )
        if piece.source == .add {
            left.checkpoints = checkpoints(for: left)
            right.checkpoints = checkpoints(for: right)
        }
        node.data.piece = left
        node.value = left.utf16Length
        tree.updateAfterChangingChildren(of: node)
        let rightNode = tree.insertNode(value: right.utf16Length, data: PieceNodeData(right), after: node)
        invalidateCache()
        return .node(rightNode)
    }

    private func extendableAddNode(endingAtUTF16 location: Int) -> PieceNode? {
        guard location > 0, location <= utf16Length else {
            return nil
        }
        guard let node = nodeContaining(location - 1) else {
            return nil
        }
        let piece = node.data.piece
        let pieceEnd = cachedPieceUTF16Start + piece.utf16Length
        guard pieceEnd == location,
              piece.source == .add,
              piece.utf8Offset + piece.utf8Length == addBuffer.count else {
            return nil
        }
        return node
    }

    private func replaceRoot(with piece: Piece) {
        tree.reset(rootValue: piece.utf16Length, rootData: PieceNodeData(piece))
        tree.childrenUpdater = PieceChildrenUpdater()
        tree.root.data.nodeTotalLineFeedCount = piece.lineFeedCount
        invalidateCache()
    }

    /// Checkpoints for an add piece that just grew at its tail. Checkpoints before the last one
    /// cannot change (each depends only on the bytes before it, and none is created at the very
    /// end of the data), so the scan resumes from the last checkpoint instead of byte 0.
    private func extendedCheckpoints(
        for piece: Piece,
        previous: [UTF8DocumentScanner.Checkpoint]
    ) -> [UTF8DocumentScanner.Checkpoint] {
        guard piece.source == .add, let last = previous.last,
              last.utf8Offset <= piece.utf8Length else {
            return checkpoints(for: piece)
        }
        let tail = withUTF8(of: piece) { bytes -> [UTF8DocumentScanner.Checkpoint] in
            let rest = UnsafeRawBufferPointer(
                start: bytes.baseAddress.map { $0 + last.utf8Offset },
                count: max(bytes.count - last.utf8Offset, 0)
            )
            checkpointScanByteCount += rest.count
            return UTF8DocumentScanner.scan(
                rest,
                onLine: nil,
                onProgress: nil,
                checkpointStride: Self.addCheckpointStride
            ).checkpoints
        }
        var result = previous
        // The sub-scan's first checkpoint is its own origin, which is `last`.
        for checkpoint in tail.dropFirst() {
            result.append(UTF8DocumentScanner.Checkpoint(
                utf8Offset: last.utf8Offset + checkpoint.utf8Offset,
                utf16Offset: last.utf16Offset + checkpoint.utf16Offset,
                lineCount: last.lineCount + checkpoint.lineCount
            ))
        }
        return result
    }

    private func checkpoints(for piece: Piece) -> [UTF8DocumentScanner.Checkpoint] {
        guard piece.source == .add else {
            return []
        }
        return withUTF8(of: piece) { bytes in
            checkpointScanByteCount += bytes.count
            return UTF8DocumentScanner.scan(
                bytes,
                onLine: nil,
                onProgress: nil,
                checkpointStride: Self.addCheckpointStride
            ).checkpoints
        }
    }

    private static let addCheckpointStride = 4 * 1024

    // MARK: - Reads

    @discardableResult
    private func nodeContaining(_ location: Int) -> PieceNode? {
        guard location >= 0, location < utf16Length else {
            return nil
        }
        if let cached = cachedNode {
            let start = cachedPieceUTF16Start
            if location >= start && location < start + cached.value {
                return cached
            }
        }
        guard let node = tree.node(containingLocation: location) else {
            return nil
        }
        cachedNode = node
        cachedPieceUTF16Start = node.location
        return node
    }

    private func utf16Unit(at location: Int) -> unichar {
        guard let node = nodeContaining(location) else {
            return 0
        }
        return utf16Unit(of: node.data.piece, localUTF16: location - cachedPieceUTF16Start) ?? 0
    }

    private func utf16Units(in range: NSRange) -> [unichar] {
        var result: [unichar] = []
        result.reserveCapacity(max(range.length, 0))
        var remaining = range.length
        var location = range.location
        while remaining > 0, let node = nodeContaining(location) {
            let pieceStart = cachedPieceUTF16Start
            let piece = node.data.piece
            let local = location - pieceStart
            let take = min(remaining, piece.utf16Length - local)
            appendUTF16Units(of: piece, localUTF16: local, take: take, into: &result)
            remaining -= take
            location += take
        }
        return result
    }

    private func appendUTF16Units(
        of piece: Piece,
        localUTF16: Int,
        take: Int,
        into result: inout [unichar]
    ) {
        guard take > 0 else {
            return
        }
        withUTF16Source(of: piece, localUTF16: localUTF16) { bytes, offset in
            UTF8DocumentScanner.appendUTF16Units(from: bytes, utf16Offset: offset, length: take, into: &result)
        }
    }

    /// The UTF-16 unit at `localUTF16` inside `piece`, decoded in place (nil when the bytes are not
    /// valid UTF-8). The range API above builds a `Data`, a `String` and an `Array` per call; this is
    /// what `LineManager.setLength`'s delimiter probes use, one or two reads per edit.
    private func utf16Unit(of piece: Piece, localUTF16: Int) -> unichar? {
        withUTF16Source(of: piece, localUTF16: localUTF16) { bytes, offset in
            UTF8DocumentScanner.utf16Unit(from: bytes, utf16Offset: offset)
        }
    }

    /// Hands `body` the smallest byte run that still contains the UTF-16 unit at `localUTF16`, and
    /// that unit's offset inside it: an add-buffer piece starts at its nearest checkpoint, an
    /// original piece at the nearest checkpoint or the last read's scalar.
    private func withUTF16Source<T>(
        of piece: Piece,
        localUTF16: Int,
        _ body: (UnsafeRawBufferPointer, Int) -> T
    ) -> T {
        withUTF8(of: piece) { bytes in
            if piece.source == .add {
                let checkpoint = lastCheckpoint(in: piece.checkpoints, utf16Offset: localUTF16)
                let startUTF8 = checkpoint?.utf8Offset ?? 0
                let baseUTF16 = checkpoint?.utf16Offset ?? 0
                let remaining = UnsafeRawBufferPointer(
                    start: bytes.baseAddress.map { $0 + startUTF8 },
                    count: max(bytes.count - startUTF8, 0)
                )
                return body(remaining, localUTF16 - baseUTF16)
            }
            if originalCheckpoints.isEmpty {
                return body(bytes, localUTF16)
            }
            let targetUTF16 = piece.originalUTF16Start + localUTF16
            var startUTF8 = piece.utf8Offset
            var baseUTF16 = piece.originalUTF16Start
            if let checkpoint = lastCheckpoint(utf16Offset: targetUTF16),
               checkpoint.utf8Offset >= piece.utf8Offset,
               checkpoint.utf16Offset <= targetUTF16 {
                startUTF8 = checkpoint.utf8Offset
                baseUTF16 = checkpoint.utf16Offset
            }
            let limit = piece.utf8Offset + piece.utf8Length
            if let cursor = originalReadCursor,
               cursor.utf16Offset <= targetUTF16,
               cursor.utf16Offset > baseUTF16,
               cursor.utf8Offset >= startUTF8,
               cursor.utf8Offset <= limit {
                startUTF8 = cursor.utf8Offset
                baseUTF16 = cursor.utf16Offset
            }
            let extraBytes = UnsafeRawBufferPointer(
                start: bytes.baseAddress.map { $0 + (startUTF8 - piece.utf8Offset) },
                count: max(limit - startUTF8, 0)
            )
            // Resolve the start scalar here so the cursor can remember it.
            let position = UTF8DocumentScanner.utf8Position(forUTF16Offset: targetUTF16 - baseUTF16, in: extraBytes)
            let scalarUTF8 = startUTF8 + position.utf8Offset
            originalReadCursor = (scalarUTF8, targetUTF16 - position.skip)
            let scalarBytes = UnsafeRawBufferPointer(rebasing: extraBytes[position.utf8Offset...])
            return body(scalarBytes, position.skip)
        }
    }

    private func utf8Offset(in piece: Piece, localUTF16: Int) -> Int {
        resolveUTF8Offset(in: piece, localUTF16: localUTF16, end: false)
    }

    private func utf8EndOffset(in piece: Piece, localUTF16: Int) -> Int {
        resolveUTF8Offset(in: piece, localUTF16: localUTF16, end: true)
    }

    private func resolveUTF8Offset(in piece: Piece, localUTF16: Int, end: Bool) -> Int {
        if localUTF16 <= 0 {
            return 0
        }
        if localUTF16 >= piece.utf16Length {
            return piece.utf8Length
        }
        if piece.source == .add {
            return withUTF8(of: piece) { bytes in
                utf8Offset(
                    forUTF16Offset: localUTF16,
                    in: bytes,
                    checkpoints: piece.checkpoints,
                    end: end
                )
            }
        }
        if originalCheckpoints.isEmpty {
            return withUTF8(of: piece) { bytes in
                if end {
                    return addBufferUTF8EndOffset(in: piece, localUTF16: localUTF16, bytes: bytes)
                }
                return addBufferUTF8Offset(in: piece, localUTF16: localUTF16, bytes: bytes)
            }
        }
        guard let original, let base = original.baseAddress else {
            return 0
        }
        let targetUTF16 = piece.originalUTF16Start + localUTF16
        var startUTF8 = piece.utf8Offset
        var utf16 = piece.originalUTF16Start
        if let checkpoint = lastCheckpoint(utf16Offset: targetUTF16),
           checkpoint.utf8Offset >= piece.utf8Offset,
           checkpoint.utf16Offset <= targetUTF16 {
            startUTF8 = checkpoint.utf8Offset
            utf16 = checkpoint.utf16Offset
        }
        let limit = piece.utf8Offset + piece.utf8Length
        let bytes = UnsafeRawBufferPointer(start: base + startUTF8, count: max(limit - startUTF8, 0))
        let relative = targetUTF16 - utf16
        let extra = end
            ? UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: relative, in: bytes)
            : UTF8DocumentScanner.utf8Offset(forUTF16Offset: relative, in: bytes)
        checkpointScanByteCount += extra
        return (startUTF8 + extra) - piece.utf8Offset
    }

    private func utf8Offset(
        forUTF16Offset utf16Offset: Int,
        in bytes: UnsafeRawBufferPointer,
        checkpoints: [UTF8DocumentScanner.Checkpoint],
        end: Bool
    ) -> Int {
        let checkpoint = lastCheckpoint(in: checkpoints, utf16Offset: utf16Offset)
        let startUTF8 = checkpoint?.utf8Offset ?? 0
        let baseUTF16 = checkpoint?.utf16Offset ?? 0
        let remaining = UnsafeRawBufferPointer(
            start: bytes.baseAddress.map { $0 + startUTF8 },
            count: max(bytes.count - startUTF8, 0)
        )
        let offset = end
            ? UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: utf16Offset - baseUTF16, in: remaining)
            : UTF8DocumentScanner.utf8Offset(forUTF16Offset: utf16Offset - baseUTF16, in: remaining)
        return startUTF8 + offset
    }

    private func addBufferUTF8Offset(in piece: Piece, localUTF16: Int, bytes: UnsafeRawBufferPointer) -> Int {
        addBufferUTF8Offset(in: piece, localUTF16: localUTF16, bytes: bytes, end: false)
    }

    private func addBufferUTF8EndOffset(in piece: Piece, localUTF16: Int, bytes: UnsafeRawBufferPointer) -> Int {
        addBufferUTF8Offset(in: piece, localUTF16: localUTF16, bytes: bytes, end: true)
    }

    private func addBufferUTF8Offset(
        in piece: Piece,
        localUTF16: Int,
        bytes: UnsafeRawBufferPointer,
        end: Bool
    ) -> Int {
        if let cursor = addBufferOffsetCursor,
           cursor.pieceUTF8Offset == piece.utf8Offset,
           cursor.localUTF16 <= localUTF16,
           cursor.utf8Offset <= bytes.count {
            let resumeBytes = UnsafeRawBufferPointer(rebasing: bytes[cursor.utf8Offset...])
            let extra = end
                ? UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: localUTF16 - cursor.localUTF16, in: resumeBytes)
                : UTF8DocumentScanner.utf8Offset(forUTF16Offset: localUTF16 - cursor.localUTF16, in: resumeBytes)
            let result = cursor.utf8Offset + extra
            if !end {
                addBufferOffsetCursor = (piece.utf8Offset, localUTF16, result)
            }
            return result
        }
        let result = end
            ? UTF8DocumentScanner.utf8EndOffset(forUTF16Offset: localUTF16, in: bytes)
            : UTF8DocumentScanner.utf8Offset(forUTF16Offset: localUTF16, in: bytes)
        if piece.source == .add, !end {
            addBufferOffsetCursor = (piece.utf8Offset, localUTF16, result)
        }
        return result
    }

    private func lineFeedCount(in piece: Piece, utf8Length: Int) -> Int {
        if utf8Length <= 0 {
            return 0
        }
        if utf8Length >= piece.utf8Length {
            return piece.lineFeedCount
        }
        if piece.source == .original, !originalCheckpoints.isEmpty {
            return originalLineFeedCount(utf8Start: piece.utf8Offset, utf8Length: utf8Length)
        }
        return withUTF8(of: piece) { bytes in
            let slice = UnsafeRawBufferPointer(start: bytes.baseAddress, count: min(utf8Length, bytes.count))
            return UTF8DocumentScanner.lineFeedCount(in: slice)
        }
    }

    private func originalLineFeedCount(utf8Start: Int, utf8Length: Int) -> Int {
        let utf8End = utf8Start + utf8Length
        let startCheckpoint = lastCheckpoint(utf8Offset: utf8Start)
        let endCheckpoint = lastCheckpoint(utf8Offset: utf8End)
        let startBase = startCheckpoint?.utf8Offset ?? 0
        let endBase = endCheckpoint?.utf8Offset ?? 0
        let startLines = startCheckpoint?.lineCount ?? 0
        let endLines = endCheckpoint?.lineCount ?? 0
        let beforeStart = scanLineFeeds(utf8Start: startBase, utf8End: utf8Start)
        let beforeEnd = scanLineFeeds(utf8Start: endBase, utf8End: utf8End)
        return max(0, (endLines - startLines) - beforeStart + beforeEnd)
    }

    private func scanLineFeeds(utf8Start: Int, utf8End: Int) -> Int {
        guard utf8End > utf8Start, let original, let base = original.baseAddress else {
            return 0
        }
        let bytes = UnsafeRawBufferPointer(start: base + utf8Start, count: utf8End - utf8Start)
        return UTF8DocumentScanner.lineFeedCount(in: bytes)
    }

    private func lastCheckpoint(utf16Offset: Int) -> UTF8DocumentScanner.Checkpoint? {
        lastCheckpoint(where: { $0.utf16Offset <= utf16Offset })
    }

    private func lastCheckpoint(
        in checkpoints: [UTF8DocumentScanner.Checkpoint],
        utf16Offset: Int
    ) -> UTF8DocumentScanner.Checkpoint? {
        guard !checkpoints.isEmpty else {
            return nil
        }
        var low = 0
        var high = checkpoints.count
        while low < high {
            let mid = (low + high) / 2
            if checkpoints[mid].utf16Offset <= utf16Offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let index = low - 1
        return index >= 0 ? checkpoints[index] : checkpoints[0]
    }

    private func lastCheckpoint(utf8Offset: Int) -> UTF8DocumentScanner.Checkpoint? {
        lastCheckpoint(where: { $0.utf8Offset <= utf8Offset })
    }

    private func lastCheckpoint(where predicate: (UTF8DocumentScanner.Checkpoint) -> Bool) -> UTF8DocumentScanner.Checkpoint? {
        guard !originalCheckpoints.isEmpty else {
            return nil
        }
        var low = 0
        var high = originalCheckpoints.count
        while low < high {
            let mid = (low + high) / 2
            if predicate(originalCheckpoints[mid]) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let index = low - 1
        guard index >= 0 else {
            return originalCheckpoints.first
        }
        return originalCheckpoints[index]
    }

    func withUTF8<T>(of piece: Piece, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        switch piece.source {
        case .original:
            guard let original, let base = original.baseAddress else {
                return try body(UnsafeRawBufferPointer(start: nil, count: 0))
            }
            return try body(UnsafeRawBufferPointer(start: base + piece.utf8Offset, count: piece.utf8Length))
        case .add:
            return try addBuffer.withUnsafeBytes { raw in
                let start = raw.baseAddress.map { $0 + piece.utf8Offset }
                return try body(UnsafeRawBufferPointer(start: start, count: piece.utf8Length))
            }
        }
    }

    private func invalidateCache() {
        cachedNode = nil
        cachedPieceUTF16Start = 0
        addBufferOffsetCursor = nil
    }
}

/// Lets a benchmark see who made a whole-buffer copy. Nothing observes it otherwise.
@_spi(Benchmarks) public enum PieceTreeCopyStatistics {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var observer: (@Sendable () -> Void)?

    public static func setObserver(_ observer: (@Sendable () -> Void)?) {
        lock.withLock { self.observer = observer }
    }

    static func note() {
        lock.withLock { observer }?()
    }
}
