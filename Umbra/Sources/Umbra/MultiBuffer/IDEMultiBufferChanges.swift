import Foundation

/// The places a git change touches, as multibuffer hits: what a file has now against what `HEAD`
/// has. Pure; the same line diff as the changed-line stripe (`IDEChangeMarkerPresentation`).
///
/// Only the new side is shown. Lines `HEAD` had and the file no longer has are not drawn: a
/// deletion is a mark on the line that now follows it.
enum IDEMultiBufferChanges {
    /// How much of a new file (nothing in `HEAD`) is shown: its first lines. The rest is a click away.
    static let newFileLineLimit = 40
    /// The longest run of lines one change marks.
    static let hitLineLimit = 400
    /// More changed files than this are not opened (the rest are said to be left out).
    static let fileLimit = 300
    private static let binaryPrefix = 8 * 1024
    /// A column past the end of any line, which the builder clamps to the line's length.
    private static let wholeLine = 1_000_000

    static func hits(
        head: Data?,
        buffer: String,
        url: URL,
        maximumMiddle: Int = IDEChangeMarkerPresentation.maximumMiddleLineCount
    ) -> [IDEMultiBufferHit] {
        if buffer.utf8.prefix(binaryPrefix).contains(0) { return [] }
        if let head, head.prefix(binaryPrefix).contains(0) { return [] }
        let text = IDEDiffText(buffer)
        let lastLine = max(0, IDEMultiBufferLines.ranges(buffer).count - 1)
        guard !buffer.isEmpty else { return [] }
        guard let head else {
            return [lines(0, to: min(newFileLineLimit, lastLine + 1), url: url, kind: .added)]
        }
        let chunks = IDEDiffComputer.lineChunks(
            left: IDEDiffText(String(decoding: head, as: UTF8.self)),
            right: text,
            maximumMiddle: maximumMiddle
        )
        var result: [IDEMultiBufferHit] = []
        for chunk in chunks {
            switch chunk.kind {
            case .deleted:
                // On the line that follows the removed ones (the last line when they were the file's end).
                let line = min(chunk.right.lowerBound, lastLine)
                result.append(IDEMultiBufferHit(
                    url: url, startLine: line, startColumn: 0, endLine: line, endColumn: 0, kind: .deleted
                ))
            case .inserted, .modified:
                let first = min(chunk.right.lowerBound, lastLine)
                let end = min(chunk.right.upperBound, first + hitLineLimit, lastLine + 1)
                result.append(lines(first, to: max(end, first + 1), url: url, kind: chunk.kind == .inserted ? .added : .modified))
            }
        }
        return result
    }

    /// Whole lines `from..<to` (0-based).
    private static func lines(_ from: Int, to: Int, url: URL, kind: IDEMultiBufferHit.Kind) -> IDEMultiBufferHit {
        IDEMultiBufferHit(
            url: url, startLine: from, startColumn: 0, endLine: max(from, to - 1), endColumn: wholeLine, kind: kind
        )
    }
}
