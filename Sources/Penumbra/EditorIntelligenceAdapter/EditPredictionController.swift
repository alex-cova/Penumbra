@preconcurrency import AppKit
import EditorIntelligence

/// Host settings for edit prediction (AI predictions of the next edit, anywhere near the caret).
public struct EditPredictionSettings: Sendable, Equatable {
    /// Off by default: predictions send code to whichever AI model the host configured.
    public var isEnabled = false
    /// Also predict when the caret moves without typing (clicking or arrowing to another line),
    /// as long as the user edited this file in the last ``caretMoveWindow`` seconds.
    public var predictsOnCaretMove = true
    /// How long after the last edit a caret move still asks for a prediction. Reading code long
    /// after editing it sends nothing.
    public var caretMoveWindow: TimeInterval = 120

    public init(isEnabled: Bool = false, predictsOnCaretMove: Bool = true) {
        self.isEnabled = isEnabled
        self.predictsOnCaretMove = predictsOnCaretMove
    }
}

/// Drives edit prediction on a live text view: records what the user types, asks the
/// ``EditPredictionEngine`` for the next edit after a pause in typing, and shows it.
///
/// A prediction that is just text typed at the caret goes to the inline completion controller and
/// shows as ghost text. Anything else (a change on another line, a replacement, a deletion) is
/// shown in place: the text it replaces is outlined and a preview of the new lines sits under it.
/// Tab jumps to a prediction away from the caret, and Tab again accepts it in one undo step;
/// Escape or any edit dismisses it.
///
/// Per-keystroke cost is bounded: recording a change touches only the short "shadow" region of
/// lines around the caret (see ``EditHistoryRecorder``), and requests are scheduled, never awaited.
@MainActor
final class EditPredictionController {
    struct Host {
        let textView: () -> TextView?
        let document: () -> Document?
        let popupVisible: () -> Bool
        /// Whether an ordinary inline suggestion is on screen; it wins over a prediction.
        let inlineSuggestionVisible: () -> Bool
        /// Shows `text` as ghost text at `anchor` through the inline completion controller.
        let showGhostText: (_ text: String, _ anchor: Int) -> Void
    }

    struct Shown {
        var prediction: EditPrediction
        var buffer: ObjectIdentifier
        var revision: UInt64
        /// The caret was moved to the edit by Tab; the next Tab accepts.
        var jumped = false
    }

    var engine: EditPredictionEngine?
    var settings = EditPredictionSettings() {
        didSet {
            if !settings.isEnabled {
                lastRequestKey = nil
                lastEditTime = nil
                dismiss()
                recorder.dropShadow()
                recorder.clearEvents()
            }
        }
    }

    /// Called when ``current`` changes, so the host can place (or hide) the preview.
    var onPresentationChanged: (() -> Void)?

    private let host: Host
    private var task: Task<Void, Never>?
    private var generation = 0
    private(set) var current: Shown?
    private var recorder = EditHistoryRecorder()
    private var recordedBuffer: ObjectIdentifier?
    /// Set while this controller applies a prediction, so its own edits don't dismiss it midway.
    private var isApplying = false
    /// Lines of context kept in the history shadow on each side of the caret.
    private let shadowRows = 40
    /// When the user last changed a buffer (not counting accepted predictions), and which one.
    private var lastEditTime: Date?
    private var lastEditBuffer: ObjectIdentifier?
    /// When any content change last arrived; a caret move right after one came from the edit.
    private var lastContentChangeTime: Date?
    /// Extra wait before a caret-move request, on top of the engine's debounce, so moving through
    /// the file with the arrow keys sends nothing until the caret rests.
    private let caretMoveDelay: Duration = .milliseconds(450)
    /// The last request's buffer, revision and caret, so resting on the same spot asks only once.
    private var lastRequestKey: RequestKey?

    private struct RequestKey: Equatable {
        var buffer: ObjectIdentifier
        var revision: UInt64
        var caret: Int
    }

    init(host: Host) {
        self.host = host
    }

    var isVisible: Bool {
        current != nil
    }

