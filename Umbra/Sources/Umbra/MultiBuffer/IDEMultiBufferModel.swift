import EditorIntelligence
import Foundation

// The multibuffer's model, with no AppKit in it: which lines of which files a multibuffer shows,
// how they are laid out as one editable text, which edits that text accepts, and how an edited
// excerpt is written back to its file. `IDEMultiBufferSession` holds the state, the viewer and
// `IDEWorkspace+MultiBuffer` do the drawing and the file access.

/// Line arithmetic for the multibuffer. Lines end at `\n`, `\r\n` or a lone `\r`, the breaks
/// `WorkspaceEdit` counts, so a line number worked out here is one the edit applier agrees with.
enum IDEMultiBufferLines {
    /// The UTF-16 ranges of the lines of `units`, each with its line break. A text that ends with
    /// a break has no empty line after it here; an empty text has no lines.
    static func ranges(_ units: [UInt16]) -> [NSRange] {
        var result: [NSRange] = []
        let length = units.count
        var start = 0
        var index = 0
        while index < length {
            let unit = units[index]
            if unit == 0x0A {
                index += 1
                result.append(NSRange(location: start, length: index - start))
                start = index
            } else if unit == 0x0D {
                index += (index + 1 < length && units[index + 1] == 0x0A) ? 2 : 1
                result.append(NSRange(location: start, length: index - start))
                start = index
            } else {
                index += 1
            }
        }
        if start < length {
            result.append(NSRange(location: start, length: length - start))
        }
        return result
    }

    static func ranges(_ text: String) -> [NSRange] {
        ranges(Array(text.utf16))
    }

    static func isBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D
    }

    /// The length of `range` without its line break.
    static func contentLength(of range: NSRange, in units: [UInt16]) -> Int {
        var end = NSMaxRange(range)
        if end > range.location, units[end - 1] == 0x0A {
            end -= 1
        }
        if end > range.location, units[end - 1] == 0x0D {
            end -= 1
        }
        return end - range.location
    }

    static func endsWithBreak(_ text: String) -> Bool {
        guard let last = text.utf16.last else { return false }
        return isBreak(last)
    }

    /// The break the text ends its last line with, `\n` when it has none.
    static func lastBreak(of text: String) -> String {
        if text.hasSuffix("\r\n") { return "\r\n" }
        if text.hasSuffix("\r") { return "\r" }
        return "\n"
    }

    static func string(_ units: [UInt16], _ range: NSRange) -> String {
        String(decoding: units[range.location..<NSMaxRange(range)], as: UTF16.self)
    }
}

/// A place in a file a multibuffer should show: a search match, a usage, a problem.
struct IDEMultiBufferHit: Equatable, Sendable {
    enum Kind: Int, Equatable, Sendable {
        case match
        case error
        case warning
        case information
        // Appended, never reordered: a stored recipe holds the raw values.
        /// Lines a git change added.
        case added
        /// Lines a git change modified.
        case modified
        /// Where a git change removed lines.
        case deleted
    }

    let url: URL
    /// 0-based lines and UTF-16 columns, as `TextRange` has them.
    let startLine: Int
    let startColumn: Int
    let endLine: Int
    let endColumn: Int
    let kind: Kind
    var removal: IDEMultiBufferRemoval?

    init(url: URL, startLine: Int, startColumn: Int, endLine: Int, endColumn: Int, kind: Kind) {
        self.url = url
        self.startLine = startLine
        self.startColumn = startColumn
        self.endLine = max(endLine, startLine)
        self.endColumn = endColumn
        self.kind = kind
    }

    init(url: URL, range: EditorIntelligence.TextRange, kind: Kind) {
        self.init(
            url: url,
            startLine: range.start.line,
            startColumn: range.start.column,
            endLine: range.end.line,
            endColumn: range.end.column,
            kind: kind
        )
    }
}

