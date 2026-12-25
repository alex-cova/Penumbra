import EditorIntelligence
import Foundation
import SwiftIntelligence

/// Reformat Code and reformat on save for Swift: swift-format when Settings ▸ Swift chooses it (or
/// the project has a `.swift-format`), else the built-in formatter, which also takes over when
/// swift-format fails.
struct IDESwiftExternalFormattingProvider: FormattingProviding {
    let builtIn: SwiftFormattingProvider
    /// The trusted project folder holding a file, or nil, in which case no tool runs.
    let trustedRoot: @Sendable (URL) async -> URL?
    /// Why swift-format was not used although it should have been.
    let onFailure: @Sendable (String) async -> Void
    /// The preferences suite; nil is the app's own.
    var defaultsSuite: String?

    private var defaults: UserDefaults { defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    func supportsFormatting(_ document: Document) -> Bool { builtIn.supportsFormatting(document) }

    func formatDocument(_ document: Document) async -> [TextEdit] {
        if let edits = await swiftFormat(document, ranges: nil) { return edits }
        return await builtIn.formatDocument(document)
    }

    func formatSelection(in document: Document, range: EditorIntelligence.TextRange) async -> [TextEdit] {
        await formatSelections(in: document, ranges: [range])
    }

    /// One run for all the ranges: swift-format may also change a line beside a range (the rest of a
    /// multi-line string, the indentation of the next line), so the edits of separate runs could overlap.
    func formatSelections(in document: Document, ranges: [EditorIntelligence.TextRange]) async -> [TextEdit] {
        guard !ranges.isEmpty else {
            return []
        }
        if let edits = await swiftFormat(document, ranges: ranges) { return edits }
        return await builtIn.formatSelections(in: document, ranges: ranges)
    }

    /// Nil when the built-in formatter should do it.
    private func swiftFormat(_ document: Document, ranges: [EditorIntelligence.TextRange]?) async -> [TextEdit]? {
        let choice = IDESwiftTools.formatterChoice(defaults)
        guard choice != .builtIn, document.languageIdentifier == "swift", let url = document.url,
              let root = await trustedRoot(url),
              choice == .swiftFormat
                || IDESwiftTools.configuration(named: IDESwiftTools.formatConfigName, for: url, root: root) != nil
        else { return nil }
        guard let tool = await IDESwiftTools.swiftFormat(defaults: defaults) else {
            await onFailure(IDEMissingTool.swiftFormat)
            return nil
        }
        let text = Self.text(of: document)
        var arguments = ["format", "--assume-filename", url.path]
        for range in Self.lineRanges(ranges ?? [], in: text) {
            arguments += ["--offsets", "\(range.lowerBound):\(range.upperBound)"]
        }
        let directory = url.deletingLastPathComponent()
        // "-" names standard input. Swift 6.0 and 6.1 refuse it beside --assume-filename and read standard
        // input without it, which later versions deprecate.
        var answer = await IDESwiftTools.run(tool, arguments + ["-"], input: text, directory: directory)
        if answer?.rejectedArguments == true {
            answer = await IDESwiftTools.run(tool, arguments, input: text, directory: directory)
        }
        guard let output = answer else {
            await onFailure("swift-format did not answer.")
            return nil
        }
        guard output.succeeded, !(output.stdout.isEmpty && !text.isEmpty) else {
            // A warning may come before the error.
            let lines = output.stderr.split(separator: "\n")
            await onFailure((lines.first { $0.contains("error:") } ?? lines.first).map(String.init) ?? "swift-format failed.")
            return nil
        }
        return Self.edits(from: text, to: output.stdout)
    }

    /// The whole lines each range touches, in order, as the UTF-8 ranges swift-format takes. A range that
    /// ends at the start of a line does not include that line. A multi-line string is taken whole: with only
    /// its closing `"""` in range swift-format would move that and not the text, which changes the string.
    static func lineRanges(_ ranges: [EditorIntelligence.TextRange], in text: String) -> [Range<Int>] {
        guard !ranges.isEmpty else {
            return []
        }
        let source = text as NSString
        let bytes = Array(text.utf8)
        func lines(_ range: Range<Int>) -> Range<Int> {
            let lower = bytes[..<range.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            let upper = bytes[range.upperBound...].firstIndex(of: 0x0A) ?? bytes.count
            return lower ..< (upper > lower && bytes[upper - 1] == 0x0D ? upper - 1 : upper)
        }
        func joined(_ ranges: [Range<Int>]) -> [Range<Int>] {
            ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { result, range in
                if let last = result.last, range.lowerBound <= last.upperBound {
                    result[result.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
                } else {
                    result.append(range)
                }
            }
        }
        let strings = joined(multilineStrings(in: text).map(lines))
        return joined(ranges.map { range -> Range<Int> in
            let start = min(max(0, range.start.utf16Offset), source.length)
            var end = min(max(start, range.end.utf16Offset), source.length)
            if end > start, source.character(at: end - 1) == 0x0A { end -= 1 }
            let lower = source.substring(to: start).utf8.count
            var result = lines(lower ..< source.substring(to: end).utf8.count)
            for string in strings where string.lowerBound <= result.upperBound && result.lowerBound <= string.upperBound {
                result = min(result.lowerBound, string.lowerBound) ..< max(result.upperBound, string.upperBound)
            }
            return result
        })
    }

    /// The UTF-8 ranges of the string literals that span lines, in order.
    private static func multilineStrings(in text: String) -> [Range<Int>] {
        guard text.contains("\"\"\""), let tree = SwiftAnalysis.parse(text)?.tree else {
            return []
        }
        let types: Set<String> = ["multi_line_string_literal", "raw_string_literal"]
        var result: [Range<Int>] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if types.contains(node.type) {
                if node.text.contains(where: \.isNewline) { result.append(node.startByte ..< node.endByte) }
            } else {
                stack.append(contentsOf: node.children.reversed())
            }
        }
        return result
    }

    /// One group of edits for each changed run of lines, so none overlap and a caret between two runs
    /// stays with its text. `old`'s line endings are kept: swift-format writes `\n`.
    static func edits(from old: String, to new: String) -> [TextEdit] {
        let left = IDEDiffText(old)
        let right = IDEDiffText(new)
        let isCRLF = old.contains("\r\n")
        // Past 2,000 lines between the first and the last change, they are one run.
        return IDEDiffComputer.lineChunks(left: left, right: right, maximumMiddle: 2_000).flatMap { chunk -> [TextEdit] in
            // The last line has no line break of its own, so a run that reaches it takes the one before.
            func range(_ lines: Range<Int>, of side: IDEDiffText) -> NSRange {
                guard lines.upperBound == side.lineCount, lines.lowerBound > 0 else {
                    return side.range(ofLines: lines)
                }
                let start = NSMaxRange(side.lines[lines.lowerBound - 1])
                return NSRange(location: start, length: side.utf16Length - start)
            }
            let replaced = range(chunk.left, of: left)
            var text = (new as NSString).substring(with: range(chunk.right, of: right))
            if isCRLF {
                text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            }
            func position(_ offset: Int) -> TextPosition {
                let line = left.lineIndex(containing: replaced.location + offset)
                let column = replaced.location + offset - left.lines[line].location
                return TextPosition(line: line, column: column, utf16Offset: replaced.location + offset)
            }
            return SwiftFormattingProvider.edits(from: (old as NSString).substring(with: replaced), to: text).map { edit in
                TextEdit(
                    range: EditorIntelligence.TextRange(
                        start: position(edit.range.start.utf16Offset), end: position(edit.range.end.utf16Offset)),
                    replacement: edit.replacement)
            }
        }
    }

    private static func text(of document: Document) -> String {
        if let text = document.contentSnapshot.text { return text }
        let length = document.contentSnapshot.utf16Length
        return length > 0 ? document.substring(utf16Offset: 0, length: length) : ""
    }
}
