import Foundation

/// Decides what Enter inserts: runs host and built-in ``EnterHandlerDelegate``-style handlers, then
/// falls back to computing the new line's indentation.
@MainActor
struct EnterController {
    /// Upper bound on how far back structure-aware indentation scans, in UTF-16 units. Only the
    /// innermost unclosed bracket and the current statement affect the result, so a window of 8K
    /// units (a hundred-plus lines) covers every realistic case while keeping Enter latency flat
    /// with file size: mid-file Enter on a 20k-line file regressed to ~20 ms with a 256K window.
    /// Past the window the provider reports truncation and Enter falls back to the current line's
    /// indent, which is exactly right for straight-line code (the common truncated case).
    static let maximumScanLength = 8_192

    let stringView: StringView
    let lineManager: LineManager
    let languageMode: InternalLanguageMode
    let indentStrategy: IndentStrategy
    let hostDelegates: [EnterHandlerDelegate]
    /// Adds a `}` when Enter follows a `{` that nothing closes.
    var insertsClosingBrace = false
    /// Enter inside a line comment starts the next line with the same comment marker.
    var continuesLineComments = false
    /// Enter on a Markdown list item or quote continues it.
    var continuesMarkdownLists = false

    /// Returns the edit for pressing Enter with `range` selected, or `nil` if the position is invalid.
    func makeEdit(in range: NSRange, lineEnding: LineEnding) -> EnterEdit? {
        guard let startPosition = lineManager.linePosition(at: range.lowerBound),
              let endPosition = lineManager.linePosition(at: range.upperBound) else {
            return nil
        }
        let context = makeContext(range: range, lineEnding: lineEnding, startPosition: startPosition)
        for delegate in hostDelegates {
            if let edit = delegate.enterEdit(for: context) {
                return edit
            }
        }
        if let edit = BlockCommentEnterHandler.edit(for: context) {
            return edit
        }
        if let edit = StringLiteralEnterHandler.edit(for: context) {
            return edit
        }
        if continuesMarkdownLists, let edit = MarkdownListEnterHandler.edit(for: context) {
            return edit
        }
        if continuesLineComments, let prefix = languageMode.lineCommentPrefix,
           let edit = LineCommentEnterHandler.edit(for: context, prefix: prefix) {
            return edit
        }
        if insertsClosingBrace {
            let stringView = self.stringView
            let caret = range.upperBound
            let edit = EnterAfterUnmatchedBraceHandler.edit(for: context) { length in
                let available = max(0, stringView.length - caret)
                let count = min(length, available)
                let text = stringView.substring(in: NSRange(location: caret, length: count)) ?? ""
                return (text, count == available)
            }
            if let edit {
                return edit
            }
        }
        if !languageMode.hasIndentationScopes || context.usesSmartIndent,
           let edit = EnterBetweenBracesHandler.edit(for: context) {
            return edit
        }
        return indentedLineBreak(context: context, startPosition: startPosition, endPosition: endPosition, lineEnding: lineEnding)
    }

    private func indentedLineBreak(context: EnterContext,
                                   startPosition: LinePosition,
                                   endPosition: LinePosition,
                                   lineEnding: LineEnding) -> EnterEdit {
        let range = context.selectedRange
        let symbol = lineEnding.symbol
        if !context.usesSmartIndent && languageMode.hasIndentationScopes {
            let strategy = languageMode.strategyForInsertingLineBreak(from: startPosition, to: endPosition, using: indentStrategy)
            if strategy.insertExtraLineBreak {
                // Inserting a line break enters a new indentation level: add a second line break and
                // leave the caret on the new, indented line.
                let firstLine = symbol + indentStrategy.string(indentLevel: strategy.indentLevel)
                let secondLine = symbol + indentStrategy.string(indentLevel: strategy.indentLevel - 1)
                return EnterEdit(replacementRange: range, text: firstLine + secondLine, caretOffset: firstLine.utf16.count)
            }
            return EnterEdit(replacementRange: range, text: symbol + indentStrategy.string(indentLevel: strategy.indentLevel))
        }
        let indent = context.indentString(textAfterCaret: context.textAfterCaret)
        let extended = NSRange(location: range.location, length: range.length + context.leadingWhitespaceLengthAfterCaret)
        return EnterEdit(replacementRange: extended, text: symbol + indent)
    }

    private func makeContext(range: NSRange, lineEnding: LineEnding, startPosition: LinePosition) -> EnterContext {
        let startLine = lineManager.line(atRow: startPosition.row)
        let endLine = lineManager.line(atRow: lineManager.linePosition(at: range.upperBound)?.row ?? startPosition.row)
        let beforeRange = NSRange(location: startLine.location, length: max(0, range.lowerBound - startLine.location))
        let afterLength = max(0, endLine.location + endLine.data.length - range.upperBound)
        let before = stringView.substring(in: beforeRange) ?? ""
        let after = stringView.substring(in: NSRange(location: range.upperBound, length: afterLength)) ?? ""
        let fullLine = stringView.substring(in: NSRange(location: startLine.location, length: startLine.data.length)) ?? before
        let leadingWhitespace = String(fullLine.prefix { $0 == " " || $0 == "\t" })

        let behavior = languageMode.enterBehavior
        let smart = behavior?.cStyleIndent == true
        let lineManager = self.lineManager
        let stringView = self.stringView
        let indentStrategy = self.indentStrategy
        let languageMode = self.languageMode
        let scanStart = scanStartLocation(for: range.lowerBound)
        let row = startPosition.row

        let indentProvider: (String) -> String? = { textAfter in
            guard smart, let behavior else {
                return nil
            }
            let provider = CStyleLineIndentProvider(
                behavior: behavior,
                normalIndent: indentStrategy.string(indentLevel: 1),
                continuationIndent: indentStrategy.string(indentLevel: behavior.continuationIndentLevels))
            let text = stringView.substring(in: NSRange(location: scanStart, length: range.lowerBound - scanStart)) ?? ""
            return provider.indent(textBefore: text, textAfter: textAfter, isTruncated: scanStart > 0)
        }
        let lineTextProvider: (Int) -> String? = { offset in
            let target = row + offset
            guard target >= 0, target < lineManager.lineCount else {
                return nil
            }
            let line = lineManager.line(atRow: target)
            return stringView.substring(in: NSRange(location: line.location, length: line.data.length))
        }
        let nodeProvider: () -> [SyntaxNode] = {
            languageMode.enclosingSyntaxNodes(at: startPosition)
        }
        return EnterContext(selectedRange: range,
                            textBeforeCaret: before,
                            textAfterCaret: after,
                            leadingWhitespace: leadingWhitespace,
                            indentStrategy: indentStrategy,
                            lineBreak: lineEnding.symbol,
                            behavior: behavior,
                            usesSmartIndent: smart,
                            indentProvider: indentProvider,
                            lineTextProvider: lineTextProvider,
                            nodeProvider: nodeProvider)
    }

    private func scanStartLocation(for caret: Int) -> Int {
        guard caret > Self.maximumScanLength,
              let position = lineManager.linePosition(at: caret - Self.maximumScanLength) else {
            return 0
        }
        // Snap to the containing line's start, but never read more than one window even for a
        // pathological single-line (e.g. minified) file.
        return max(lineManager.line(atRow: position.row).location, caret - Self.maximumScanLength)
    }
}
