import Foundation

/// A bounded HEAD preview. Never part of the editable layout or restoration recipe.
struct IDEMultiBufferRemoval: Equatable, Sendable {
    let url: URL
    let headLines: Range<Int>
    let anchor: Int
    let preview: String
    let isTruncated: Bool
    let hasNoBody: Bool
    var revisionPath: String = ""

    var diff: IDEDiffRequest {
        var request = IDEDiffRequest.workingTree(
            path: url.path, relativePath: revisionPath, against: .head, revisionTitle: "HEAD"
        )
        if hasNoBody {
            request.right = IDEDiffSide(source: .text(""), title: "No remaining text")
        }
        return request
    }
}

/// The places a git change touches, as multibuffer hits: what a file has now against what `HEAD`
/// has. Pure; the same line diff as the changed-line stripe (`IDEChangeMarkerPresentation`).
///
/// Deleted lines have a review copy and a zero-width marker on the surviving side.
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
        guard let head else {
            guard !buffer.isEmpty else { return [] }
            return [lines(0, to: min(newFileLineLimit, lastLine + 1), url: url, kind: .added)]
        }
        let original = IDEDiffText(String(decoding: head, as: UTF8.self))
        func deletion(_ removed: Range<Int>, at line: Int) -> IDEMultiBufferHit {
            var hit = IDEMultiBufferHit(
                url: url, startLine: line, startColumn: 0, endLine: line, endColumn: 0, kind: .deleted
            )
            let shown = removed.prefix(hitLineLimit)
            let range = original.contentRange(ofLines: shown)
            let preview = (original.string as NSString).substring(with: range)
            let bounded = String(decoding: preview.utf16.prefix(32_768), as: UTF16.self)
            hit.removal = IDEMultiBufferRemoval(
                url: url, headLines: removed, anchor: line, preview: bounded,
                isTruncated: shown.count < removed.count || range.length > 32_768, hasNoBody: buffer.isEmpty
            )
            return hit
        }
        if buffer.isEmpty {
            guard !original.string.isEmpty else { return [] }
            let count = original.lineCount - (IDEMultiBufferLines.endsWithBreak(original.string) ? 1 : 0)
            return [deletion(0..<count, at: 0)]
        }
        let chunks = IDEDiffComputer.lineChunks(
            left: original,
            right: text,
            maximumMiddle: maximumMiddle
        )
        var result: [IDEMultiBufferHit] = []
        for chunk in chunks {
            switch chunk.kind {
            case .deleted:
                // On the line that follows the removed ones (the last line when they were the file's end).
                let line = min(chunk.right.lowerBound, lastLine)
                result.append(deletion(chunk.left, at: line))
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
