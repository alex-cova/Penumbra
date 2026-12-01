import CoreGraphics
import Foundation

struct LineMetric: Equatable {
    var totalLength: Int
    var delimiterLength: Int
}

/// Stable identity for a line within a document's lifetime.
///
/// This is a plain `UInt32` counter minted by ``PackedLineIndex`` (it used to be a `UUID`). The
/// counter is monotonic for the life of a `PackedLineIndex` and is **not** reset by
/// `LineManager.rebuild()`, so an id issued before a rebuild can never collide with one issued
/// after. Code that caches per-line data keyed by this id across a wholesale line rebuild
/// (`TextView.text =`, `setState`) must still drop those caches explicitly — see the `string`
/// setter in `TextInputView` and `ContentSizeService.reset()`.
struct DocumentLineNodeID: Hashable {
    let value: UInt32
    var rawValue: String {
        String(value)
    }
}

extension DocumentLineNodeID: CustomDebugStringConvertible {
    var debugDescription: String {
        rawValue
    }
}

/// Per-line handle into ``PackedLineIndex``. Identity is a stable ``DocumentLineNodeID``; `row` is
/// refreshed when lines are inserted or removed above it.
final class DocumentLineNode: Hashable {
    let id: DocumentLineNodeID
    unowned let lineManager: LineManager
    let data: DocumentLineNodeData

    /// The line's current row. Edits do not renumber handles (that cost every live handle for every
    /// inserted or removed line, so pasting N lines paid N x handles); the row is resolved from the
    /// line's id the first time it is read after an edit and cached until the next one. A line that
    /// has been removed keeps the last row it had. Read through a weak reference so a handle that
    /// outlives its manager still answers.
    var row: Int {
        get {
            guard let source = rowSource else { return storedRow }
            if storedRowVersion != source.rowVersion {
                if let current = source.resolvedRow(of: id) { storedRow = current }
                storedRowVersion = source.rowVersion
            }
            return storedRow
        }
        set {
            storedRow = newValue
            storedRowVersion = rowSource?.rowVersion ?? 0
        }
    }
    private var storedRow: Int
    private var storedRowVersion: Int
    private weak var rowSource: LineManager?

    var location: Int {
        lineManager.location(ofRow: row)
    }

    var index: Int {
        row
    }

    var yPosition: CGFloat {
        lineManager.yPosition(ofRow: row)
    }

    var value: Int {
        data.totalLength
    }

    var next: DocumentLineNode {
        lineManager.line(atRow: min(row + 1, lineManager.lineCount - 1))
    }

    var previous: DocumentLineNode {
        lineManager.line(atRow: max(row - 1, 0))
    }

    var range: ClosedRange<Int> {
        let start = location
        return start ... start + data.totalLength
    }

    init(id: DocumentLineNodeID, row: Int, lineManager: LineManager, data: DocumentLineNodeData) {
        self.id = id
        self.storedRow = row
        self.storedRowVersion = lineManager.rowVersion
        self.rowSource = lineManager
        self.lineManager = lineManager
        self.data = data
        data.node = self
    }

    static func == (lhs: DocumentLineNode, rhs: DocumentLineNode) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

final class LineIterator: IteratorProtocol {
    private let lineManager: LineManager
    private var row = 0

    init(lineManager: LineManager) {
        self.lineManager = lineManager
    }

    func next() -> DocumentLineNode? {
        guard row < lineManager.lineCount else {
            return nil
        }
        defer { row += 1 }
        return lineManager.line(atRow: row)
    }
}

final class LineManager {
    var stringView: StringView
    /// The rooms above the text of rows that carry a code vision lens (see ``CodeVisionStore``).
    /// Those lines are taller by that much, and whatever positions something against a line's text
    /// (line numbers, gutter icons) adds ``textTopInset(ofRow:)``.
    var rowTopInsets: CodeVisionStore?

    /// The room above the text of `row` inside its line, 0 for nearly every row.
    func textTopInset(ofRow row: Int) -> CGFloat {
        rowTopInsets?.inset(forRow: row) ?? 0
    }

