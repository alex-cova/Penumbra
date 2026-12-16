import Foundation

/// The Markdown blocks of a message that is still arriving. It draws what has arrived as Markdown, so the
/// blocks keep their identity when the message completes and nothing moves under the reader, with one
/// exception: lines that might be part of a table are held back until they can be told apart from prose.
///
/// - A last line that has not ended yet and holds a `|` is a table row (or header) in the making: it is
///   left out until its line break arrives, so a row never shows as raw pipes or with the wrong cells.
/// - A paragraph that ends in a line with a `|` may be a table's header waiting for its delimiter row: that
///   line is left out too. A table appears once its header and delimiter row are complete, and its rows as
///   each one ends.
///
/// A message that finishes with such a line shows it (`parse` of the whole text), so nothing is lost.
enum IDEAgentStreamingMarkdown {
    static func parse(_ text: String) -> [IDEAgentMarkdownBlock] {
        var blocks = IDEAgentMarkdown.parse(withoutUnfinishedPipeLine(text))
        if case .paragraph(let paragraph)? = blocks.last {
            var lines = paragraph.components(separatedBy: "\n")
            if let last = lines.last, last.contains("|") {
                lines.removeLast()
                blocks.removeLast()
                if !lines.isEmpty { blocks.append(.paragraph(lines.joined(separator: "\n"))) }
            }
        }
        return blocks
    }

    /// `text` without its last line when that line has not ended and holds a pipe.
    static func withoutUnfinishedPipeLine(_ text: String) -> String {
        if text.hasSuffix("\n") {
            return text
        }
        // One line so far: the whole text is that unfinished line.
        guard let lastBreak = text.lastIndex(of: "\n") else {
            return text.contains("|") ? "" : text
        }
        let tail = text[text.index(after: lastBreak)...]
        return tail.contains("|") ? String(text[...lastBreak]) : text
    }
}
