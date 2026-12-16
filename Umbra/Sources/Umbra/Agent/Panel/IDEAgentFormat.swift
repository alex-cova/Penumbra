import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI

enum IDEAgentFormat {
    /// "1.2K" for 1_234; whole numbers below a thousand.
    static func tokens(_ count: Int) -> String {
        count < 1_000 ? "\(count)" : String(format: "%.1fK", Double(count) / 1_000)
    }

    /// A user's message as typed, with a leading `/command` in bold and `@file` mentions marked. A Markdown
    /// link to a project file (`[Plan](docs/PLAN.md)`, `isProjectFile` says it exists) shows as its label and
    /// is a link, so it reads as the same button as in a reply; nothing else of the text is interpreted.
    static func userMessage(_ original: String, isProjectFile: (String) -> Bool = { _ in false }) -> AttributedString {
        var text = ""
        var links: [(range: NSRange, url: URL)] = []
        var cursor = original.startIndex
        for match in markdownLinkPattern.matches(in: original, range: NSRange(original.startIndex..., in: original)) {
            guard let whole = Range(match.range, in: original), let label = Range(match.range(at: 1), in: original),
                  let destination = Range(match.range(at: 2), in: original),
                  let url = URL(string: String(original[destination])),
                  let reference = IDEAgentFileLinks.markdownReference(from: url), isProjectFile(reference.path)
            else { continue }
            text += original[cursor..<whole.lowerBound]
            let start = text.utf16.count
            text += original[label]
            links.append((NSRange(location: start, length: text.utf16.count - start), url))
            cursor = whole.upperBound
        }
        text += original[cursor...]

        var result = AttributedString(text)
        func range(_ range: NSRange) -> Range<AttributedString.Index>? {
            guard let swiftRange = Range(range, in: text), let lower = AttributedString.Index(swiftRange.lowerBound, within: result),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: result)
            else { return nil }
            return lower..<upper
        }
        func mark(_ nsRange: NSRange) {
            if let range = range(nsRange) { result[range].foregroundColor = IDEAppearance.ColorToken.accent }
        }
        if text.hasPrefix("/"), let end = text.firstIndex(where: \.isWhitespace) ?? Optional(text.endIndex) {
            mark(NSRange(text.startIndex..<end, in: text))
        }
        for token in IDEAgentMentionToken.scan(text) { mark(token.range) }
        for link in links {
            if let range = range(link.range) { result[range].link = link.url }
        }
        return result
    }

    /// `[label](destination)`: no nesting, no spaces in the destination.
    private static let markdownLinkPattern: NSRegularExpression = {
        do {
            return try NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\(([^()\s]+)\)"#)
        } catch {
            fatalError("invalid markdown link pattern: \(error)")
        }
    }()

    /// Inline Markdown with line breaks kept; plain text if it doesn't parse.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