    var lineCount: Int {
        packed.lineCount
    }
    var contentHeight: CGFloat {
        packed.contentHeight
    }
    /// Height of a line until it is typeset. Changing it moves every line still at the old
    /// estimate onto the new one, which changes `contentHeight`.
    var estimatedLineHeight: CGFloat = 12 {
        didSet {
            guard let oldHeight = packed.setEstimatedLineHeight(estimatedLineHeight) else {
                return
            }
            let newHeight = CGFloat(Float32(estimatedLineHeight))
            for handle in handles.values where handle.data.lineHeight == CGFloat(oldHeight) {
                handle.data.lineHeight = newHeight
            }
        }
    }
    var firstLine: DocumentLineNode {
        line(atRow: 0)
    }
    var lastLine: DocumentLineNode {
        line(atRow: lineCount - 1)
    }
    /// Held strongly so handle pruning keeps it; cleared when the line is removed (it used to be
    /// `weak`, kept alive only because the handle table never released anything).
    private(set) var initialLongestLine: DocumentLineNode?

    private let packed: PackedLineIndex
    private var handles: [UInt32: DocumentLineNode] = [:]
    /// Fewest handles kept before `releaseUnreferencedHandles()` runs on its own.
    static let minimumHandlePruneThreshold = 4_096
    private var handlePruneThreshold = LineManager.minimumHandlePruneThreshold
    /// Handle-table instrumentation for PerfHarness (see docs/EDITOR_PERF_PLAN.md). Plain counters,
    /// cheap enough to keep in release builds.
    var handleCount: Int { handles.count }
    private(set) var handlesCreated = 0
    /// Handle rows resolved from the line index. A handle is renumbered lazily, the first time its
    /// row is read after an edit (``rowVersion`` moved), so this counts reads, not edits x handles.
    private(set) var handleShiftVisits = 0
    /// Bumped by every line insertion and removal. A handle's cached row is good while it matches.
    private(set) var rowVersion = 0

    /// The row of the line `id`, from the line index; `nil` when the line is gone.
    func resolvedRow(of id: DocumentLineNodeID) -> Int? {
        handleShiftVisits += 1
        return packed.row(ofRegisteredID: id.value)
    }
    func resetHandleCounters() {
        handlesCreated = 0
        handleShiftVisits = 0
    }

    /// Offsets of the U+0085, U+2028 and U+2029 line breaks, in order; `nil` until first needed.
    /// The editor ends lines at them and the Language Server Protocol does not, so
    /// ``lspLinePosition(at:)`` takes them out. Kept current by every edit once read; a rebuild
    /// drops it.
    private var unicodeLineBreaks: [Int]?

    /// Reads the Unicode line breaks now, so the first ``lspLinePosition(at:)`` on the main
    /// thread does not scan the document. Called where the state is built, off the main thread.
    func prepareUnicodeLineBreaks() {
        if unicodeLineBreaks == nil {
            unicodeLineBreaks = stringView.unicodeLineBreakOffsets()
        }
    }

    /// Whether the editor's rows and the Language Server Protocol's lines differ anywhere.
    var hasUnicodeLineBreaks: Bool {
        prepareUnicodeLineBreaks()
        return !(unicodeLineBreaks?.isEmpty ?? true)
    }

    /// Row and column of `location` with only CR, LF and CRLF ending a line, as the Language
    /// Server Protocol and the editor-intelligence layer count them.
    func lspLinePosition(at location: Int) -> LinePosition? {
        guard let position = linePosition(at: location) else {
            return nil
        }
        prepareUnicodeLineBreaks()
        guard let breaks = unicodeLineBreaks, !breaks.isEmpty else {
            return position
        }
        let breaksBefore = Self.countOfOffsets(below: location, in: breaks)
        guard breaksBefore > 0 else {
            return position
        }
        // The LSP line starts at the first editor row that has the same LSP line number: a binary
        // search, so a run of rows ended by U+2028 costs O(log n) instead of one step per row.
        let lspLine = position.row - breaksBefore
        let startRow = firstRow(withLSPLineAtLeast: lspLine, breaks: breaks)
        return LinePosition(row: lspLine, column: location - packed.location(ofRow: startRow))
    }

    /// True once the Unicode line-break offsets have been read (tests).
    var areUnicodeLineBreaksPrepared: Bool { unicodeLineBreaks != nil }

