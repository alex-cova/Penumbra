import Foundation

/// Re-indents multi-line pasted text to the indentation of the line it lands on.
///
/// The block's own indentation is removed (the smallest indentation among its lines) and every line after the
/// first receives the target indentation. When the first line has no indentation of its own the text was most
/// likely copied from the middle of a line, so nothing is removed and the lines keep their relative indentation.
enum PasteReindenter {
    /// Returns `text` unchanged when there is nothing to do.
    static func reindent(_ text: String, targetIndent: String, tabWidth: Int, lineBreak: String) -> String {
        guard text.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) else { return text }
        // Split on every line-break kind, remembering the original separators.
        var lines: [Substring] = []
        var separators: [Substring] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "\n" || character == "\r" || character == "\r\n" {
                lines.append(text[start ..< index])
                let next = text.index(after: index)
                separators.append(text[index ..< next])
                start = next
                index = next
            } else {
                index = text.index(after: index)
            }
        }
        lines.append(text[start...])

        func indentWidth(_ line: Substring) -> Int {
            line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? tabWidth : 1) }
        }
        func isBlank(_ line: Substring) -> Bool { line.allSatisfy { $0 == " " || $0 == "\t" } }

        let firstHasIndent = !lines[0].isEmpty && indentWidth(lines[0]) > 0
        let measured = firstHasIndent ? lines : Array(lines.dropFirst())
        let strip = measured.filter { !isBlank($0) }.map(indentWidth).min() ?? 0

        func stripped(_ line: Substring) -> Substring {
            var removed = 0
            var rest = line
            while removed < strip, let first = rest.first, first == " " || first == "\t" {
                removed += first == "\t" ? tabWidth : 1
                rest = rest.dropFirst()
            }
            return rest
        }

        var result = ""
        for (offset, line) in lines.enumerated() {
            if offset == 0 {
                result += firstHasIndent ? String(stripped(line)) : String(line)
            } else {
                result += String(separators[offset - 1])
                let body = stripped(line)
                result += isBlank(line) ? "" : targetIndent + body
            }
        }
        return result
    }
}