    var recentEdits: [EditHistoryEvent] {
        recorder.events
    }

    // MARK: - History

    /// Records a content change for the prompt's "recent edits" and drops a prediction the change
    /// made stale. Bounded: only the shadow region is touched.
    func noteContentChange(_ change: TextContentChange) {
        guard settings.isEnabled, let textView = host.textView() else {
            return
        }
        lastContentChangeTime = Date()
        if !isApplying {
            lastEditTime = Date()
            lastEditBuffer = textView.stringViewObjectIdentifier
            if current != nil {
                dismiss()
            }
        }
        if recordedBuffer != textView.stringViewObjectIdentifier {
            recordedBuffer = textView.stringViewObjectIdentifier
            recorder.dropShadow()
        }
        if !recorder.noteChange(location: change.range.location, length: change.range.length, replacement: change.replacementText) {
            captureShadow(around: change.range.location + (change.replacementText as NSString).length, in: textView)
        }
    }

    /// Re-centres the history shadow when the caret left it, so the next change can be recorded,
    /// and asks for a prediction where the caret came to rest (see ``scheduleAfterCaretMove()``).
    func noteCaretMoved() {
        guard settings.isEnabled, let textView = host.textView() else {
            return
        }
        let caret = textView.selectedRange.location
        let shadow = recorder.shadowRange
        if !recorder.hasShadow || recordedBuffer != textView.stringViewObjectIdentifier
            || caret < shadow.location || caret > shadow.location + shadow.length {
            recordedBuffer = textView.stringViewObjectIdentifier
            captureShadow(around: caret, in: textView)
        }
        scheduleAfterCaretMove()
    }

    /// A caret move without typing: predict the next edit where the caret rests, the way Zed does
    /// after you click on the next spot to change. Only soon after the user edited this buffer (a
    /// prediction needs recent edits to go on, and reading old code should send nothing), not while
    /// a prediction is showing, and not for the caret move that typing itself makes.
    func scheduleAfterCaretMove() {
        guard settings.isEnabled, settings.predictsOnCaretMove, current == nil, !isApplying,
              let lastEditTime, Date().timeIntervalSince(lastEditTime) <= settings.caretMoveWindow,
              lastEditBuffer == host.textView()?.stringViewObjectIdentifier, !recorder.events.isEmpty else {
            return
        }
        if let lastContentChangeTime, Date().timeIntervalSince(lastContentChangeTime) < 0.05 {
            return
        }
        schedule(extraDelay: caretMoveDelay)
    }

    private func captureShadow(around location: Int, in textView: TextView) {
        guard let path = filePath() else {
            recorder.dropShadow()
            return
        }
        let row = textView.row(containingCharacterAt: min(location, textView.documentLength))
        let lastRow = max(0, textView.lineCount - 1)
        guard let first = textView.lineBounds(ofRow: max(0, row - shadowRows)),
              let last = textView.lineBounds(ofRow: min(lastRow, row + shadowRows)),
              let text = textView.text(in: NSRange(location: first.start, length: last.contentEnd - first.start)) else {
            recorder.dropShadow()
            return
        }
        recorder.capture(path: path, start: first.start, text: text)
    }

    private func filePath() -> String? {
        guard let document = host.document() else {
            return nil
        }
        return document.url?.path ?? document.displayName
    }

    // MARK: - Requests

    /// Idle-after-typing entry point. Checks the live view before anything is built.
    func scheduleAfterTyping() {
        schedule(extraDelay: nil)
    }