extension IDEMultiBufferHit {
    /// The hits for the navigation targets in `locations` (Go to Implementation and the like):
    /// the ones that point into a file `isEditable` accepts, in order. `skipped` counts the rest
    /// (a folder, a package, a library's source or a decompiled class): excerpts are editable and
    /// written back to their files, so they only show what can be edited.
    static func hits(
        from locations: [Location],
        isEditable: (URL) -> Bool
    ) -> (hits: [IDEMultiBufferHit], skipped: Int) {
        var hits: [IDEMultiBufferHit] = []
        var skipped = 0
        for location in locations {
            guard location.target == .source, let url = location.url, isEditable(url) else {
                skipped += 1
                continue
            }
            hits.append(IDEMultiBufferHit(url: url, range: location.range, kind: .match))
        }
        return (hits, skipped)
    }
}

/// A span of an excerpt to mark, with its range in the excerpt's text.
struct IDEMultiBufferMark: Equatable, Sendable {
    let range: NSRange
    let kind: IDEMultiBufferHit.Kind
}

/// A run of whole lines of one file, as a multibuffer shows it.
struct IDEMultiBufferExcerpt: Equatable, Sendable {
    let id: Int
    let url: URL
    /// The 0-based line of the file the excerpt starts at, as of the last load or save.
    var startLine: Int
    /// The lines as the file had them at the last load or save, line breaks included. Only the
    /// excerpt that reaches the end of a file can end without a break.
    var originalText: String
    /// The lines as the multibuffer shows them, edits included, in the same form as `originalText`.
    var text: String
    /// The places to mark, in `marksText`. They are drawn only while `text` is still `marksText`:
    /// after an edit they would point at the wrong characters.
    var marks: [IDEMultiBufferMark]
    var marksText: String

    var isDirty: Bool { text != originalText }

    /// The lines `originalText` covers.
    var originalLineCount: Int { IDEMultiBufferLines.ranges(originalText).count }

    /// The 0-based file line `originalText` ends on, as of the last load or save.
    var endLine: Int { startLine + max(1, originalLineCount) - 1 }

    /// The marks that still fit the text.
    var currentMarks: [IDEMultiBufferMark] { text == marksText ? marks : [] }
}

/// Turns hits into excerpts: a few lines around each hit, overlapping or touching runs of the
/// same file merged, files in the order their first hit came.
enum IDEMultiBufferBuilder {
    /// Lines shown above and below a hit.
    static let contextLines = 2

    static func excerpts(
        for hits: [IDEMultiBufferHit],
        context: Int = contextLines,
        firstID: Int = 0,
        text: (URL) -> String?
    ) -> [IDEMultiBufferExcerpt] {
        var order: [URL] = []
        var byFile: [URL: [IDEMultiBufferHit]] = [:]
        for hit in hits {
            let key = hit.url.standardizedFileURL
            if byFile[key] == nil { order.append(key) }
            byFile[key, default: []].append(hit)
        }
        var result: [IDEMultiBufferExcerpt] = []
        var nextID = firstID
        for url in order {
            guard let source = text(url) else { continue }
            let units = Array(source.utf16)
            let lines = IDEMultiBufferLines.ranges(units)
            guard !lines.isEmpty else { continue }
            let last = lines.count - 1
            let fileHits = (byFile[url] ?? []).sorted {
                ($0.startLine, $0.startColumn) < ($1.startLine, $1.startColumn)
            }
            var windows: [(lower: Int, upper: Int, hits: [IDEMultiBufferHit])] = []
            for hit in fileHits {
                let start = min(max(0, hit.startLine), last)
                let end = min(max(start, hit.endLine), last)
                let lower = max(0, start - context)
                let upper = min(last, end + context)
                if let current = windows.last, lower <= current.upper + 1 {
                    windows[windows.count - 1].upper = max(current.upper, upper)
                    windows[windows.count - 1].hits.append(hit)
                } else {
                    windows.append((lower, upper, [hit]))
                }
            }
            for window in windows {
                let from = lines[window.lower].location
                let to = NSMaxRange(lines[window.upper])
                let body = IDEMultiBufferLines.string(units, NSRange(location: from, length: to - from))
                // A file that already holds the header marker cannot be told apart from a header.
                guard !body.contains(IDEMultiBufferLayout.marker) else { continue }
                var marks: [IDEMultiBufferMark] = []
                for hit in window.hits {
                    if let range = markRange(of: hit, lines: lines, units: units, window: (window.lower, window.upper)) {
                        marks.append(IDEMultiBufferMark(range: range, kind: hit.kind))
                    }
                }
                result.append(IDEMultiBufferExcerpt(
                    id: nextID,
                    url: url,
                    startLine: window.lower,
                    originalText: body,
                    text: body,
                    marks: marks,
                    marksText: body
                ))
                nextID += 1
            }
        }
        return result
    }

