import Foundation

/// What inline assist sends for "rewrite this selection" (or "write code here" with no selection).
public struct InlineAssistRequest: Hashable, Sendable {
    public var filePath: String
    public var languageID: String?
    public var instruction: String
    /// The selected text; empty when the user asked for new code at the caret.
    public var selection: String
    public var contextBefore: String
    public var contextAfter: String

    public init(
        filePath: String, languageID: String?, instruction: String, selection: String, contextBefore: String, contextAfter: String
    ) {
        self.filePath = filePath
        self.languageID = languageID
        self.instruction = instruction
        self.selection = selection
        self.contextBefore = contextBefore
        self.contextAfter = contextAfter
    }

    /// Read-only context around a selection, cut to whole lines: up to `maxBefore` UTF-16 units
    /// before and `maxAfter` after. `reader(location, length)` returns document text.
    public static func context(
        selection: NSRange, documentLength: Int, maxBefore: Int = 6_000, maxAfter: Int = 3_000,
        reader: (Int, Int) -> String
    ) -> (before: String, after: String) {
        let beforeStart = max(0, selection.location - maxBefore)
        var before = reader(beforeStart, selection.location - beforeStart)
        if beforeStart > 0, let end = LineBreaks.endOfFirstBreak(in: before as NSString) {
            before = (before as NSString).substring(from: end)
        }
        let afterStart = min(documentLength, selection.location + selection.length)
        let afterEnd = min(documentLength, afterStart + maxAfter)
        var after = reader(afterStart, afterEnd - afterStart)
        if afterEnd < documentLength, let start = LineBreaks.startOfLastBreak(in: after as NSString) {
            after = (after as NSString).substring(to: start)
        }
        return (before, after)
    }
}

/// Builds the inline assist prompt and cleans up the model's answer so it can replace the
/// selection as is.
public enum InlineAssistPrompt {
    public static let system = """
    You edit code inside a code editor. Apply the user's instruction to the selected code and answer \
    with only the code that replaces the selection: no explanation, no markdown fences, nothing before \
    or after it. Match the file's language, style and indentation; the first line of your answer goes \
    exactly where the selection starts. When there is no selection, answer with the code to insert at \
    the cursor.
    """

    public static func userPrompt(_ request: InlineAssistRequest) -> String {
        let language = request.languageID.map { " (\($0))" } ?? ""
        let place = request.selection.isEmpty ? "cursor" : "selection"
        var prompt = "File: \(request.filePath)\(language)\n\n"
        prompt += "Code before the \(place):\n```\n\(LineBreaks.normalized(request.contextBefore))\n```\n\n"
        if request.selection.isEmpty {
            prompt += "(nothing is selected: write code to insert at the cursor)\n\n"
        } else {
            prompt += "Selected code:\n```\n\(LineBreaks.normalized(request.selection))\n```\n\n"
        }
        prompt += "Code after the \(place):\n```\n\(LineBreaks.normalized(request.contextAfter))\n```\n\n"
        prompt += "Instruction: \(request.instruction)\n"
        return prompt
    }

    /// The replacement text from a model's answer: fences dropped, and the selection's own leading
    /// indentation and trailing line break kept, since the model often normalises both. Line breaks
    /// are written as `lineBreak` (the document's own: `\r\n` in a Windows file).
    public static func replacement(from response: String, selection: String, lineBreak: String = "\n") -> String {
        let selection = LineBreaks.normalized(selection)
        var lines = LineDiff.lines(LineBreaks.normalized(response))
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        if let first = lines.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces) == "```" {
                lines.removeLast()
            }
        }
        var text = lines.joined(separator: "\n")
        // A selection that starts mid-line (after indentation the user did not select) must not get
        // the indentation the model repeated on its first line.
        let selectionIndent = String(selection.prefix { $0 == " " || $0 == "\t" })
        let answerIndent = String(text.prefix { $0 == " " || $0 == "\t" })
        if !selection.isEmpty, selectionIndent.isEmpty, !answerIndent.isEmpty, !selection.hasPrefix("\n") {
            text.removeFirst(answerIndent.count)
        }
        if selection.hasSuffix("\n"), !text.isEmpty, !text.hasSuffix("\n") {
            text += "\n"
        }
        return LineBreaks.converted(text, to: lineBreak)
    }

    /// What to show in the document while the answer is still streaming: the cleaned replacement
    /// made of the lines that are complete so far, or `nil` before the first one is. A closing
    /// fence that has not arrived yet does no harm, since only whole lines are used.
    public static func partialReplacement(from partialResponse: String, selection: String, lineBreak: String = "\n") -> String? {
        let response = LineBreaks.normalized(partialResponse)
        guard let lastBreak = LineBreaks.startOfLastBreak(in: response as NSString) else {
            return nil
        }
        let complete = (response as NSString).substring(to: lastBreak)
        let text = replacement(from: complete, selection: selection, lineBreak: lineBreak)
        return text.isEmpty ? nil : text
    }
}