    private func schedule(extraDelay: Duration?) {
        guard settings.isEnabled, let engine, let textView = host.textView(), textView.isEditable,
              !textView.isComposingText, !textView.hasActiveSnippetSession, !host.popupVisible() else {
            return
        }
        let selection = textView.selectedRange
        guard selection.length == 0, let document = host.document(), let path = filePath() else {
            return
        }
        let cursor = selection.location
        let buffer = textView.stringViewObjectIdentifier
        let revision = textView.contentGeneration
        let key = RequestKey(buffer: buffer, revision: revision, caret: cursor)
        if extraDelay != nil, key == lastRequestKey {
            // Already asked about this spot in this text; resting there again changes nothing.
            return
        }
        lastRequestKey = key
        generation += 1
        let mine = generation
        let events = recorder.events
        task?.cancel()
        task = Task { [weak self, weak textView] in
            if let extraDelay {
                try? await Task.sleep(for: extraDelay)
                guard !Task.isCancelled else {
                    return
                }
            }
            let prediction = await engine.predict(document: document, cursor: cursor, filePath: path, events: events)
            guard !Task.isCancelled, let self, mine == self.generation, let prediction, let textView,
                  self.host.textView() === textView, textView.stringViewObjectIdentifier == buffer,
                  textView.contentGeneration == revision, textView.selectedRange == NSRange(location: cursor, length: 0),
                  textView.isEditable, !textView.isComposingText, self.settings.isEnabled,
                  !self.host.popupVisible(), !self.host.inlineSuggestionVisible() else {
                return
            }
            self.show(prediction, buffer: buffer, revision: revision)
        }
    }

    /// Cancels the pending request and hides the prediction.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        if let engine {
            Task { await engine.cancel() }
        }
        dismiss()
    }

    private func show(_ prediction: EditPrediction, buffer: ObjectIdentifier, revision: UInt64) {
        guard let textView = host.textView(),
              textView.text(in: prediction.excerpt.editableRange) == prediction.excerpt.editableText else {
            return
        }
        // Ghost text splits lines on `\n` only, so an insertion with Windows or classic Mac line
        // breaks is shown in the preview panel instead.
        if let text = prediction.insertionAtCursor, !text.utf16.contains(0x0D) {
            host.showGhostText(text, prediction.cursor)
            return
        }
        current = Shown(prediction: prediction, buffer: buffer, revision: revision)
        let replaced = prediction.edits.filter { $0.length > 0 }.map(\.range)
        textView.emphasisManager.replaceEmphases(
            replaced.map { Emphasis(range: $0, style: .outline(color: .systemRed, fill: true)) },
            for: EmphasisGroup.editPrediction,
            color: .systemRed
        )
        onPresentationChanged?()
    }

    func dismiss() {
        guard current != nil else {
            return
        }
        current = nil
        host.textView()?.emphasisManager.removeEmphases(for: EmphasisGroup.editPrediction)
        onPresentationChanged?()
    }

    // MARK: - Keys

    /// Tab jumps to a prediction away from the caret, or accepts one at it.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard current != nil, event.keyCode == 0x30,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            return false
        }
        if isCaretAtPrimaryEdit() || current?.jumped == true {
            return accept()
        }
        return jumpToPrimaryEdit()
    }

    /// Whether the caret is on (or next to) the lines the main edit changes.
    func isCaretAtPrimaryEdit() -> Bool {
        guard let current, let textView = host.textView(), let edit = current.prediction.primaryEdit else {
            return false
        }
        let caretRow = textView.row(containingCharacterAt: textView.selectedRange.location)
        let firstRow = textView.row(containingCharacterAt: edit.location)
        let lastRow = textView.row(containingCharacterAt: edit.location + edit.length)
        return caretRow >= firstRow - 1 && caretRow <= lastRow + 1
    }

    /// Whether the main edit is below the caret (for the preview's hint).
    func primaryEditIsBelowCaret() -> Bool {
        guard let current, let textView = host.textView(), let edit = current.prediction.primaryEdit else {
            return true
        }
        return edit.location >= textView.selectedRange.location
    }

    @discardableResult
    func jumpToPrimaryEdit() -> Bool {
        guard var shown = current, let textView = host.textView(), isCurrentStillValid(in: textView),
              let edit = shown.prediction.primaryEdit else {
            dismiss()
            return false
        }
        textView.selectedRange = NSRange(location: edit.location, length: 0)
        textView.scrollRangeToVisible(NSRange(location: edit.location, length: edit.length))
        shown.jumped = true
        current = shown
        onPresentationChanged?()
        return true
    }

    /// Applies every predicted edit as one undo step and leaves the caret after the main one.
    /// Asks for the next prediction straight away, so a chain of related edits can be tabbed through.
    @discardableResult
    func accept() -> Bool {
        guard let shown = current, let textView = host.textView(), isCurrentStillValid(in: textView) else {
            dismiss()
            return false
        }
        let edits = shown.prediction.edits
        let primary = shown.prediction.primaryEdit ?? edits[0]
        isApplying = true
        let applied = TextEditApplicator.apply(
            replacements: edits.map { ($0.range, $0.replacement) }, in: textView, actionName: "Accept Edit Prediction"
        )
        isApplying = false
        dismiss()
        guard applied else {
            return false
        }
        // The main edit's end, moved by the edits before it.
        let shift = edits.filter { $0.location < primary.location }
            .reduce(0) { $0 + ($1.replacement as NSString).length - $1.length }
        let caret = primary.location + shift + (primary.replacement as NSString).length
        textView.selectedRange = NSRange(location: min(caret, textView.documentLength), length: 0)
        scheduleAfterTyping()
        return true
    }

    private func isCurrentStillValid(in textView: TextView) -> Bool {
        guard let current else {
            return false
        }
        return textView.stringViewObjectIdentifier == current.buffer && textView.contentGeneration == current.revision
    }

    // MARK: - Preview

    /// The lines the main edit produces: its whole lines with the replacement applied, at most
    /// `maxLines` of them, plus how many edits there are beyond it.
    func previewLines(maxLines: Int = 12) -> (lines: [String], anchor: Int, otherEdits: Int)? {
        guard let current, let textView = host.textView(), let edit = current.prediction.primaryEdit,
              let first = textView.lineBounds(ofRow: textView.row(containingCharacterAt: edit.location)),
              let last = textView.lineBounds(ofRow: textView.row(containingCharacterAt: edit.location + edit.length)),
              let old = textView.text(in: NSRange(location: first.start, length: last.contentEnd - first.start)) else {
            return nil
        }
        let local = NSRange(location: edit.location - first.start, length: edit.length)
        guard local.location >= 0, local.upperBound <= (old as NSString).length else {
            return nil
        }
        let new = (old as NSString).replacingCharacters(in: local, with: edit.replacement)
        var lines = LineDiff.lines(LineBreaks.normalized(new))
        if lines.count > maxLines {
            lines = Array(lines.prefix(maxLines)) + ["…"]
        }
        return (lines, last.start, current.prediction.edits.count - 1)
    }
}