    /// Moves the Unicode line-break offsets over a replacement of `range` with `string` that the
    /// string view has already applied: breaks inside `range` go, later ones shift, and the
    /// inserted text's own breaks are added. Reads only `string`, never the document.
    private func adjustUnicodeLineBreaks(replacing range: NSRange, with string: NSString) {
        guard let breaks = unicodeLineBreaks else { return }
        let inserted = StringView.unicodeLineBreakOffsets(in: string)
        let delta = string.length - range.length
        let before = Self.countOfOffsets(below: range.location, in: breaks)
        let after = Self.countOfOffsets(below: range.upperBound, in: breaks)
        unicodeLineBreaks = Array(breaks[..<before])
            + inserted.map { $0 + range.location }
            + breaks[after...].map { $0 + delta }
    }

    /// The offset of `column` on the zero-based Language Server Protocol `line`, the inverse of
    /// ``lspLinePosition(at:)``; `nil` past the end of the line (its line break included) or of
    /// the document.
    func location(lspLine line: Int, column: Int) -> Int? {
        guard line >= 0, column >= 0 else {
            return nil
        }
        prepareUnicodeLineBreaks()
        guard let breaks = unicodeLineBreaks, !breaks.isEmpty else {
            guard line < lineCount else {
                return nil
            }
            let info = lineInfo(atRow: line)
            return column <= info.totalLength ? info.location + column : nil
        }
        let startRow = firstRow(withLSPLineAtLeast: line, breaks: breaks)
        guard startRow < lineCount, lspLine(ofRow: startRow, breaks: breaks) == line else {
            return nil
        }
        let lastRow = firstRow(withLSPLineAtLeast: line + 1, breaks: breaks) - 1
        let start = packed.location(ofRow: startRow)
        let last = lineInfo(atRow: lastRow)
        return column <= last.location + last.totalLength - start ? start + column : nil
    }

    init(stringView: StringView, packedIndex: PackedLineIndex? = nil) {
        self.stringView = stringView
        packed = packedIndex ?? PackedLineIndex(estimatedLineHeight: 12)
        if packedIndex != nil, packed.lineCount > 0 {
            initialLongestLine = line(atRow: packed.longestRow)
        }
    }

    /// Rebuilds the line index from the whole document after a bulk replacement of `range` with
    /// `string`, keeping the Unicode line-break offsets by moving them over the edit instead of
    /// scanning the document again.
    func rebuild(afterReplacing range: NSRange, with string: NSString) {
        adjustUnicodeLineBreaks(replacing: range, with: string)
        let kept = unicodeLineBreaks
        rebuildLineIndex()
        if let kept {
            unicodeLineBreaks = kept
        } else {
            prepareUnicodeLineBreaks()
        }
    }

    /// Rebuilds the line index from the whole document. The Unicode line-break offsets are read in
    /// the same pass: this already walks every line, and leaving them for later put a full
    /// document scan on the next keystroke (``lspLinePosition(at:)`` runs on every edit).
    func rebuild() {
        rebuildLineIndex()
        prepareUnicodeLineBreaks()
    }

    private func rebuildLineIndex() {
        PenumbraSignposts.interval("LineManager.rebuild") {
            // Piece-tree storage can report line metrics straight from its UTF-8 bytes. The
            // `rangeOfNextNewLine` walk below reads one UTF-16 unit at a time, which on a piece
            // tree costs an array allocation plus a byte walk from the nearest checkpoint for
            // *every* unit in the document.
            if let metrics = stringView.lineMetrics() {
                rebuild(fromLineMetrics: metrics)
                return
            }
            var metrics: [LineMetric] = []
            var lastDelimiterEnd = 0
            var workingNewLineRange = stringView.rangeOfNextNewLine(startingAt: 0)
            while let newLineRange = workingNewLineRange {
                let totalLength = newLineRange.location + newLineRange.length - lastDelimiterEnd
                metrics.append(LineMetric(totalLength: totalLength, delimiterLength: newLineRange.length))
                lastDelimiterEnd = newLineRange.location + newLineRange.length
                workingNewLineRange = stringView.rangeOfNextNewLine(startingAt: lastDelimiterEnd)
            }
            metrics.append(LineMetric(totalLength: stringView.length - lastDelimiterEnd, delimiterLength: 0))
            rebuild(fromLineMetrics: metrics)
        }
    }

