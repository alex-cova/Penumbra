import Foundation

private func isBlank(_ character: Character) -> Bool { character == " " || character == "\t" }

/// Enter inside a `//`-style comment line starts the next line with the same marker (`//`, `///`, `//!`,
/// `#`, `--`) and the same spacing after it. The caret must be past the marker.
@MainActor
enum LineCommentEnterHandler {
    static func edit(for context: EnterContext, prefix: String) -> EnterEdit? {
        let indent = context.leadingWhitespace
        let before = context.textBeforeCaret
        guard before.hasPrefix(indent) else { return nil }
        var rest = before.dropFirst(indent.count)
        guard rest.hasPrefix(prefix) else { return nil }
        rest = rest.dropFirst(prefix.count)
        var marker = prefix
        if prefix == "//", let doc = rest.first, doc == "/" || doc == "!" {
            marker.append(doc)
            rest = rest.dropFirst()
        }
        let spacing = String(rest.prefix(while: isBlank))
        let range = NSRange(location: context.selectedRange.location,
                            length: context.selectedRange.length + context.leadingWhitespaceLengthAfterCaret)
        return EnterEdit(replacementRange: range, text: context.lineBreak + indent + marker + spacing)
    }
}

/// Enter on a Markdown list item or quote line continues it: `- `, `* `, `+ `, `1. ` (numbered on),
/// `- [ ] ` and `> `. Enter on an item with no text ends the list by removing the marker.
@MainActor
enum MarkdownListEnterHandler {
    private struct Marker {
        var next: String
        var length: Int
    }

    static func edit(for context: EnterContext) -> EnterEdit? {
        let indent = context.leadingWhitespace
        let before = context.textBeforeCaret
        guard before.hasPrefix(indent) else { return nil }
        let line = before.dropFirst(indent.count)
        guard let (marker, content) = parse(line) else { return nil }
        // The caret must be after the marker, which `parse` guarantees by reading only text before it.
        if context.enclosingSyntaxNodes.contains(where: { $0.type.contains("code_block") || $0.type.contains("code_fence") }) {
            return nil
        }
        let afterIsBlank = context.textAfterCaret.allSatisfy(isBlank)
        if content.allSatisfy(isBlank), afterIsBlank, context.selectedRange.length == 0 {
            // An empty item ends the list: the marker goes and no line break is added.
            let lineStart = context.selectedRange.location - before.utf16.count
            let length = before.utf16.count + context.textAfterCaret.utf16.count
            return EnterEdit(replacementRange: NSRange(location: lineStart, length: length), text: "")
        }
        let range = NSRange(location: context.selectedRange.location,
                            length: context.selectedRange.length + context.leadingWhitespaceLengthAfterCaret)
        return EnterEdit(replacementRange: range, text: context.lineBreak + indent + marker.next)
    }

    /// The marker at the start of `line` (indentation already removed) and the text after it.
    private static func parse(_ line: Substring) -> (Marker, Substring)? {
        var rest = line
        // Quote: one or more `>` each with an optional space.
        var quote = ""
        while rest.first == ">" {
            quote.append(">")
            rest = rest.dropFirst()
            if rest.first == " " {
                quote.append(" ")
                rest = rest.dropFirst()
            }
        }
        if !quote.isEmpty {
            return (Marker(next: quote, length: quote.count), rest)
        }
        var next: String
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            next = "\(first) "
            rest = rest.dropFirst(2)
        } else {
            let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
            guard (1 ... 9).contains(digits.count), let number = Int(digits) else { return nil }
            let afterDigits = rest.dropFirst(digits.count)
            guard let delimiter = afterDigits.first, delimiter == "." || delimiter == ")",
                  afterDigits.dropFirst().first == " " else { return nil }
            next = "\(number + 1)\(delimiter) "
            rest = afterDigits.dropFirst(2)
        }
        for box in ["[ ] ", "[x] ", "[X] "] where rest.hasPrefix(box) {
            next += "[ ] "
            rest = rest.dropFirst(box.count)
            break
        }
        return (Marker(next: next, length: line.count - rest.count), rest)
    }
}
