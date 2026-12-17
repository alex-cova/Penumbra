@preconcurrency import AppKit
import EditorIntelligence

/// Inline assist: rewrite the selection (or write code at the caret) from a one-line instruction.
///
/// ⌃↩ opens a prompt bar above the selection. Return sends the instruction to the host's AI
/// model; the answer replaces the selection in one undo step and is outlined. Then Return keeps it,
/// Escape puts the original back, and editing the instruction and pressing Return tries again
/// from the original. Editing the document while the bar is up keeps the result and closes the bar.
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
        phase = .generating(range: range, original: original)
        bar.configure(placeholder: nil, status: "Generating…")
        let buffer = textView.stringViewObjectIdentifier
        let revision = textView.contentGeneration
        let maxTokens = maxOutputTokens
        task?.cancel()
        task = Task { [weak self, weak textView] in
            var answer = ""
            var lines = 1
            var failure: String?
            do {
                for try await delta in model.stream(
                    system: InlineAssistPrompt.system, prompt: InlineAssistPrompt.userPrompt(request), maxOutputTokens: maxTokens
                ) {
                    if Task.isCancelled {
                        return
                    }
                    answer += delta
                    lines += delta.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
                    self?.bar.configure(placeholder: nil, status: "Generating… \(lines) line\(lines == 1 ? "" : "s")")
                }
            } catch {
                failure = error.localizedDescription
            }
            guard !Task.isCancelled, let self, let textView, case .generating = self.phase else {
                return
            }
            guard textView.stringViewObjectIdentifier == buffer, textView.contentGeneration == revision else {
                self.finish(keep: true)
                return
            }
            if let failure {
                self.phase = .prompting(range: range, original: original)
                self.bar.configure(placeholder: nil, status: failure)
                return
            }
            self.applyAnswer(answer, instruction: instruction, range: range, original: original, in: textView)
        }
    }

    private func applyAnswer(_ answer: String, instruction: String, range: NSRange, original: String, in textView: TextView) {
        let replacement = InlineAssistPrompt.replacement(from: answer, selection: original)
        guard !replacement.isEmpty || !original.isEmpty else {
            phase = .prompting(range: range, original: original)
            bar.configure(placeholder: nil, status: "The model returned nothing. Try another instruction.")
            return
        }
        isApplying = true
        let applied = TextEditApplicator.apply(replacements: [(range, replacement)], in: textView, actionName: "Inline Assist")
        isApplying = false
        guard applied else {
            phase = .prompting(range: range, original: original)
            bar.configure(placeholder: nil, status: "Couldn't change the text right now. Try again.")
            return
        }
        let newRange = NSRange(location: range.location, length: (replacement as NSString).length)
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
        case .prompting, .generating:
            task?.cancel()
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

    private func reset() {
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
