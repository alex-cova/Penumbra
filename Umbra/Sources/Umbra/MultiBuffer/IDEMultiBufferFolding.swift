import EditorIntelligence
import Foundation

/// Folds each excerpt of a multibuffer under its header: the header line stays, the body goes.
///
/// The regions are found in the text the editor holds, by its header lines, so they stay right
/// while typing has not been read back into the excerpts yet. Which excerpts start collapsed
/// comes from the session (`IDEMultiBufferSession.collapsedExcerptIDs`) through `configure`:
/// the editor forgets its folds whenever the text is laid out again (`setState`), and a fold
/// scan keeps a region collapsed when its descriptor says so.
final class IDEMultiBufferFoldingProvider: FoldingProviding, @unchecked Sendable {
    let name = "multibuffer"

    private let lock = NSLock()
    private var headerPrefix = ""
    private var collapsed: [Bool] = []

    /// What the next scans use: the headers' comment prefix and, for each excerpt in order,
    /// whether it starts collapsed.
    func configure(headerPrefix: String, collapsed: [Bool]) {
        lock.lock()
        self.headerPrefix = headerPrefix
        self.collapsed = collapsed
        lock.unlock()
    }

    func isPrimary(for languageIdentifier: String?) -> Bool { true }

    func foldRegions(for document: EditorIntelligence.Document) async -> [FoldingDescriptor] {
        let (prefix, flags) = configuration()
        return Self.descriptors(in: document.text, headerPrefix: prefix, collapsed: flags)
    }

    private func configuration() -> (headerPrefix: String, collapsed: [Bool]) {
        lock.lock()
        defer { lock.unlock() }
        return (headerPrefix, collapsed)
    }

    /// One region per excerpt that has body lines: from its header line to its last line.
    static func descriptors(in text: String, headerPrefix: String, collapsed: [Bool]) -> [FoldingDescriptor] {
        let units = Array(text.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        let header = Array((headerPrefix + String(IDEMultiBufferLayout.marker)).utf16)
        var headerRows: [Int] = []
        for (row, line) in lines.enumerated() where line.length >= header.count {
            if units[line.location ..< line.location + header.count].elementsEqual(header) {
                headerRows.append(row)
            }
        }
        var descriptors: [FoldingDescriptor] = []
        for (ordinal, row) in headerRows.enumerated() {
            let last = (ordinal + 1 < headerRows.count ? headerRows[ordinal + 1] : lines.count) - 1
            guard last > row else { continue }
            let bodyLines = last - row
            let start = lines[row].location
            let end = NSMaxRange(lines[last])
            descriptors.append(FoldingDescriptor(
                range: EditorIntelligence.TextRange(
                    start: TextPosition(line: row, column: 0, utf16Offset: start),
                    end: TextPosition(line: last, column: 0, utf16Offset: end)
                ),
                placeholder: bodyLines == 1 ? "1 line" : "\(bodyLines) lines",
                collapsedByDefault: ordinal < collapsed.count && collapsed[ordinal]
            ))
        }
        return descriptors
    }
}
