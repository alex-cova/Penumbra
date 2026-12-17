import Foundation

/// The text around the caret that an edit prediction may rewrite, and the read-only context
/// around it. All offsets are UTF-16.
public struct EditPredictionExcerpt: Hashable, Sendable {
    public var filePath: String
    public var languageID: String?
    /// Read-only lines before the editable region (ends with a line break, or is empty).
    public var contextBefore: String
    /// Whole lines the model may rewrite, without the final line break.
    public var editableText: String
    /// Read-only lines after the editable region (starts with a line break, or is empty).
    public var contextAfter: String
    /// Where `editableText` starts in the document.
    public var editableStart: Int
    /// The caret, as an offset into `editableText`.
    public var cursorOffset: Int

    public init(
        filePath: String, languageID: String?, contextBefore: String, editableText: String, contextAfter: String,
        editableStart: Int, cursorOffset: Int
    ) {
        self.filePath = filePath
        self.languageID = languageID
        self.contextBefore = contextBefore
        self.editableText = editableText
        self.contextAfter = contextAfter
        self.editableStart = editableStart
        self.cursorOffset = cursorOffset
    }

    public var editableRange: NSRange {
        NSRange(location: editableStart, length: editableText.utf16.count)
    }

    /// Cuts an excerpt out of `window`, a slice of the document that starts at `windowStart` and
    /// contains `cursor`. The editable region is the caret's line plus `linesBefore` lines above
    /// and `linesAfter` below; the read-only context is the rest of the window, trimmed to whole
    /// lines where the window was cut mid-line.
    public static func make(
        window: String, windowStart: Int, documentLength: Int, cursor: Int, filePath: String, languageID: String?,
        linesBefore: Int = 3, linesAfter: Int = 8
    ) -> Self? {
        let text = window as NSString
        let caret = cursor - windowStart
        guard caret >= 0, caret <= text.length else {
            return nil
        }
        var editableStart = lineStart(in: text, at: caret)
        for _ in 0 ..< linesBefore where editableStart > 0 {
            let previous = lineStart(in: text, at: editableStart - 1)
            // Stop at the window's first line when the window was cut mid-line.
            if previous == 0, windowStart > 0 {
                break
            }
            editableStart = previous
        }
        var editableEnd = lineEnd(in: text, at: caret)
        for _ in 0 ..< linesAfter where editableEnd < text.length {
            let next = lineEnd(in: text, at: editableEnd + 1)
            if next == text.length, windowStart + text.length < documentLength {
                break
            }
            editableEnd = next
        }
        var before = text.substring(to: editableStart)
        if windowStart > 0, let firstBreak = before.firstIndex(of: "\n") {
            before = String(before[before.index(after: firstBreak)...])
        } else if windowStart > 0 {
            before = ""
        }
        var after = text.substring(from: editableEnd)
        if windowStart + text.length < documentLength, let lastBreak = after.lastIndex(of: "\n") {
            after = String(after[..<lastBreak])
        } else if windowStart + text.length < documentLength {
            after = ""
        }
        return Self(
            filePath: filePath, languageID: languageID, contextBefore: before,
            editableText: text.substring(with: NSRange(location: editableStart, length: editableEnd - editableStart)),
            contextAfter: after, editableStart: windowStart + editableStart, cursorOffset: caret - editableStart
        )
    }

    private static func lineStart(in text: NSString, at location: Int) -> Int {
        var index = min(location, text.length)
        while index > 0, text.character(at: index - 1) != 0x0A {
            index -= 1
        }
        return index
    }

    private static func lineEnd(in text: NSString, at location: Int) -> Int {
        var index = min(location, text.length)
        while index < text.length, text.character(at: index) != 0x0A {
            index += 1
        }
        return index
    }
}

/// Builds the request a chat model sees for edit prediction, and reads its answer back.
///
/// The format follows Zed's: recent edits as diffs, then the file excerpt with the editable region
/// fenced by markers and the caret marked. The model answers with the editable region rewritten.
public enum EditPredictionPrompt {
    public static let regionStart = "<|editable_region_start|>"
    public static let regionEnd = "<|editable_region_end|>"
    public static let cursorMarker = "<|user_cursor_is_here|>"

    public static let system = """
    You are the edit prediction engine of a code editor. From the user's recent edits and the code \
    around their cursor, predict the next edit they are most likely to make: finishing what they are \
    typing, or making the matching change elsewhere in the region (renaming the other uses of a \
    variable they just renamed, adding the argument they just added to a signature, and so on).

    Rewrite only the text between \(regionStart) and \(regionEnd). Answer with that region and \
    nothing else: start with \(regionStart) on its own line, end with \(regionEnd) on its own line, \
    no explanation and no markdown fences. Copy every line you do not change exactly. Leave out the \
    \(cursorMarker) marker. If no edit is likely, return the region unchanged.
    """

    public static func userPrompt(excerpt: EditPredictionExcerpt, events: [EditHistoryEvent]) -> String {
        var prompt = "## Recent edits\n\n"
        if events.isEmpty {
            prompt += "(none)\n"
        } else {
            for event in events {
                prompt += "User edited \"\(event.path)\":\n```diff\n\(event.unifiedDiff)```\n\n"
            }
        }
        let editable = excerpt.editableText as NSString
        let cursor = min(max(0, excerpt.cursorOffset), editable.length)
        let marked = editable.substring(to: cursor) + cursorMarker + editable.substring(from: cursor)
        let language = excerpt.languageID.map { " (\($0))" } ?? ""
        prompt += "\n## Current file: \(excerpt.filePath)\(language)\n\n```\n"
        prompt += excerpt.contextBefore
        prompt += "\(regionStart)\n\(marked)\n\(regionEnd)"
        prompt += excerpt.contextAfter
        prompt += "\n```\n"
        return prompt
    }

    /// The rewritten editable region from a model's answer, or `nil` when the answer is not a
    /// complete region (no end marker: cut off, or the model talked instead).
    public static func parse(_ response: String) -> String? {
        guard let endRange = response.range(of: regionEnd, options: .backwards) else {
            return nil
        }
        var body = response[..<endRange.lowerBound]
        if let startRange = body.range(of: regionStart, options: .backwards) {
            body = body[startRange.upperBound...]
        } else {
            // No start marker: the model may have opened with a fence instead.
            let trimmed = body.drop { $0 == " " || $0 == "\n" }
            if trimmed.hasPrefix("```"), let lineBreak = trimmed.firstIndex(of: "\n") {
                body = trimmed[trimmed.index(after: lineBreak)...]
            }
        }
        var text = String(body).replacingOccurrences(of: cursorMarker, with: "")
        if text.hasPrefix("\n") {
            text.removeFirst()
        }
        if text.hasSuffix("\n") {
            text.removeLast()
        }
        return text
    }
}
