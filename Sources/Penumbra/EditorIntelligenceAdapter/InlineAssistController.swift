@preconcurrency import AppKit
import EditorIntelligence

/// Inline assist: rewrite the selection (or write code at the caret) from a one-line instruction.
///
/// ⌃↩ opens a prompt bar above the selection. Return sends the instruction to the host's AI
/// model. The answer streams into the editor in place of the selection as each whole line arrives,
/// and the finished rewrite is one undo step, outlined in green. Then Return keeps it,
/// Escape puts the original back, and editing the instruction and pressing Return tries again
/// from the original. Escape while it streams puts the original back. Editing the document while
/// the bar is up keeps what is there and closes the bar. The answer uses the file's own line breaks.
@MainActor
final class InlineAssistController {
    struct Host {
        let textView: () -> TextView?
        let filePath: () -> String?
        let languageID: () -> String?
        /// Places the bar above `location` in the overlay and shows it (or hides it with `nil`).
        let present: (_ bar: InlineAssistBarView?, _ location: Int) -> Void
    }

    enum Phase {
        case idle
        /// Waiting for an instruction. `range` is the selection being rewritten.
        case prompting(range: NSRange, original: String)
        case generating(range: NSRange, original: String)
        /// The answer replaced `original`; it now spans `range`.
        case reviewing(range: NSRange, original: String, originalRange: NSRange, instruction: String)
    }

    var model: (any AITextStreamingModel)?
    var maxOutputTokens = 4_096
    let bar = InlineAssistBarView()
    private let host: Host
    private(set) var phase: Phase = .idle
    private var task: Task<Void, Never>?
    private var isApplying = false

    /// The part of the answer already written into the document while generating.
    private struct Stream {
        /// Where the streamed text is now.
        var range: NSRange
        /// The document revision right after the last streamed edit.
        var revision: UInt64
        var text: String
        /// Whether this controller opened the held undo step. When another owner already held one
        /// (a Vim insert), the edits join that step and it is left for its owner to close.
        var ownsUndoStep: Bool
    }

    private var stream: Stream?

    init(host: Host) {
        self.host = host
        bar.onSubmit = { [weak self] instruction in self?.submit(instruction) }
        bar.onCancel = { [weak self] in self?.cancel() }
    }

    var isActive: Bool {
        if case .idle = phase {
            return false
        }
        return true
    }

    // MARK: - Starting

    /// Opens the prompt bar for the current selection. `false` when there is no model or the
    /// view can't be edited, so the key falls through.
    @discardableResult
    func start() -> Bool {
        guard model != nil, let textView = host.textView(), textView.isEditable, !textView.isComposingText else {
            return false
        }
        if isActive {
            finish(keep: true)
        }
        let range = textView.selectedRange
        guard let original = textView.text(in: range) else {
            return false
        }
        phase = .prompting(range: range, original: original)
        outline(range, in: textView, color: .controlAccentColor)
        bar.configure(
            placeholder: range.length == 0 ? "Describe the code to write here" : "Describe how to change the selection",
            status: "↩ Generate · Esc Cancel"
        )
        host.present(bar, range.location)
        bar.focus()
        return true
    }

    // MARK: - Generating