    /// The hit's range inside its window's text. An empty range (a problem at the end of a line)
    /// marks the character before it, so it can still be seen.
    static func markRange(
        of hit: IDEMultiBufferHit,
        lines: [NSRange],
        units: [UInt16],
        window: (lower: Int, upper: Int)
    ) -> NSRange? {
        let base = lines[window.lower].location
        let startLine = min(max(hit.startLine, window.lower), window.upper)
        let startLength = IDEMultiBufferLines.contentLength(of: lines[startLine], in: units)
        let lineStart = lines[startLine].location - base
        let start = lineStart + min(max(0, hit.startColumn), startLength)
        var end: Int
        if hit.endLine > window.upper {
            end = lines[window.upper].location - base
                + IDEMultiBufferLines.contentLength(of: lines[window.upper], in: units)
        } else {
            let endLine = max(startLine, hit.endLine)
            let endLength = IDEMultiBufferLines.contentLength(of: lines[endLine], in: units)
            end = lines[endLine].location - base + min(max(0, hit.endColumn), endLength)
        }
        if end <= start {
            if start < lineStart + startLength {
                end = start + 1
            } else if start > lineStart {
                return NSRange(location: start - 1, length: 1)
            } else {
                return nil
            }
        }
        return NSRange(location: start, length: end - start)
    }
}

/// The text a multibuffer edits: each excerpt is a header line (the file and where it starts)
/// followed by the excerpt's lines. A header line begins with `headerPrefix` and the marker;
/// that is how `bodies(in:)` finds the excerpts again after the user edited the text.
struct IDEMultiBufferLayout: Equatable {
    /// INVISIBLE SEPARATOR: never typed, and refused by `allowsEdit`, so a line that starts with
    /// it (after the prefix) is a header.
    static let marker: Character = "\u{2063}"

    let text: String
    let headerPrefix: String
    /// The 0-based row of each excerpt's header.
    let headerRows: [Int]
    /// For each row of `text`: the 1-based file line it shows, nil on a header.
    let sourceLines: [Int?]
    /// For each row of `text`: the index of the excerpt it belongs to.
    let rowExcerpts: [Int]
    /// The marks of unedited excerpts, with ranges in `text`.
    let marks: [IDEMultiBufferMark]
    /// UTF-16 offset of each excerpt's first body character in `text`.
    let bodyStarts: [Int]
    /// Each excerpt's body in `text`, the line break the display adds included.
    let bodyRanges: [NSRange]

    /// - Parameters:
    ///   - titles: the header text of each excerpt (the file's path and line).
    ///   - headerPrefix: what a header line starts with before the marker: the language's line
    ///     comment and a space when all excerpts share a language, so the headers do not upset its
    ///     syntax highlighting; empty otherwise.
    init(excerpts: [IDEMultiBufferExcerpt], titles: [String], headerPrefix: String) {
        var text = ""
        var utf16Count = 0
        var headerRows: [Int] = []
        var sourceLines: [Int?] = []
        var rowExcerpts: [Int] = []
        var marks: [IDEMultiBufferMark] = []
        var bodyStarts: [Int] = []
        var bodyRanges: [NSRange] = []
        for (index, excerpt) in excerpts.enumerated() {
            let title = index < titles.count ? titles[index] : excerpt.url.lastPathComponent
            let header = Self.headerLine(title: title, prefix: headerPrefix)
            headerRows.append(sourceLines.count)
            sourceLines.append(nil)
            rowExcerpts.append(index)
            text += header
            utf16Count += header.utf16.count
            bodyStarts.append(utf16Count)
            let body = Self.displayBody(excerpt.text)
            for (row, _) in IDEMultiBufferLines.ranges(body).enumerated() {
                sourceLines.append(excerpt.startLine + row + 1)
                rowExcerpts.append(index)
            }
            for mark in excerpt.currentMarks {
                marks.append(IDEMultiBufferMark(
                    range: NSRange(location: utf16Count + mark.range.location, length: mark.range.length),
                    kind: mark.kind
                ))
            }
            text += body
            bodyRanges.append(NSRange(location: utf16Count, length: body.utf16.count))
            utf16Count += body.utf16.count
        }
        self.text = text
        self.headerPrefix = headerPrefix
        self.headerRows = headerRows
        self.sourceLines = sourceLines
        self.rowExcerpts = rowExcerpts
        self.marks = marks
        self.bodyStarts = bodyStarts
        self.bodyRanges = bodyRanges
    }

