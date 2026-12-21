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
    /// Which changes a git multibuffer shows.
    enum Scope: Sendable {
        /// The working tree against `HEAD`: staged and unstaged changes together.
        case all
        /// Only the hunks the index has that `HEAD` does not, shown at their lines in the working file.
        case staged
    }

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
            removalHit(original: original, buffer: buffer, url: url, removed: removed, at: line)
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

    /// A zero-width `.deleted` hit at `line` carrying the bounded `HEAD` preview of `removed`.
    private static func removalHit(
        original: IDEDiffText, buffer: String, url: URL, removed: Range<Int>, at line: Int
    ) -> IDEMultiBufferHit {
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

    /// Only what is staged: the places the index differs from `HEAD`, shown where those lines are in
    /// the working file. The excerpts stay the working file's text (they are edited and written
    /// back), so a staged hunk the working tree has since changed again is found by following the
    /// index-to-working-tree diff: lines that match map one to one, and a hunk whose lines were
    /// rewritten marks the block that replaced them. A hunk whose lines are gone from the working
    /// file marks the line that follows them.
    ///
    /// - Parameters:
    ///   - head: the file in `HEAD`, nil when it is new.
    ///   - index: the staged file, nil when the index has no such file (a staged deletion).
    ///   - buffer: the working file's text.
    static func stagedHits(
        head: Data?,
        index: Data?,
        buffer: String,
        url: URL,
        maximumMiddle: Int = IDEChangeMarkerPresentation.maximumMiddleLineCount
    ) -> [IDEMultiBufferHit] {
        if buffer.utf8.prefix(binaryPrefix).contains(0) { return [] }
        if let head, head.prefix(binaryPrefix).contains(0) { return [] }
        if let index, index.prefix(binaryPrefix).contains(0) { return [] }
        let lastLine = max(0, IDEMultiBufferLines.ranges(buffer).count - 1)
        guard let index else {
            // Staged for removal: the whole of `HEAD`'s text is what the commit would drop.
            guard let head else { return [] }
            let original = IDEDiffText(String(decoding: head, as: UTF8.self))
            guard !original.string.isEmpty else { return [] }
            let count = original.lineCount - (IDEMultiBufferLines.endsWithBreak(original.string) ? 1 : 0)
            return [removalHit(original: original, buffer: buffer, url: url, removed: 0 ..< count, at: 0)]
        }
        guard let head else {
            // Staged as a new file: the same first lines a new file shows.
            guard !buffer.isEmpty, !index.isEmpty else { return [] }
            return [lines(0, to: min(newFileLineLimit, lastLine + 1), url: url, kind: .added)]
        }
        let original = IDEDiffText(String(decoding: head, as: UTF8.self))
        let staged = IDEDiffText(String(decoding: index, as: UTF8.self))
        let staging = IDEDiffComputer.lineChunks(left: original, right: staged, maximumMiddle: maximumMiddle)
        guard !staging.isEmpty else { return [] }
        let working = IDEDiffText(buffer)
        let drift = IDEDiffComputer.lineChunks(left: staged, right: working, maximumMiddle: maximumMiddle)

        /// Working-file lines for the index lines `range` (empty `range`: the point before `range.lowerBound`).
        func workingLines(for range: Range<Int>) -> Range<Int> {
            var delta = 0
            var result: Range<Int>?
            func extend(_ lines: Range<Int>) {
                result = result.map { min($0.lowerBound, lines.lowerBound) ..< max($0.upperBound, lines.upperBound) } ?? lines
            }
            if range.isEmpty {
                for chunk in drift {
                    if range.lowerBound < chunk.left.lowerBound { break }
                    if chunk.left.contains(range.lowerBound) {
                        return chunk.right.lowerBound ..< chunk.right.lowerBound
                    }
                    delta = chunk.right.upperBound - chunk.left.upperBound
                }
                let point = range.lowerBound + delta
                return point ..< point
            }
            for line in [range.lowerBound, range.upperBound - 1] {
                delta = 0
                var mapped: Range<Int>?
                for chunk in drift {
                    if line < chunk.left.lowerBound { break }
                    if chunk.left.contains(line) {
                        mapped = chunk.right.isEmpty
                            ? chunk.right.lowerBound ..< chunk.right.lowerBound
                            : chunk.right
                        break
                    }
                    delta = chunk.right.upperBound - chunk.left.upperBound
                }
                extend(mapped ?? (line + delta) ..< (line + delta + 1))
            }
            return result ?? 0 ..< 0
        }

        var result: [IDEMultiBufferHit] = []
        for chunk in staging {
            switch chunk.kind {
            case .deleted:
                let anchor = min(workingLines(for: chunk.right.lowerBound ..< chunk.right.lowerBound).lowerBound, lastLine)
                result.append(removalHit(original: original, buffer: buffer, url: url, removed: chunk.left, at: anchor))
            case .inserted, .modified:
                let mapped = workingLines(for: chunk.right)
                let first = min(mapped.lowerBound, lastLine)
                let end = min(max(mapped.upperBound, first + 1), first + hitLineLimit, lastLine + 1)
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
