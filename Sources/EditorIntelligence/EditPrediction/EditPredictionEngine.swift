import Foundation

/// A predicted next edit: replacements inside `excerpt.editableRange`, in document coordinates as
/// the document was when the prediction was requested.
public struct EditPrediction: Hashable, Sendable {
    public var excerpt: EditPredictionExcerpt
    /// Non-overlapping, ordered by location.
    public var edits: [PredictedEdit]
    /// The caret when the prediction was requested.
    public var cursor: Int

    public init(excerpt: EditPredictionExcerpt, edits: [PredictedEdit], cursor: Int) {
        self.excerpt = excerpt
        self.edits = edits
        self.cursor = cursor
    }

    /// The text the editable region becomes once every edit is applied.
    public var rewrittenEditableText: String {
        let text = NSMutableString(string: excerpt.editableText)
        for edit in edits.reversed() {
            text.replaceCharacters(in: NSRange(location: edit.location - excerpt.editableStart, length: edit.length), with: edit.replacement)
        }
        return text as String
    }

    /// The text each edit replaces.
    public func replacedText(of edit: PredictedEdit) -> String {
        (excerpt.editableText as NSString).substring(
            with: NSRange(location: edit.location - excerpt.editableStart, length: edit.length))
    }

    /// When the whole prediction is text typed at the caret, that text: it can be shown as ghost
    /// text, like an ordinary inline suggestion.
    public var insertionAtCursor: String? {
        guard edits.count == 1, let edit = edits.first, edit.isInsertion, edit.location == cursor else {
            return nil
        }
        return edit.replacement
    }

    /// The edit to show first: the first one at or after the caret, else the first one.
    public var primaryEdit: PredictedEdit? {
        edits.first { $0.location + $0.length >= cursor } ?? edits.first
    }
}

/// Predicts the user's next edit: debounces, cancels stale requests, asks the model to rewrite the
/// region around the caret, and diffs the answer into a few replacements. Nothing here runs on a
/// keystroke's path; the host fires requests and drops results whose region changed meanwhile.
public actor EditPredictionEngine {
    public struct Limits: Sendable {
        public var linesBefore = 3
        public var linesAfter = 8
        /// Bytes of read-only context read before and after the caret.
        public var contextBefore = 4_096
        public var contextAfter = 2_048
        /// Predictions that add or remove more lines than this are dropped as too speculative.
        public var maxChangedLines = 24
        public var maxOutputTokens = 1_024

        public init() {}
    }

    private let model: any AITextStreamingModel
    public let debounceInterval: TimeInterval
    public let limits: Limits
    private var currentTask: Task<EditPrediction?, Never>?

    public init(model: any AITextStreamingModel, debounceInterval: TimeInterval = 0.35, limits: Limits = Limits()) {
        self.model = model
        self.debounceInterval = debounceInterval
        self.limits = limits
    }

    /// The excerpt around `cursor`, read through the document's range reader (never a full copy).
    public static func excerpt(in document: Document, cursor: Int, filePath: String, limits: Limits) -> EditPredictionExcerpt? {
        let total = document.contentSnapshot.utf16Length
        guard cursor >= 0, cursor <= total else {
            return nil
        }
        let start = max(0, cursor - limits.contextBefore)
        let end = min(total, cursor + limits.contextAfter)
        let window = document.substring(utf16Offset: start, length: end - start)
        return EditPredictionExcerpt.make(
            window: window, windowStart: start, documentLength: total, cursor: cursor, filePath: filePath,
            languageID: document.languageIdentifier, linesBefore: limits.linesBefore, linesAfter: limits.linesAfter
        )
    }

    /// Cancels the request in flight, if any.
    public func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    /// A prediction for the caret at `cursor`, or `nil` when there is nothing worth showing, the
    /// request was superseded or cancelled, or the model failed.
    public func predict(document: Document, cursor: Int, filePath: String, events: [EditHistoryEvent]) async -> EditPrediction? {
        currentTask?.cancel()
        let model = model
        let debounce = debounceInterval
        let limits = limits
        let task = Task { () -> EditPrediction? in
            if debounce > 0 {
                try? await Task.sleep(for: .seconds(debounce))
            }
            guard !Task.isCancelled,
                  let excerpt = Self.excerpt(in: document, cursor: cursor, filePath: filePath, limits: limits) else {
                return nil
            }
            let response: String
            do {
                response = try await model.collect(
                    system: EditPredictionPrompt.system,
                    prompt: EditPredictionPrompt.userPrompt(excerpt: excerpt, events: events),
                    maxOutputTokens: limits.maxOutputTokens
                )
            } catch {
                return nil
            }
            guard !Task.isCancelled else {
                return nil
            }
            return Self.prediction(from: response, excerpt: excerpt, cursor: cursor, events: events, limits: limits)
        }
        currentTask = task
        return await task.value
    }

    /// Turns a model answer into a prediction, applying the filters: no change, a malformed answer,
    /// too many changed lines, or simply undoing the user's latest edit all give `nil`.
    ///
    /// The model works with `\n` breaks. The diff is taken in that form and mapped back onto the
    /// document's text, and inserted breaks are written the way the file writes them, so a Windows
    /// file gets `\r\n` and a prediction never touches a line only for its line break.
    public static func prediction(
        from response: String, excerpt: EditPredictionExcerpt, cursor: Int, events: [EditHistoryEvent], limits: Limits = Limits()
    ) -> EditPrediction? {
        let original = LineBreaks.normalized(excerpt.editableText)
        guard let rewritten = EditPredictionPrompt.parse(response), rewritten != original else {
            return nil
        }
        guard LineDiff.changedLineCount(old: original, new: rewritten) <= limits.maxChangedLines else {
            return nil
        }
        let lineBreak = LineBreaks.detect(inAnyOf: [excerpt.editableText, excerpt.contextBefore, excerpt.contextAfter])
        let offsets = LineBreaks.offsetMap(from: excerpt.editableText)
        let edits = LineDiff.edits(from: original, to: rewritten).map { edit -> PredictedEdit in
            let start = offsets?[edit.location] ?? edit.location
            let end = offsets?[edit.location + edit.length] ?? edit.location + edit.length
            return PredictedEdit(
                location: excerpt.editableStart + start, length: end - start,
                replacement: LineBreaks.converted(edit.replacement, to: lineBreak)
            )
        }
        guard !edits.isEmpty else {
            return nil
        }
        let prediction = EditPrediction(excerpt: excerpt, edits: edits, cursor: cursor)
        if let latest = events.last, revertsEvent(prediction, latest) {
            return nil
        }
        return prediction
    }

    /// Whether `prediction` is one edit that puts back what the user's latest edit removed.
    static func revertsEvent(_ prediction: EditPrediction, _ event: EditHistoryEvent) -> Bool {
        guard prediction.edits.count == 1, let edit = prediction.edits.first, event.path == prediction.excerpt.filePath else {
            return false
        }
        let change = event.minimalChange
        return LineBreaks.normalized(prediction.replacedText(of: edit)) == LineBreaks.normalized(change.new)
            && LineBreaks.normalized(edit.replacement) == LineBreaks.normalized(change.old)
    }
}