    /// Rebuilds the line tree from precomputed per-line UTF-16 lengths, skipping a second newline scan.
    func rebuild(fromLineMetrics metrics: [LineMetric]) {
        unicodeLineBreaks = nil
        handles.removeAll(keepingCapacity: false)
        packed.unregisterAllHandles()
        rowVersion &+= 1
        packed.rebuild(from: metrics, estimatedLineHeight: estimatedLineHeight)
        if packed.lineCount > 0 {
            initialLongestLine = line(atRow: packed.longestRow)
        } else {
            initialLongestLine = nil
        }
    }

    @discardableResult
    func removeCharacters(in range: NSRange) -> LineChangeSet {
        guard range.length > 0 else {
            return LineChangeSet()
        }
        if let breaks = unicodeLineBreaks, !breaks.isEmpty {
            unicodeLineBreaks = breaks.compactMap { offset in
                offset < range.location ? offset : offset >= range.upperBound ? offset - range.length : nil
            }
        }
        guard let startRow = packed.row(containingUTF16: range.location) else {
            return LineChangeSet()
        }
        let startLine = line(atRow: startRow)
        let startLocation = startLine.location
        if range.location > startLocation + startLine.data.length {
            let changeSet = LineChangeSet()
            let otherChangeSetA = setLength(of: startLine, to: startLine.value - 1)
            changeSet.union(with: otherChangeSetA)
            let otherChangeSetB = removeCharacters(in: NSRange(location: range.location, length: range.length - 1))
            changeSet.union(with: otherChangeSetB)
            return changeSet
        } else if range.location + range.length < startLocation + startLine.value {
            return setLength(of: startLine, to: startLine.value - range.length)
        } else {
            let charactersRemovedInStartLine = startLocation + startLine.value - range.location
            assert(charactersRemovedInStartLine > 0)
            guard let endRow = packed.row(containingUTF16: range.location + range.length) else {
                return LineChangeSet()
            }
            let endLine = line(atRow: endRow)
            if endLine.id == startLine.id {
                return setLength(of: startLine, to: startLine.value - range.length)
            } else {
                let changeSet = LineChangeSet()
                let charactersLeftInEndLine = endLine.location + endLine.value - (range.location + range.length)
                return finishRemoveAcrossLines(
                    startLine: startLine,
                    startRow: startRow,
                    endRow: endRow,
                    charactersRemovedInStartLine: charactersRemovedInStartLine,
                    charactersLeftInEndLine: charactersLeftInEndLine,
                    changeSet: changeSet
                )
            }
        }
    }

    @discardableResult
    func insert(_ string: NSString, at location: Int) -> LineChangeSet {
        let changeSet = LineChangeSet()
        guard packed.row(containingUTF16: location) != nil else {
            return LineChangeSet()
        }
        if let breaks = unicodeLineBreaks {
            let inserted = StringView.unicodeLineBreakOffsets(in: string)
            if !breaks.isEmpty || !inserted.isEmpty {
                let split = Self.countOfOffsets(below: location, in: breaks)
                unicodeLineBreaks = Array(breaks[..<split])
                    + inserted.map { $0 + location }
                    + breaks[split...].map { $0 + string.length }
            }
        }
        var line = self.line(containingCharacterAt: location)!
        var lineLocation = line.location
        assert(location <= lineLocation + line.value)
        if location > lineLocation + line.data.length {
            let otherChangeSetA = setLength(of: line, to: line.value - 1)
            changeSet.union(with: otherChangeSetA)
            line = insertLine(ofLength: 1, after: line)
            changeSet.markLineInserted(line)
            let otherChangeSetB = setLength(of: line, to: 1, newLine: &line)
            changeSet.union(with: otherChangeSetB)
        }
        if let rangeOfFirstNewLine = NewLineFinder.rangeOfNextNewLine(in: string, startingAt: 0) {
            var lastDelimiterEnd = 0
            var rangeOfNewLine = rangeOfFirstNewLine
            var hasReachedEnd = false
            while !hasReachedEnd {
                let lineBreakLocation = location + rangeOfNewLine.location + rangeOfNewLine.length
                lineLocation = line.location
                let lengthAfterInsertionPos = lineLocation + line.value - (location + lastDelimiterEnd)
                let otherChangeSetA = setLength(of: line, to: lineBreakLocation - lineLocation, newLine: &line)
                changeSet.union(with: otherChangeSetA)
                var newLine = insertLine(ofLength: lengthAfterInsertionPos, after: line)
                changeSet.markLineInserted(newLine)
                let otherChangeSetB = setLength(of: newLine, to: lengthAfterInsertionPos, newLine: &newLine)
                changeSet.union(with: otherChangeSetB)
                line = newLine
                lastDelimiterEnd = rangeOfNewLine.location + rangeOfNewLine.length
                if let rangeOfNextNewLine = NewLineFinder.rangeOfNextNewLine(in: string, startingAt: lastDelimiterEnd) {
                    rangeOfNewLine = rangeOfNextNewLine
                } else {
                    hasReachedEnd = true
                }
            }
            if lastDelimiterEnd != string.length {
                let otherChangeSet = setLength(of: line, to: line.value + string.length - lastDelimiterEnd)
                changeSet.union(with: otherChangeSet)
            }
        } else {
            let otherChangeSet = setLength(of: line, to: line.value + string.length)
            changeSet.union(with: otherChangeSet)
        }
        return changeSet
    }