    static func headerLine(title: String, prefix: String) -> String {
        let flat = title.components(separatedBy: CharacterSet.newlines).joined(separator: " ")
            .replacingOccurrences(of: String(marker), with: "")
        return prefix + String(marker) + " " + flat + "\n"
    }

    /// An excerpt's text as the multibuffer shows it: ending with a line break, so the next header
    /// starts a line, unless it is empty.
    static func displayBody(_ text: String) -> String {
        text.isEmpty || IDEMultiBufferLines.endsWithBreak(text) ? text : text + "\n"
    }

    /// The text of each excerpt, read back from an edited multibuffer text, in the form
    /// `originalTexts` have: an excerpt that ended without a break drops the one the display
    /// added, one that ended with a break keeps one. Nil when the text does not hold exactly
    /// `originalTexts.count` headers or has text before the first one.
    static func bodies(in text: String, headerPrefix: String, originalTexts: [String]) -> [String]? {
        let units = Array(text.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        let headerStart = headerPrefix + String(marker)
        var bodies: [String] = []
        var bodyStart: Int?
        for line in lines {
            let content = IDEMultiBufferLines.string(units, line)
            guard content.hasPrefix(headerStart) else { continue }
            if let bodyStart {
                bodies.append(IDEMultiBufferLines.string(units, NSRange(location: bodyStart, length: line.location - bodyStart)))
            } else if line.location != 0 {
                return nil
            }
            bodyStart = NSMaxRange(line)
        }
        guard let bodyStart else { return originalTexts.isEmpty && text.isEmpty ? [] : nil }
        bodies.append(IDEMultiBufferLines.string(units, NSRange(location: bodyStart, length: units.count - bodyStart)))
        guard bodies.count == originalTexts.count else { return nil }
        return zip(bodies, originalTexts).map { normalized($0, like: $1) }
    }

    /// `body` in the shape of `original`: the break at its end matches.
    static func normalized(_ body: String, like original: String) -> String {
        guard !body.isEmpty else { return body }
        let originalEndsWithBreak = IDEMultiBufferLines.endsWithBreak(original)
        let bodyEndsWithBreak = IDEMultiBufferLines.endsWithBreak(body)
        if originalEndsWithBreak, !bodyEndsWithBreak {
            return body + IDEMultiBufferLines.lastBreak(of: original)
        }
        if !originalEndsWithBreak, bodyEndsWithBreak {
            if body.hasSuffix("\r\n") { return String(body.dropLast(1)) }
            return String(body.dropLast())
        }
        return body
    }

    /// Whether replacing `range` with `replacement` keeps every header whole, at the start of its
    /// line and after the first character of the text. `snippet` is the text of the lines the edit
    /// touches, starting at the UTF-16 offset `snippetStart` (the start of the line `range` starts in).
    /// Reading only those lines keeps the check as cheap as the edit.
    static func allowsEdit(
        range: NSRange,
        replacement: String,
        snippet: String,
        snippetStart: Int,
        headerPrefix: String
    ) -> Bool {
        if replacement.contains(marker) { return false }
        let units = Array(snippet.utf16)
        let headerStart = headerPrefix + String(marker)
        let editStart = range.location
        let editEnd = NSMaxRange(range)
        for line in IDEMultiBufferLines.ranges(units) {
            guard IDEMultiBufferLines.string(units, line).hasPrefix(headerStart) else { continue }
            let start = snippetStart + line.location
            let end = start + line.length
            // Inside the header or across it, its line break included.
            if editStart < end, editEnd > start { return false }
            if range.length == 0, editStart > start, editStart < end { return false }
            guard editEnd == start else { continue }
            // Right before the header: nothing may go above the first one, and what comes before
            // a header must still end a line.
            if start == 0 { return false }
            let before: UInt16
            if let last = replacement.utf16.last {
                before = last
            } else if editStart - 1 >= snippetStart {
                before = units[editStart - 1 - snippetStart]
            } else {
                // The edit starts a line: the character before it is the previous line's break.
                before = 0x0A
            }
            guard IDEMultiBufferLines.isBreak(before) else { return false }
        }
        return true
    }
}

/// Writing an edited excerpt back to its file.
enum IDEMultiBufferSave {
    /// The 0-based line `original` starts at in `source`: `near` when the lines are still there,
    /// else the only other line they start at. Nil when they are gone or appear more than once.
    static func locate(_ original: String, near: Int, in source: String) -> Int? {
        let units = Array(source.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        let wanted = Array(original.utf16)
        let count = IDEMultiBufferLines.ranges(wanted).count
        if count == 0 {
            return near <= lines.count ? near : nil
        }
        func matches(at line: Int) -> Bool {
            guard line >= 0, line + count <= lines.count else { return false }
            let from = lines[line].location
            let to = NSMaxRange(lines[line + count - 1])
            guard to - from == wanted.count else { return false }
            return units[from..<to].elementsEqual(wanted)
        }
        if matches(at: near) { return near }
        var found: Int?
        for line in 0..<lines.count where matches(at: line) {
            if found != nil { return nil }
            found = line
        }
        return found
    }

    /// The edit that replaces `excerpt`'s original lines with its text, its lines found at `line`
    /// of `source`.
    static func edit(for excerpt: IDEMultiBufferExcerpt, at line: Int, in source: String) -> EditorIntelligence.TextEdit? {
        let units = Array(source.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        let count = excerpt.originalLineCount
        guard line >= 0, line + count <= lines.count || (count == 0 && line <= lines.count) else { return nil }
        let startOffset = line < lines.count ? lines[line].location : units.count
        let start = TextPosition(line: line, column: 0, utf16Offset: startOffset)
        let end: TextPosition
        if count == 0 {
            end = start
        } else {
            let lastLine = lines[line + count - 1]
            let endOffset = NSMaxRange(lastLine)
            if IDEMultiBufferLines.endsWithBreak(excerpt.originalText) {
                end = TextPosition(line: line + count, column: 0, utf16Offset: endOffset)
            } else {
                let column = IDEMultiBufferLines.contentLength(of: lastLine, in: units)
                end = TextPosition(line: line + count - 1, column: column, utf16Offset: endOffset)
            }
        }
        return EditorIntelligence.TextEdit(range: EditorIntelligence.TextRange(start: start, end: end), replacement: excerpt.text)
    }

    /// What saving did to an excerpt's place: excerpts after it in the same file move by the
    /// difference in line count.
    static func lineDelta(of excerpt: IDEMultiBufferExcerpt) -> Int {
        IDEMultiBufferLines.ranges(excerpt.text).count - excerpt.originalLineCount
    }
}

/// The line comment a language starts a header with, so a header reads as a comment to the
/// highlighter. Nil for languages without one: their multibuffer is shown as plain text.
enum IDEMultiBufferHeaderComment {
    static func prefix(forLanguageIdentifier identifier: String) -> String? {
        switch identifier {
        case "swift", "java", "kotlin", "groovy", "javascript", "typescript", "jsx", "tsx", "c", "cpp",
             "csharp", "go", "rust", "scala", "dart", "php", "zig", "scss":
            return "// "
        case "python", "ruby", "shell", "r", "yaml", "toml", "properties", "terraform", "gitignore", "graphql":
            return "# "
        case "sql", "lua":
            return "-- "
        default:
            return nil
        }
    }
}

/// Showing more of a file around an excerpt (Zed's "expand excerpt").
enum IDEMultiBufferExpansion {
    /// Lines added on each side by one expansion.
    static let step = 5

    /// `excerpts` with the excerpt at `index` grown by up to `up` lines above and `down` below,
    /// read from `source` (its file as it is now). It stops at the file's ends and at the
    /// neighbouring excerpts of the same file, and merges with a neighbour it comes to touch.
    /// Edits made in the excerpt are kept. Nil when nothing could be added: the excerpt's lines
    /// are no longer in the file, it already reaches as far as it can, or (below) its text no
    /// longer ends with a line break.
    static func expand(
        _ excerpts: [IDEMultiBufferExcerpt],
        at index: Int,
        up: Int,
        down: Int,
        source: String
    ) -> (excerpts: [IDEMultiBufferExcerpt], index: Int, prefix: String, suffix: String)? {
        guard excerpts.indices.contains(index), up > 0 || down > 0 else { return nil }
        let excerpt = excerpts[index]
        guard !excerpt.originalText.isEmpty,
              let first = IDEMultiBufferSave.locate(excerpt.originalText, near: excerpt.startLine, in: source) else {
            return nil
        }
        let units = Array(source.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        let last = first + max(1, excerpt.originalLineCount) - 1
        guard last < lines.count else { return nil }
        let previous = index > 0 && excerpts[index - 1].url == excerpt.url ? excerpts[index - 1] : nil
        let next = index + 1 < excerpts.count && excerpts[index + 1].url == excerpt.url ? excerpts[index + 1] : nil
        let floor = previous.map { $0.endLine + 1 } ?? 0
        let ceiling = next.map { $0.startLine - 1 } ?? (lines.count - 1)
        let lower = first - min(max(0, up), max(0, first - floor))
        // Lines below can only follow a text that still ends its last line.
        let canGrowDown = IDEMultiBufferLines.endsWithBreak(excerpt.originalText)
            && IDEMultiBufferLines.endsWithBreak(excerpt.text)
        let upper = canGrowDown ? last + min(max(0, down), max(0, ceiling - last)) : last
        let mergesPrevious = previous != nil && up > 0 && lower == floor && lower <= first
        let mergesNext = next != nil && down > 0 && canGrowDown && upper == ceiling
        guard lower < first || upper > last || mergesPrevious || mergesNext else { return nil }
        let prefixRange = NSRange(location: lines[lower].location, length: lines[first].location - lines[lower].location)
        let suffixStart = NSMaxRange(lines[last])
        let suffixRange = NSRange(location: suffixStart, length: NSMaxRange(lines[upper]) - suffixStart)
        let prefix = IDEMultiBufferLines.string(units, prefixRange)
        let suffix = IDEMultiBufferLines.string(units, suffixRange)
        guard !prefix.contains(IDEMultiBufferLayout.marker), !suffix.contains(IDEMultiBufferLayout.marker) else { return nil }
        var grown = excerpt
        grown.startLine = lower
        grown.originalText = prefix + excerpt.originalText + suffix
        grown.text = prefix + excerpt.text + suffix
        grown.marksText = prefix + excerpt.marksText + suffix
        let shift = prefix.utf16.count
        grown.marks = excerpt.marks.map {
            IDEMultiBufferMark(range: NSRange(location: $0.range.location + shift, length: $0.range.length), kind: $0.kind)
        }
        var result = excerpts
        result[index] = grown
        var resultIndex = index
        if mergesNext, let next, let merged = merge(grown, next) {
            result[index] = merged
            result.remove(at: index + 1)
        }
        if mergesPrevious, let previous, let merged = merge(previous, result[index]) {
            result[index - 1] = merged
            result.remove(at: index)
            resultIndex = index - 1
        }
        return (result, resultIndex, prefix, suffix)
    }

    /// One excerpt holding `first` and then `second`, which starts on the line after it. Nil when
    /// `first` no longer ends with a line break, so the two would run into one line.
    static func merge(_ first: IDEMultiBufferExcerpt, _ second: IDEMultiBufferExcerpt) -> IDEMultiBufferExcerpt? {
        guard first.url == second.url,
              IDEMultiBufferLines.endsWithBreak(first.originalText),
              IDEMultiBufferLines.endsWithBreak(first.text) else { return nil }
        let shift = first.marksText.utf16.count
        return IDEMultiBufferExcerpt(
            id: first.id,
            url: first.url,
            startLine: first.startLine,
            originalText: first.originalText + second.originalText,
            text: first.text + second.text,
            marks: first.marks + second.marks.map {
                IDEMultiBufferMark(range: NSRange(location: $0.range.location + shift, length: $0.range.length), kind: $0.kind)
            },
            marksText: first.marksText + second.marksText
        )
    }
}
