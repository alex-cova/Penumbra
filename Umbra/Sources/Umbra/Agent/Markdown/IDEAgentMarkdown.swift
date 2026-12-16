import Foundation

/// A transcript's Markdown, split into the blocks a view draws. Inline styling (bold, code, links)
/// stays in the text and is drawn by `AttributedString(markdown:)`; this only finds the blocks.
enum IDEAgentMarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// `marker` is `•` for a bullet, or the number as written (`1.`).
    case listItem(marker: String, indent: Int, text: String)
    case quote(String)
    case code(language: String?, text: String)
    case rule
    case table(IDEAgentMarkdownTable)
}

/// A GitHub-style table: a header, a delimiter row that says how each column aligns, and body rows.
/// Cells keep their inline Markdown; `source` is the lines as written, so Copy reproduces them.
struct IDEAgentMarkdownTable: Equatable {
    enum Alignment: Equatable {
        /// No colon in the delimiter row: text reads leading, a column of numbers reads trailing.
        case unset, leading, center, trailing
    }

    var header: [String]
    var alignments: [Alignment]
    /// Every row has exactly `header.count` cells: short rows are padded, long ones cut.
    var rows: [[String]]
    var source: String

    var columnCount: Int { header.count }
}

enum IDEAgentMarkdown {
    static func parse(_ text: String) -> [IDEAgentMarkdownBlock] {
        let lines = text.replacing("\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [IDEAgentMarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var index = 0

        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        func flushQuote() {
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))) }
            quote = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fenceMarker(trimmed) {
                flushParagraph()
                flushQuote()
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    body.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language, text: body.joined(separator: "\n")))
                index += 1  // the closing fence, or past the end
                continue
            }

            // A drawn diagram or tree the model did not fence: monospaced, so its columns line up.
            if !trimmed.hasPrefix(">"), let end = drawingEnd(in: lines, at: index) {
                flushParagraph()
                flushQuote()
                blocks.append(.code(language: nil, text: lines[index..<end].joined(separator: "\n")))
                index = end
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var content = trimmed.dropFirst()
                if content.hasPrefix(" ") { content = content.dropFirst() }
                quote.append(String(content))
                index += 1
                continue
            }
            flushQuote()

            if trimmed.isEmpty {
                flushParagraph()
            } else if let heading = heading(trimmed) {
                flushParagraph()
                blocks.append(heading)
            } else if isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
            } else if let item = listItem(line) {
                flushParagraph()
                blocks.append(item)
            } else if let parsed = table(in: lines, at: index) {
                flushParagraph()
                blocks.append(.table(parsed.table))
                index = parsed.next
                continue
            } else {
                paragraph.append(line.trimmingCharacters(in: .newlines))
            }
            index += 1
        }
        flushParagraph()
        flushQuote()
        return blocks
    }

    // MARK: - Drawings

    /// Box-drawing characters (`┌─┐│└┘├┬┼`…): the strokes of a diagram or a directory tree.
    private static func isBoxDrawing(_ character: Character) -> Bool {
        character.unicodeScalars.contains { (0x2500...0x257F).contains($0.value) }
    }

    private static func boxCount(_ line: String) -> Int { line.reduce(0) { $0 + (isBoxDrawing($1) ? 1 : 0) } }

    /// A line of only arrowheads and pipes, which joins two boxes in a diagram (`▼`, `v`, `↓`).
    private static func isConnector(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " && $0 != "\t" }
        return !marks.isEmpty && marks.count <= 8 && marks.allSatisfy { "▼▲▶◀►◄↓↑←→|vV^".contains($0) }
    }

    /// The line after a drawing that starts at `start`, or nil when no drawing starts there. A drawing is
    /// consecutive lines with box-drawing characters (and connector lines between them): two lines or more,
    /// or one line with several strokes, so a stray `│` in prose stays prose. Indentation is kept.
    private static func drawingEnd(in lines: [String], at start: Int) -> Int? {
        guard boxCount(lines[start]) > 0 else {
            return nil
        }
        var end = start + 1
        var strokes = boxCount(lines[start])
        while end < lines.count {
            let count = boxCount(lines[end])
            if count > 0 {
                strokes += count
                end += 1
            } else if isConnector(lines[end]), end + 1 < lines.count, boxCount(lines[end + 1]) > 0 {
                end += 1
            } else {
                break
            }
        }
        return end - start >= 2 || strokes >= 3 ? end : nil
    }

    private static func fenceMarker(_ trimmed: String) -> String? {
        for fence in ["```", "~~~"] where trimmed.hasPrefix(fence) { return fence }
        return nil
    }

    private static func heading(_ trimmed: String) -> IDEAgentMarkdownBlock? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else {
            return nil
        }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.hasPrefix(" ") else {
            return nil
        }
        return .heading(level: hashes.count, text: rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let characters = Set(trimmed.filter { $0 != " " })
        return trimmed.filter { $0 != " " }.count >= 3 && characters.count == 1 && ["-", "*", "_"].contains(characters.first!)
    }

    private static func listItem(_ line: String) -> IDEAgentMarkdownBlock? {
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        let indent = leading.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let rest = line.dropFirst(leading.count)
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            return .listItem(marker: "•", indent: indent, text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3, let punctuation = rest.dropFirst(digits.count).first, ".)".contains(punctuation),
           rest.dropFirst(digits.count + 1).first == " " {
            return .listItem(marker: "\(digits).", indent: indent, text: rest.dropFirst(digits.count + 2).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    // MARK: - Tables

    /// A table that starts at `start`: a header line with a pipe, then a delimiter row with as many cells,
    /// then body rows until a blank line, a line with no pipe, or the start of another block. Without the
    /// delimiter row the lines are prose, as on GitHub.
    private static func table(in lines: [String], at start: Int) -> (table: IDEAgentMarkdownTable, next: Int)? {
        guard start + 1 < lines.count else {
            return nil
        }
        let headerLine = lines[start].trimmingCharacters(in: .whitespaces)
        guard headerLine.contains("|") else {
            return nil
        }
        let header = cells(headerLine)
        guard let alignments = delimiterAlignments(lines[start + 1], columns: header.count) else {
            return nil
        }
        var rows: [[String]] = []
        var index = start + 2
        while index < lines.count {
            let row = lines[index].trimmingCharacters(in: .whitespaces)
            guard row.contains("|"), fenceMarker(row) == nil, !row.hasPrefix(">") else { break }
            var values = cells(row)
            if values.count > header.count { values = Array(values.prefix(header.count)) }
            while values.count < header.count { values.append("") }
            rows.append(values)
            index += 1
        }
        let source = lines[start..<index].joined(separator: "\n")
        return (IDEAgentMarkdownTable(header: header, alignments: alignments, rows: rows, source: source), index)
    }

    /// The alignment of each column when `line` is a delimiter row (`|:--|:-:|--:|`) of `columns` cells.
    private static func delimiterAlignments(_ line: String, columns: Int) -> [IDEAgentMarkdownTable.Alignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else {
            return nil
        }
        let parts = cells(trimmed)
        guard parts.count == columns else {
            return nil
        }
        var result: [IDEAgentMarkdownTable.Alignment] = []
        for part in parts {
            let leading = part.hasPrefix(":")
            let trailing = part.hasSuffix(":") && part.count > 1
            let dashes = part.dropFirst(leading ? 1 : 0).dropLast(trailing ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            result.append(leading && trailing ? .center : leading ? .leading : trailing ? .trailing : .unset)
        }
        return result
    }

    /// The cells of one row. The outer pipes are optional; a `|` splits unless it is escaped (`\|`, which
    /// reads as a plain pipe) or inside a code span, which models often leave unescaped.
    static func cells(_ row: String) -> [String] {
        var text = Substring(row.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("|") { text = text.dropFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text = text.dropLast() }
        var cells: [String] = []
        var current = ""
        var inCode = false
        var characters = text.makeIterator()
        while let character = characters.next() {
            if character == "\\" {
                // Peek: only an escaped pipe is consumed here; any other backslash stays for the inline parser.
                var rest = characters
                if rest.next() == "|" {
                    characters = rest
                    current.append("|")
                } else {
                    current.append(character)
                }
            } else if character == "`" {
                inCode.toggle()
                current.append(character)
            } else if character == "|", !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}
