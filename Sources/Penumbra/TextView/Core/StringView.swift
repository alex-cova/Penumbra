import Foundation

final class StringViewBytesResult {
    // The bytes are not deallocated by this type.
    let bytes: UnsafePointer<Int8>
    let length: ByteCount

    init(bytes: UnsafePointer<Int8>, length: ByteCount) {
        self.bytes = bytes
        self.length = length
    }
}

/// Document text facade. Small / untitled buffers stay a contiguous `NSMutableString`.
/// Large untitled buffers and ``TextViewState/load`` use a ``PieceTree`` (mmap original +
/// append-only add buffer for files; add-buffer-only for untitled).
final class StringView {
    static let pieceTreeUntitledThreshold = 256 * 1024

    private enum Storage {
        case contiguous(NSMutableString)
        case pieceTree(PieceTree)
    }

    private var storage: Storage
    private let lock = NSRecursiveLock()

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Bumped on storage mutation so a save can detect concurrent edits. Each `StringView` starts in its
    /// own range of 2^32 values (see `nextGenerationBase`), so a token saved from one document never equals
    /// a generation of another, for example across `setState`.
    private(set) var contentGeneration: UInt64 = StringView.nextGenerationBase()

    private static let generationBaseLock = NSLock()
    private nonisolated(unsafe) static var generationBaseCounter: UInt64 = 0

    private static func nextGenerationBase() -> UInt64 {
        generationBaseLock.lock()
        defer { generationBaseLock.unlock() }
        generationBaseCounter &+= 1
        return generationBaseCounter << 32
    }

    /// UTF-16 offsets of U+FFFD created by a mutation, not typed and not loaded from the file.
    /// A repair that turns a split surrogate into U+FFFD lands here; deleting those units drops them.
    private var editorIntroducedReplacementOffsets: [Int] = []

    /// The text as a string for ``TextView/materializedText(priority:)``, built for `generation`.
    /// Read and written on the main actor only; it lives and dies with this text.
    var sharedMaterialization: (generation: UInt64, task: Task<String, Never>)?

    /// ``contentGeneration`` read under the lock, for a caller off the main thread (the language
    /// mode's background parse compares it with the generation its tree was last edited for).
    var contentGenerationSnapshot: UInt64 {
        withLock { contentGeneration }
    }

    /// UTF-16 length. Prefer this over ``string``.length so file-backed documents do not materialize.
    var length: Int {
        withLock {
            switch storage {
            case .contiguous(let string):
                return string.length
            case .pieceTree(let tree):
                return tree.utf16Length
            }
        }
    }

    var byteCount: ByteCount {
        ByteCount(utf16Length: length)
    }