    private func submit(_ instruction: String) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let textView = host.textView() else {
            cancel()
            return
        }
        switch phase {
        case .idle, .generating:
            return
        case let .prompting(range, original):
            guard !trimmed.isEmpty else {
                return
            }
            generate(instruction: trimmed, range: range, original: original, in: textView)
        case let .reviewing(range, original, originalRange, previous):
            if trimmed.isEmpty || trimmed == previous {
                finish(keep: true)
                return
            }
            // A new instruction starts again from the original text.
            guard restore(original: original, over: range, in: textView) else {
                finish(keep: true)
                return
            }
            generate(instruction: trimmed, range: originalRange, original: original, in: textView)
        }
    }

    private func generate(instruction: String, range: NSRange, original: String, in textView: TextView) {
        guard let model else {
            bar.configure(placeholder: nil, status: "No AI model is set up for inline assist")
            return
        }
        let context = InlineAssistRequest.context(selection: range, documentLength: textView.documentLength) { [weak textView] location, length in
            textView?.text(in: NSRange(location: location, length: length)) ?? ""
        }
        let request = InlineAssistRequest(
            filePath: host.filePath() ?? "untitled", languageID: host.languageID(), instruction: instruction,
            selection: original, contextBefore: context.before, contextAfter: context.after
        )
        // The file's own line break, so a CRLF file gets CRLF lines back.
        let lineBreak = LineBreaks.detect(in: original) ?? LineBreaks.detect(in: context.before)
            ?? LineBreaks.detect(in: context.after) ?? textView.lineEndings.symbol
        phase = .generating(range: range, original: original)
        bar.configure(placeholder: nil, status: "Generating…")
        let target = StreamTarget(
            range: range, original: original, lineBreak: lineBreak,
            buffer: textView.stringViewObjectIdentifier, revision: textView.contentGeneration
        )
        let maxTokens = maxOutputTokens
        task?.cancel()
        endStream(in: textView)
        task = Task { [weak self, weak textView] in
            var answer = ""
            var lines = 1
            var failure: String?
            do {
                for try await delta in model.stream(
                    system: InlineAssistPrompt.system, prompt: InlineAssistPrompt.userPrompt(request), maxOutputTokens: maxTokens
                ) {
                    guard !Task.isCancelled, let self, let textView, case .generating = self.phase else {
                        return
                    }
                    answer += delta
                    let breaks = delta.utf16.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
                    lines += breaks
                    self.bar.configure(placeholder: nil, status: "Generating… \(lines) line\(lines == 1 ? "" : "s")")
                    if breaks > 0 {
                        self.streamPartial(answer, target: target, in: textView)
                    }
                }
            } catch {
                failure = error.localizedDescription
            }
            guard !Task.isCancelled, let self, let textView, case .generating = self.phase else {
                return
            }
            let expectedRevision = self.stream?.revision ?? target.revision
            guard textView.stringViewObjectIdentifier == target.buffer, textView.contentGeneration == expectedRevision else {
                self.finish(keep: true)
                return
            }
            if let failure {
                self.backOut(target, in: textView, status: failure)
                return
            }
            self.applyAnswer(answer, instruction: instruction, target: target, in: textView)
        }
    }

    /// What a request rewrites, captured when it starts.
    private struct StreamTarget {
        let range: NSRange
        let original: String
        let lineBreak: String
        let buffer: ObjectIdentifier
        let revision: UInt64
    }

    /// Writes the whole lines of the answer so far into the document, in place of the original.
    /// The first one opens a held undo step, so the finished rewrite undoes as one step.
    private func streamPartial(_ answer: String, target: StreamTarget, in textView: TextView) {
        guard let partial = InlineAssistPrompt.partialReplacement(
            from: answer, selection: target.original, lineBreak: target.lineBreak
        ), partial != stream?.text else {
            return
        }
        let expectedRevision = stream?.revision ?? target.revision
        guard textView.stringViewObjectIdentifier == target.buffer, textView.contentGeneration == expectedRevision,
              !textView.isComposingText else {
            return
        }
        if stream == nil {
            let ownsUndoStep = !textView.isHoldingUndoStep
            if ownsUndoStep {
                textView.beginUndoStep()
            }
            stream = Stream(range: target.range, revision: target.revision, text: target.original, ownsUndoStep: ownsUndoStep)
        }
        guard var current = stream, let newRange = replaceMinimally(current.range, with: partial, in: textView) else {
            return
        }
        current.range = newRange
        current.revision = textView.contentGeneration
        current.text = partial
        stream = current
        outline(newRange, in: textView, color: .controlAccentColor)
    }

    private func applyAnswer(_ answer: String, instruction: String, target: StreamTarget, in textView: TextView) {
        let range = target.range
        let original = target.original
        let replacement = InlineAssistPrompt.replacement(from: answer, selection: original, lineBreak: target.lineBreak)
        guard !replacement.isEmpty || !original.isEmpty else {
            backOut(target, in: textView, status: "The model returned nothing. Try another instruction.")
            return
        }
        guard let newRange = replaceMinimally(stream?.range ?? range, with: replacement, in: textView) else {
            backOut(target, in: textView, status: "Couldn't change the text right now. Try again.")
            return
        }
        endStream(in: textView)
        phase = .reviewing(range: newRange, original: original, originalRange: range, instruction: instruction)
        outline(newRange, in: textView, color: .systemGreen)
        bar.configure(placeholder: nil, status: "↩ Keep · Esc Undo · Edit the instruction and ↩ to retry")
        bar.focus()
    }

    // MARK: - Ending

    /// Escape: stops a request, closes an empty prompt, or puts the original text back.
    func cancel() {
        guard let textView = host.textView() else {
            reset()
            return
        }
        switch phase {
        case .idle:
            return
        case .prompting:
            task?.cancel()
            reset()
        case let .generating(range, original):
            task?.cancel()
            if let streamed = stream {
                if replaceMinimally(streamed.range, with: original, in: textView) != nil {
                    textView.selectedRange = range
                }
            }
            reset()
        case let .reviewing(range, original, originalRange, _):
            if restore(original: original, over: range, in: textView) {
                textView.selectedRange = originalRange
            }
            reset()
        }
        textView.window?.makeFirstResponder(textView)
    }

    /// Closes the bar; `keep` leaves a reviewed answer in place.
    func finish(keep: Bool) {
        if !keep {
            cancel()
            return
        }
        task?.cancel()
        let textView = host.textView()
        if case let .reviewing(range, _, _, _) = phase {
            textView?.selectedRange = NSRange(location: range.upperBound, length: 0)
        }
        reset()
        if let textView {
            textView.window?.makeFirstResponder(textView)
        }
    }

    /// The document changed under the bar (the user typed in the editor): keep what is there.
    func noteContentChange() {
        guard !isApplying, isActive else {
            return
        }
        task?.cancel()
        reset()
    }

    private func restore(original: String, over range: NSRange, in textView: TextView) -> Bool {
        isApplying = true
        defer { isApplying = false }
        return TextEditApplicator.apply(replacements: [(range, original)], in: textView, actionName: "Undo Inline Assist")
    }

    /// Puts the original back over whatever was streamed in, closes the undo step, and goes back
    /// to the prompt with `status`.
    private func backOut(_ target: StreamTarget, in textView: TextView, status: String) {
        if let streamed = stream {
            _ = replaceMinimally(streamed.range, with: target.original, in: textView)
        }
        endStream(in: textView)
        phase = .prompting(range: target.range, original: target.original)
        outline(target.range, in: textView, color: .controlAccentColor)
        bar.configure(placeholder: nil, status: status)
    }

    /// Closes the undo step the stream held (if it opened it) and forgets the stream.
    private func endStream(in textView: TextView?) {
        if let streamed = stream, streamed.ownsUndoStep {
            textView?.endUndoStep()
        }
        stream = nil
    }

    /// Replaces the text in `range` with `text`, editing only from the first UTF-16 unit that
    /// differs, so lines that already streamed in are left alone. Returns where `text` now is, or
    /// `nil` when the edit was refused (while composing, say).
    private func replaceMinimally(_ range: NSRange, with text: String, in textView: TextView) -> NSRange? {
        guard let current = textView.text(in: range) else {
            return nil
        }
        let old = current as NSString
        let new = text as NSString
        let newRange = NSRange(location: range.location, length: new.length)
        let limit = min(old.length, new.length)
        var prefix = 0
        while prefix < limit, old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        // Never split a surrogate pair.
        if prefix > 0, UTF16.isLeadSurrogate(old.character(at: prefix - 1)) {
            prefix -= 1
        }
        if prefix == old.length, prefix == new.length {
            return newRange
        }
        let edit = NSRange(location: range.location + prefix, length: old.length - prefix)
        isApplying = true
        defer { isApplying = false }
        guard TextEditApplicator.apply(
            replacements: [(edit, new.substring(from: prefix))], in: textView, actionName: "Inline Assist"
        ) else {
            return nil
        }
        return newRange
    }

    private func reset() {
        endStream(in: host.textView())
        phase = .idle
        task = nil
        host.textView()?.emphasisManager.removeEmphases(for: EmphasisGroup.inlineAssist)
        bar.clear()
        host.present(nil, 0)
    }

    private func outline(_ range: NSRange, in textView: TextView, color: NSColor) {
        guard range.length > 0 else {
            textView.emphasisManager.removeEmphases(for: EmphasisGroup.inlineAssist)
            return
        }
        textView.emphasisManager.replaceEmphases(
            [Emphasis(range: range, style: .outline(color: color, fill: true))], for: EmphasisGroup.inlineAssist, color: color
        )
    }
}