    /// Row and column of `location`, without creating a `DocumentLineNode` handle.
    func linePosition(at location: Int) -> LinePosition? {
        guard let row = row(containingCharacterAt: location) else {
            return nil
        }
        return LinePosition(row: row, column: location - packed.location(ofRow: row))
    }

    /// Row of the line containing `location`, without creating a `DocumentLineNode` handle.
    func row(containingCharacterAt location: Int) -> Int? {
        packed.row(containingUTF16: location)
    }

    func line(containingCharacterAt location: Int) -> DocumentLineNode? {
        guard let row = packed.row(containingUTF16: location) else {
            return nil
        }
        return line(atRow: row)
    }

    func line(containingYOffset yOffset: CGFloat) -> DocumentLineNode? {
        guard let row = packed.row(containingYOffset: yOffset) else {
            return nil
        }
        return line(atRow: row)
    }

    func line(containingByteAt byteIndex: ByteCount) -> DocumentLineNode? {
        guard let row = packed.row(containingByte: byteIndex) else {
            return nil
        }
        return line(atRow: row)
    }

    func line(atRow row: Int) -> DocumentLineNode {
        let (packedLine, location) = packed.lineAndLocation(atRow: row)
        if let existing = handles[packedLine.id] {
            existing.row = row
            refreshData(existing, line: packedLine, location: location)
            return existing
        }
        let data = packed.dataSnapshot(atRow: row, location: location, estimatedFallbackHeight: estimatedLineHeight)
        let node = DocumentLineNode(
            id: DocumentLineNodeID(value: packedLine.id),
            row: row,
            lineManager: self,
            data: data
        )
        handles[packedLine.id] = node
        packed.registerHandle(id: packedLine.id, atRow: row)
        handlesCreated += 1
        if handles.count > handlePruneThreshold {
            releaseUnreferencedHandles()
        }
        return node
    }

    func location(ofRow row: Int) -> Int {
        packed.location(ofRow: row)
    }

    /// The stable ID of the line at `row`, without creating a `DocumentLineNode` handle.
    func lineID(atRow row: Int) -> DocumentLineNodeID {
        DocumentLineNodeID(value: packed.line(atRow: row).id)
    }

    /// A read-only snapshot of the line at `row`: one tree descent, no `DocumentLineNode` handle.
    /// For loops that visit many rows once (the minimap walks hundreds per frame).
    func lineInfo(atRow row: Int) -> LineInfo {
        let (line, location) = packed.lineAndLocation(atRow: row)
        return LineInfo(
            id: DocumentLineNodeID(value: line.id),
            row: min(max(row, 0), max(packed.lineCount - 1, 0)),
            location: location,
            totalLength: Int(line.utf16Length),
            delimiterLength: Int(line.delimiterLength),
            lineHeight: CGFloat(line.height)
        )
    }

    /// Row of the line containing `yOffset` (clamped to the document), without creating a handle.
    func row(containingYOffset yOffset: CGFloat) -> Int? {
        packed.row(containingYOffset: yOffset)
    }

    /// UTF-16 range of the line at `row` without its line break, without creating a handle.
    func contentRange(atRow row: Int) -> NSRange {
        let (line, location) = packed.lineAndLocation(atRow: row)
        return NSRange(location: location, length: Int(line.utf16Length) - Int(line.delimiterLength))
    }