    /// True only when the piece tree still holds a file mapping. Untitled piece trees are not file-backed.
    var isFileBacked: Bool {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.isFileMapped
            }
            return false
        }
    }

    var usesPieceTree: Bool {
        withLock {
            if case .pieceTree = storage {
                return true
            }
            return false
        }
    }

    /// Full-document `NSString`. Bridging a file-backed buffer allocates UTF-16 of the entire file.
    var string: NSString {
        get {
            withLock {
                switch storage {
                case .contiguous(let string):
                    return string
                case .pieceTree(let tree):
                    return tree.materializeNSString()
                }
            }
        }
        set {
            withLock {
                storage = Self.makeStorage(for: newValue)
                editorIntroducedReplacementOffsets.removeAll()
                contentGeneration &+= 1
            }
        }
    }

    init(string: NSMutableString = NSMutableString()) {
        self.storage = Self.makeStorage(for: string)
    }

    init(string: String) {
        self.storage = Self.makeStorage(for: string)
    }

    init(pieceTree: PieceTree) {
        self.storage = .pieceTree(pieceTree)
    }

    private static func makeStorage(for string: NSString) -> Storage {
        if string.length >= pieceTreeUntitledThreshold {
            return .pieceTree(PieceTree(string: string as String))
        }
        if let mutable = string as? NSMutableString {
            return .contiguous(mutable)
        }
        return .contiguous(NSMutableString(string: string))
    }

    /// Storage for a Swift `String`, skipping the `NSMutableString` round trip a large document
    /// does not need: the piece tree reads the string's UTF-8 directly.
    ///
    /// The threshold is still measured in UTF-16 units so which documents become piece trees does
    /// not change. `utf16.count` walks the string but allocates nothing, unlike the
    /// `NSMutableString` copy it replaces.
    private static func makeStorage(for string: String) -> Storage {
        if string.utf16.count >= pieceTreeUntitledThreshold {
            return .pieceTree(PieceTree(string: string))
        }
        return .contiguous(NSMutableString(string: string))
    }

    func substring(in range: NSRange) -> String? {
        withLock {
            switch storage {
            case .contiguous(let string):
                guard range.location >= 0, range.upperBound <= string.length else {
                    return nil
                }
                if range.length == 0 {
                    return ""
                }
                return string.substring(with: range)
            case .pieceTree(let tree):
                return tree.substring(in: range)
            }
        }
    }

    func character(at location: Int) -> Character? {
        withLock {
            switch storage {
            case .contiguous(let string):
                if location >= 0 && location < string.length, let scalar = Unicode.Scalar(string.character(at: location)) {
                    return Character(scalar)
                }
                return nil
            case .pieceTree(let tree):
                return tree.character(at: location)
            }
        }
    }

    func replaceText(in range: NSRange, with string: String) {
        PenumbraSignposts.interval("StringView.replaceText") {
            withLock {
                let documentLength = lengthLocked()
                let tracksBoundary = documentLength >= 0
                    && range.location >= 0
                    && range.length >= 0
                    && range.location <= documentLength
                    && range.length <= documentLength - range.location
                let boundaryBefore = tracksBoundary
                    ? boundaryUnitsLocked(location: range.location, end: range.location + range.length, length: documentLength)
                    : nil
                switch storage {
                case .contiguous(let mutable):
                    mutable.replaceCharacters(in: range, with: string)
                case .pieceTree(let tree):
                    tree.replaceText(in: range, with: string)
                }
                // Contiguous storage is the one that keeps a split surrogate in the buffer.
                // The piece tree moves a split to the end of the scalar, so it does not record one.
                if tracksBoundary, let boundaryBefore, case .contiguous = storage {
                    noteEditorIntroducedReplacementCharacters(
                        location: range.location,
                        deletedLength: range.length,
                        inserted: string as NSString,
                        previousLength: documentLength,
                        boundaryBefore: boundaryBefore
                    )
                }
                contentGeneration &+= 1
            }
        }
    }

    /// Lone surrogates in a contiguous buffer, plus U+FFFD this editor created.
    /// A file-backed piece tree is scalar-aligned and is not scanned.
    func documentTextIntegrity() -> DocumentTextIntegrity {
        withLock {
            let unpaired: Bool
            switch storage {
            case .contiguous(let string):
                unpaired = Self.containsUnpairedSurrogate(in: string)
            case .pieceTree:
                unpaired = false
            }
            return DocumentTextIntegrity(
                containsUnpairedSurrogate: unpaired,
                editorIntroducedReplacementCharacters: editorIntroducedReplacementOffsets.count
            )
        }
    }

    func bytes(in range: ByteRange) -> StringViewBytesResult? {
        withLock {
            switch storage {
            case .contiguous:
                guard range.lowerBound.value >= 0 && range.upperBound <= byteCount else {
                    return nil
                }
                let stringRange = NSRange(range)
                var usedLength = 0
                if let buffer = string.getBytes(in: stringRange, encoding: String.preferredUTF16Encoding, usedLength: &usedLength) {
                    return StringViewBytesResult(bytes: buffer, length: ByteCount(usedLength))
                }
                return nil
            case .pieceTree(let tree):
                return tree.bytes(in: range)
            }
        }
    }

    /// Per-line UTF-16 lengths for the whole document, or `nil` when the caller should fall back to
    /// walking newlines itself.
    ///
    /// Only piece-tree storage answers this. A contiguous `NSMutableString` is already served well
    /// by `NSString.getLineStart` (``NewLineFinder``), which is a single bounded call per line; a
    /// piece tree is not, because each UTF-16 unit read costs an allocation plus a byte walk from
    /// the nearest checkpoint.
    func lineMetrics() -> [LineMetric]? {
        withLock {
            switch storage {
            case .contiguous:
                return nil
            case .pieceTree(let tree):
                return tree.lineMetrics()
            }
        }
    }

    /// UTF-16 offsets of every U+0085, U+2028 and U+2029, in order.
    func unicodeLineBreakOffsets() -> [Int] {
        withLock {
            switch storage {
            case .contiguous(let string):
                return Self.unicodeLineBreakOffsets(in: string)
            case .pieceTree(let tree):
                return tree.unicodeLineBreakOffsets()
            }
        }
    }

    static let unicodeLineBreaks = CharacterSet(charactersIn: "\u{85}\u{2028}\u{2029}")

    static func unicodeLineBreakOffsets(in string: NSString) -> [Int] {
        var offsets: [Int] = []
        var searchRange = NSRange(location: 0, length: string.length)
        while searchRange.length > 0 {
            let found = string.rangeOfCharacter(from: unicodeLineBreaks, options: .literal, range: searchRange)
            guard found.location != NSNotFound else {
                break
            }
            offsets.append(found.location)
            searchRange = NSRange(location: found.upperBound, length: string.length - found.upperBound)
        }
        return offsets
    }

    func rangeOfNextNewLine(startingAt location: Int) -> NSRange? {
        withLock {
            switch storage {
            case .contiguous(let string):
                return NewLineFinder.rangeOfNextNewLine(in: string, startingAt: location)
            case .pieceTree(let tree):
                return tree.rangeOfNextNewLine(startingAt: location)
            }
        }
    }

    func paragraphStart(before location: Int) -> Int {
        withLock {
            switch storage {
            case .contiguous(let string):
                return NewLineFinder.startOfParagraph(before: location, in: string)
            case .pieceTree(let tree):
                return tree.paragraphStart(before: location)
            }
        }
    }

    func rangeOfCharacter(from set: CharacterSet, options: NSString.CompareOptions = [], range: NSRange) -> NSRange {
        withLock {
            switch storage {
            case .contiguous(let string):
                return string.rangeOfCharacter(from: set, options: options, range: range)
            case .pieceTree(let tree):
                return tree.rangeOfCharacter(from: set, options: options, range: range)
            }
        }
    }

    // Every read below takes the lock too: piece-tree reads update its lookup caches
    // (`cachedNode`, read cursors), and a background parse reads through `bytes(in:)` at the same
    // time. An unlocked read here raced that and freed a node mid-lookup (EXC_BAD_ACCESS in
    // `PieceTree.nodeContaining`, found with PerfHarness `enter-session` under TSan).

    func rangeOfComposedCharacterSequence(at location: Int) -> NSRange {
        withLock {
            switch storage {
            case .contiguous(let string):
                return string.customRangeOfComposedCharacterSequence(at: location)
            case .pieceTree(let tree):
                return tree.rangeOfComposedCharacterSequence(at: location)
            }
        }
    }

    func rangeOfComposedCharacterSequences(for range: NSRange) -> NSRange {
        withLock {
            switch storage {
            case .contiguous(let string):
                return string.customRangeOfComposedCharacterSequences(for: range)
            case .pieceTree:
                guard range.length > 0 else {
                    return rangeOfComposedCharacterSequence(at: range.location)
                }
                let start = rangeOfComposedCharacterSequence(at: range.location)
                let last = max(range.location, range.upperBound - 1)
                let end = rangeOfComposedCharacterSequence(at: last)
                let location = min(start.location, end.location)
                return NSRange(location: location, length: NSMaxRange(end) - location)
            }
        }
    }

    /// Copies `range` under the lock, then enumerates the copy with the lock released, so a
    /// long scan (bracket matching) doesn't hold up a background parse. Ranges passed to `block`
    /// are in document coordinates.
    func enumerateSubstrings(
        in range: NSRange,
        options: NSString.EnumerationOptions,
        using block: @escaping (String?, NSRange, NSRange, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
        guard range.length > 0 else {
            return
        }
        let copied: NSString? = withLock {
            switch storage {
            case .contiguous(let string):
                return string.substring(with: range) as NSString
            case .pieceTree(let tree):
                return tree.substring(in: range).map { $0 as NSString }
            }
        }
        guard let copied else {
            return
        }
        copied.enumerateSubstrings(in: NSRange(location: 0, length: copied.length), options: options) { substring, substringRange, enclosingRange, stop in
            let shifted = NSRange(location: range.location + substringRange.location, length: substringRange.length)
            let shiftedEnclosing = NSRange(location: range.location + enclosingRange.location, length: enclosingRange.length)
            block(substring, shifted, shiftedEnclosing, stop)
        }
    }

    func prefetch(utf16Range: NSRange) {
        withLock {
            if case .pieceTree(let tree) = storage {
                tree.prefetch(utf16Range: utf16Range)
            }
        }
    }

    func contentSnapshot() -> PieceTreeContentSnapshot? {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.contentSnapshot()
            }
            return nil
        }
    }

    func compactPieceTree(mapping: FileMapping, footer: DocumentWriteFooter) {
        withLock {
            if case .pieceTree(let tree) = storage {
                tree.compact(mapping: mapping, footer: footer)
            }
        }
    }

    var materializeCount: Int {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.materializeCount
            }
            return 0
        }
    }

    /// Bytes walked by piece checkpoint recomputation and `split` (see `PieceTree`); 0 for
    /// contiguous storage. Tests assert it stays bounded by the edit.
    var checkpointScanByteCount: Int {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.checkpointScanByteCount
            }
            return 0
        }
    }

    var pieceCount: Int {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.pieceCount
            }
            return 1
        }
    }

    var addBufferByteCount: Int {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.addBufferByteCount
            }
            return 0
        }
    }

    var lastPrefetchByteCount: Int {
        withLock {
            if case .pieceTree(let tree) = storage {
                return tree.lastPrefetchByteCount
            }
            return 0
        }
    }

    private func lengthLocked() -> Int {
        switch storage {
        case .contiguous(let string):
            return string.length
        case .pieceTree(let tree):
            return tree.utf16Length
        }
    }

    private func unitLocked(_ location: Int) -> unichar? {
        guard case .contiguous(let string) = storage, location >= 0, location < string.length else {
            return nil
        }
        return string.character(at: location)
    }

    private struct BoundaryUnits {
        var left: unichar?
        var right: unichar?
    }

    private func boundaryUnitsLocked(location: Int, end: Int, length: Int) -> BoundaryUnits {
        BoundaryUnits(
            left: location > 0 ? unitLocked(location - 1) : nil,
            right: end < length ? unitLocked(end) : nil
        )
    }

    /// Records U+FFFD that the storage created at the edges of `range`. The replacement's own
    /// U+FFFD, and any that were already in the buffer, are left out so a typed or loaded
    /// replacement character can still be saved.
    private func noteEditorIntroducedReplacementCharacters(
        location: Int,
        deletedLength: Int,
        inserted: NSString,
        previousLength: Int,
        boundaryBefore: BoundaryUnits
    ) {
        let end = location + deletedLength
        let insertedLength = inserted.length
        let delta = insertedLength - deletedLength
        let newLength = previousLength + delta
        editorIntroducedReplacementOffsets = editorIntroducedReplacementOffsets.compactMap { offset in
            let mapped: Int
            if offset >= location && offset < end {
                return nil
            } else if offset >= end {
                mapped = offset + delta
            } else {
                mapped = offset
            }
            guard mapped >= 0, mapped < newLength, unitLocked(mapped) == 0xFFFD else {
                return nil
            }
            return mapped
        }
        func record(_ index: Int) {
            guard index >= 0, index < newLength, unitLocked(index) == 0xFFFD else {
                return
            }
            guard !editorIntroducedReplacementOffsets.contains(index) else {
                return
            }
            editorIntroducedReplacementOffsets.append(index)
        }
        if unitLocked(location - 1) == 0xFFFD && boundaryBefore.left != 0xFFFD {
            record(location - 1)
        }
        let rightIndex = location + insertedLength
        if unitLocked(rightIndex) == 0xFFFD && boundaryBefore.right != 0xFFFD {
            record(rightIndex)
        }
        if insertedLength > 0 {
            if unitLocked(location) == 0xFFFD && inserted.character(at: 0) != 0xFFFD {
                record(location)
            }
            let last = location + insertedLength - 1
            if unitLocked(last) == 0xFFFD && inserted.character(at: insertedLength - 1) != 0xFFFD {
                record(last)
            }
        }
    }

    /// True when `string` holds a UTF-16 unit that is not part of a surrogate pair.
    /// Bridging that string to `String` would replace the unit with U+FFFD.
    private static func containsUnpairedSurrogate(in string: NSString) -> Bool {
        let count = string.length
        var index = 0
        while index < count {
            let unit = string.character(at: index)
            if unit >= 0xD800 && unit <= 0xDBFF {
                let next = index + 1
                if next >= count {
                    return true
                }
                let low = string.character(at: next)
                if low < 0xDC00 || low > 0xDFFF {
                    return true
                }
                index += 2
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                return true
            } else {
                index += 1
            }
        }
        return false
    }

    func unichar(at location: Int) -> unichar? {
        withLock {
            switch storage {
            case .contiguous(let string):
                guard location >= 0, location < string.length else {
                    return nil
                }
                return string.character(at: location)
            case .pieceTree(let tree):
                return tree.unichar(at: location)
            }
        }
    }
}