/// The one-line prompt bar of inline assist.
final class InlineAssistBarView: NSView, NSTextFieldDelegate {
    private let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    static let preferredSize = NSSize(width: 460, height: 54)

    var chromeTheme = PaletteChromeTheme() {
        didSet {
            appearance = chromeTheme.appearance
            applyLayerColors()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        applyLayerColors()
        field.font = .systemFont(ofSize: 13)
        field.focusRingType = .none
        field.bezelStyle = .roundedBezel
        field.delegate = self
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        addSubview(field)
        addSubview(status)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    override func layout() {
        super.layout()
        field.frame = CGRect(x: 8, y: 6, width: bounds.width - 16, height: 24)
        status.frame = CGRect(x: 10, y: 33, width: bounds.width - 20, height: 16)
    }

    private func applyLayerColors() {
        chromeTheme.applyPanelColors(to: self, background: .controlBackgroundColor, border: .controlAccentColor)
    }

    /// Sets the placeholder (when given) and the status line.
    func configure(placeholder: String?, status text: String) {
        if let placeholder {
            field.placeholderString = placeholder
        }
        status.stringValue = text
    }

    func focus() {
        window?.makeFirstResponder(field)
    }

    func clear() {
        field.stringValue = ""
        status.stringValue = ""
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit?(field.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onCancel?()
            return true
        default:
            return false
        }
    }
}