    func yPosition(ofRow row: Int) -> CGFloat {
        packed.yPosition(ofRow: row)
    }

    @discardableResult
    func setHeight(of line: DocumentLineNode, to newHeight: CGFloat) -> Bool {
        if abs(newHeight - line.data.lineHeight) < CGFloat.ulpOfOne {
            return false
        }
        line.data.lineHeight = newHeight
        return packed.setHeight(row: line.row, to: newHeight)
    }

    func lines(in range: NSRange) -> [DocumentLineNode] {
        guard let firstLine = line(containingCharacterAt: range.location) else {
            return []
        }
        var lines: [DocumentLineNode] = [firstLine]
        if range.length > 0, let lastLine = line(containingCharacterAt: range.location + range.length - 1), lastLine !== firstLine {
            let startLineIndex = firstLine.index + 1
            let endLineIndex = lastLine.index - 1
            if startLineIndex <= endLineIndex {
                lines += (startLineIndex ... endLineIndex).map(line(atRow:))
            }
            lines.append(lastLine)
        }
        return lines
    }

    func startAndEndLine(in range: NSRange) -> (startLine: DocumentLineNode, endLine: DocumentLineNode)? {
        if range.length == 0 {
            if let line = line(containingCharacterAt: range.lowerBound) {
                return (line, line)
            }
            return nil
        } else if let startLine = line(containingCharacterAt: range.lowerBound),
                  let endLine = line(containingCharacterAt: range.upperBound - 1) {
            return (startLine, endLine)
        }
        return nil
    }

    func createLineIterator() -> LineIterator {
        LineIterator(lineManager: self)
    }

    /// Handles only the table references are dropped once it passes `handlePruneThreshold`:
    /// otherwise it keeps one per line ever visited (~180 B each), and every line insert/removal
    /// walks all of them. A handle held anywhere else stays and keeps receiving `row` updates; a
    /// dropped one is recreated with the same ID on the next `line(atRow:)`. Also called right
    /// after layout releases line controllers, which are what usually keep handles alive.
    func releaseUnreferencedHandles() {
        for lineID in Array(handles.keys) where isKnownUniquelyReferenced(&handles[lineID]) {
            handles.removeValue(forKey: lineID)
            packed.unregisterHandle(id: lineID)
        }
        handlePruneThreshold = max(Self.minimumHandlePruneThreshold, handles.count * 2)
    }
}

private extension LineManager {
    private func finishRemoveAcrossLines(
        startLine: DocumentLineNode,
        startRow: Int,
        endRow: Int,
        charactersRemovedInStartLine: Int,
        charactersLeftInEndLine: Int,
        changeSet: LineChangeSet
    ) -> LineChangeSet {
        let linesToRemove = endRow - startRow
        for _ in 0..<linesToRemove {
            let row = startRow + 1
            let removed = line(atRow: row)
            changeSet.markLineRemoved(removed)
            _ = packed.removeLine(atRow: row)
            shiftHandlesAfterRemoval(atRow: row, removedID: removed.id.value)
        }
        let newLength = startLine.value - charactersRemovedInStartLine + charactersLeftInEndLine
        let otherChangeSet = setLength(of: startLine, to: newLength)
        changeSet.union(with: otherChangeSet)
        return changeSet
    }

    private func setLength(of line: DocumentLineNode, to newTotalLength: Int) -> LineChangeSet {
        var newLine: DocumentLineNode = line
        return setLength(of: line, to: newTotalLength, newLine: &newLine)
    }