/// The panel under a predicted edit: the new lines, and what Tab will do.
final class EditPredictionPreviewView: NSView {
    private let body = InlineCompletionLinesView()
    private let hint = NSTextField(labelWithString: "")

    var chromeTheme = PaletteChromeTheme() {
        didSet {
            appearance = chromeTheme.appearance
            applyLayerColors()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        applyLayerColors()
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        addSubview(body)
        addSubview(hint)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    private func applyLayerColors() {
        chromeTheme.applyPanelColors(to: self, background: .controlBackgroundColor, border: .systemGreen.withAlphaComponent(0.6))
    }

    /// Lays out `lines` and `hintText` and returns the size the panel needs.
    func configure(lines: [String], font: NSFont, textColor: NSColor, hintText: String) -> NSSize {
        let shown = lines.allSatisfy(\.isEmpty) ? ["(removes the outlined text)"] : lines
        body.update(lines: shown, font: font, textColor: textColor)
        let bodySize = InlineCompletionLinesView.size(of: shown, font: font)
        hint.stringValue = hintText
        let hintSize = hint.intrinsicContentSize
        body.frame = CGRect(x: 8, y: 6, width: bodySize.width, height: bodySize.height)
        hint.frame = CGRect(x: 8, y: 6 + bodySize.height + 4, width: hintSize.width, height: 16)
        return NSSize(width: max(bodySize.width, hintSize.width) + 16, height: bodySize.height + 32)
    }
}