    private func setLength(of line: DocumentLineNode, to newTotalLength: Int, newLine: inout DocumentLineNode) -> LineChangeSet {
        let changeSet = LineChangeSet()
        changeSet.markLineEdited(line)
        let newByteCount = ByteCount(newTotalLength * 2)
        if newTotalLength != line.value || newTotalLength != line.data.totalLength || newByteCount != line.data.byteCount {
            line.data.totalLength = newTotalLength
            line.data.byteCount = newByteCount
            packed.setLength(row: line.row, utf16Length: newTotalLength, delimiterLength: line.data.delimiterLength)
        }
        if newTotalLength == 0 {
            line.data.delimiterLength = 0
            packed.setLength(row: line.row, utf16Length: 0, delimiterLength: 0)
        } else {
            let lastChar = getCharacter(at: Int(line.location) + newTotalLength - 1)
            if lastChar == Symbol.Character.carriageReturn {
                line.data.delimiterLength = 1
                packed.setLength(row: line.row, utf16Length: newTotalLength, delimiterLength: 1)
            } else if lastChar == Symbol.Character.lineFeed {
                if newTotalLength >= 2 && getCharacter(at: Int(line.location) + newTotalLength - 2) == Symbol.Character.carriageReturn {
                    line.data.delimiterLength = 2
                    packed.setLength(row: line.row, utf16Length: newTotalLength, delimiterLength: 2)
                } else if newTotalLength == 1 && line.location > 0 && getCharacter(at: Int(line.location) - 1) == Symbol.Character.carriageReturn {
                    let previousLine = line.previous
                    changeSet.markLineRemoved(line)
                    _ = packed.removeLine(atRow: line.row)
                    shiftHandlesAfterRemoval(atRow: line.row, removedID: line.id.value)
                    let otherChangeSet = setLength(of: previousLine, to: previousLine.value + 1, newLine: &newLine)
                    changeSet.union(with: otherChangeSet)
                } else {
                    line.data.delimiterLength = 1
                    packed.setLength(row: line.row, utf16Length: newTotalLength, delimiterLength: 1)
                }
            } else {
                line.data.delimiterLength = 0
                packed.setLength(row: line.row, utf16Length: newTotalLength, delimiterLength: 0)
            }
        }
        newLine = line
        return changeSet
    }

    @discardableResult
    private func insertLine(ofLength length: Int, after otherLine: DocumentLineNode) -> DocumentLineNode {
        let id = packed.insertLine(afterRow: otherLine.row, utf16Length: length, delimiterLength: 0)
        shiftHandlesAfterInsert(atRow: otherLine.row + 1)
        let inserted = line(atRow: otherLine.row + 1)
        inserted.data.totalLength = length
        inserted.data.byteCount = ByteCount(length * 2)
        _ = id
        return inserted
    }

    private func lspLine(ofRow row: Int, breaks: [Int]) -> Int {
        row - Self.countOfOffsets(below: packed.location(ofRow: row), in: breaks)
    }

    private func firstRow(withLSPLineAtLeast line: Int, breaks: [Int]) -> Int {
        var low = 0
        var high = lineCount
        while low < high {
            let mid = (low + high) / 2
            if lspLine(ofRow: mid, breaks: breaks) < line { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// How many of the ascending `offsets` are below `location`.
    private static func countOfOffsets(below location: Int, in offsets: [Int]) -> Int {
        var low = 0
        var high = offsets.count
        while low < high {
            let mid = (low + high) / 2
            if offsets[mid] < location { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func getCharacter(at location: Int) -> Character? {
        stringView.character(at: location)
    }

    private func refreshData(_ node: DocumentLineNode, line packedLine: PackedLine, location: Int) {
        node.data.totalLength = Int(packedLine.utf16Length)
        node.data.delimiterLength = Int(packedLine.delimiterLength)
        node.data.lineHeight = CGFloat(packedLine.height)
        node.data.byteCount = ByteCount(utf16Length: Int(packedLine.utf16Length))
        node.data.cachedStartByte = ByteCount(utf16Length: location)
    }

    /// A line was inserted: every handle below it has a new row, which each resolves when it is
    /// next read. O(1), whatever the number of live handles.
    private func shiftHandlesAfterInsert(atRow row: Int) {
        rowVersion &+= 1
    }

    private func shiftHandlesAfterRemoval(atRow row: Int, removedID: UInt32) {
        if initialLongestLine?.id.value == removedID {
            initialLongestLine = nil
        }
        handles.removeValue(forKey: removedID)
        packed.unregisterHandle(id: removedID)
        rowVersion &+= 1
    }
}

/// Value snapshot of one line, from ``LineManager/lineInfo(atRow:)``. Unlike a
/// ``DocumentLineNode`` it isn't kept by the line manager and doesn't follow edits.
struct LineInfo {
    let id: DocumentLineNodeID
    let row: Int
    /// UTF-16 location of the line's first character.
    let location: Int
    /// UTF-16 length including the line break.
    let totalLength: Int
    let delimiterLength: Int
    let lineHeight: CGFloat

    /// UTF-16 length without the line break.
    var length: Int {
        totalLength - delimiterLength
    }
}

