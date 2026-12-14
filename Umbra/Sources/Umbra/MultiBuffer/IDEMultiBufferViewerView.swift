import AppKit
import Penumbra

/// A multibuffer tab's content, laid over the pane's editor while the tab is selected: a bar with
/// the tab's title, then one editor holding every excerpt under its file's header.
///
/// The text is edited in place. Edits that would break a header are refused as they are typed
/// (`IDEMultiBufferLayout.allowsEdit`), and the excerpts read the text back after a pause in
/// typing, so the gutter's file line numbers follow the edit. Writing the edits to the files is
/// the workspace's job (⌘S, Save All, closing the tab).
@MainActor
final class IDEMultiBufferViewerView: NSView {
    private(set) var session: IDEMultiBufferSession?
    let textView = TextView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let refreshButton = NSButton()
    private let delegateProxy = DelegateProxy()
    private let reconcile = Debouncer()
    private var preferences: IDEPreferences?
    /// True while the text is being set, so its change callbacks are not taken for edits.
    private var isLoadingText = false

    /// Opens a file at a 1-based line (F4, a click on a line number).
    var onJumpToSource: ((URL, Int) -> Void)?
    /// The text was edited, or the edits were read back: the tab's unsaved mark may change.
    var onEdited: ((IDEMultiBufferSession) -> Void)?
    /// The Reload button: read the files again.
    var onRefresh: ((IDEMultiBufferSession) -> Void)?

    static let barHeight: CGFloat = 30
    /// How long typing has to pause before the excerpts read the text back.
    static let reconcileDelay: Duration = .milliseconds(150)

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = IDEAppearance.NSToken.editor.cgColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = IDEAppearance.NSToken.foreground
        titleLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.font = .systemFont(ofSize: 11)
        summaryLabel.textColor = IDEAppearance.NSToken.muted
        summaryLabel.lineBreakMode = .byTruncatingTail
        refreshButton.bezelStyle = .accessoryBarAction
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload from files")
        refreshButton.isBordered = false
        refreshButton.toolTip = "Read the files again (excerpts with unsaved edits keep them)"
        refreshButton.target = self
        refreshButton.action = #selector(refreshPressed)
        for view in [titleLabel, summaryLabel, refreshButton] as [NSView] {
            addSubview(view)
        }
        textView.backgroundColor = IDEAppearance.NSToken.editor
        textView.theme = IDEEditorTheme.shared.current
        addSubview(textView)
        delegateProxy.owner = self
        textView.editorDelegate = delegateProxy
        textView.addKeyDownInterceptor { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        textView.gutterAnnotationClickHandler = { [weak self] click in
            guard let self, !click.isSecondary else { return false }
            self.jumpToSource(row: click.line - 1)
            return true
        }
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let bar = Self.barHeight
        let inset: CGFloat = 10
        let buttonSize: CGFloat = 22
        refreshButton.frame = CGRect(x: bounds.width - inset - buttonSize, y: (bar - buttonSize) / 2, width: buttonSize, height: buttonSize)
        let titleWidth = min(titleLabel.intrinsicContentSize.width, max(0, bounds.width * 0.5))
        titleLabel.frame = CGRect(x: inset, y: (bar - 16) / 2, width: titleWidth, height: 16)
        let summaryX = titleLabel.frame.maxX + 10
        summaryLabel.frame = CGRect(x: summaryX, y: (bar - 15) / 2, width: max(0, refreshButton.frame.minX - 8 - summaryX), height: 15)
        textView.frame = CGRect(x: 0, y: bar, width: bounds.width, height: max(0, bounds.height - bar))
    }

    // MARK: - Showing

    func show(_ session: IDEMultiBufferSession, preferences: IDEPreferences) {
        self.preferences = preferences
        isHidden = false
        applyPreferences()
        guard session !== self.session else {
            updateSummary()
            return
        }
        commitPendingEdits()
        self.session = session
        loadText(keepingCaret: false)
    }

    /// Hides the viewer. The excerpts keep what was typed; nothing is written to the files.
    func hide() {
        guard !isHidden else { return }
        commitPendingEdits()
        isHidden = true
    }

    /// Drops the session when its tab closes.
    func detach(_ closing: IDEMultiBufferSession) {
        guard closing === session else { return }
        commitPendingEdits()
        reconcile.cancel()
        session = nil
        isLoadingText = true
        textView.setState(TextViewState(text: ""))
        isLoadingText = false
        isHidden = true
    }

    func focus() {
        window?.makeFirstResponder(textView)
    }

    func applyPreferences() {
        guard let preferences else { return }
        preferences.apply(to: textView)
        textView.showMinimap = false
        textView.isTypewriterScrollingEnabled = false
        textView.isDistractionFreeModeEnabled = false
        textView.isFocusModeEnabled = false
        textView.showMethodSeparators = false
        // The gutter shows each line's number in its own file instead.
        textView.showLineNumbers = false
        textView.backgroundColor = IDEAppearance.NSToken.editor
    }

    /// Lays the session's text out again: after a save or a reload changed the headers.
    func reloadText() {
        loadText(keepingCaret: true)
    }

    /// Reads the text back into the excerpts now, if typing left it unread.
    func commitPendingEdits() {
        guard let session, session.hasPendingText else { return }
        reconcile.cancel()
        takeEdits(from: session)
    }

    // MARK: - Content

    private func state(for text: String) -> TextViewState {
        let theme = IDEEditorTheme.shared.current
        let lineHeightMultiplier = preferences.map { CGFloat($0.lineHeightMultiplier) } ?? TextView.defaultLineHeightMultiplier
        if let identifier = session?.languageIdentifier,
           let url = session?.excerpts.first?.url,
           let language = IDELanguageSupport.language(forIdentifier: identifier, fileURL: url) {
            return TextViewState(text: text, theme: theme, lineHeightMultiplier: lineHeightMultiplier, language: language)
        }
        return TextViewState(text: text, theme: theme, lineHeightMultiplier: lineHeightMultiplier)
    }

    private func loadText(keepingCaret: Bool) {
        guard let session else { return }
        let caret = textView.selectedRange.location
        isLoadingText = true
        textView.setState(state(for: session.layout.text))
        isLoadingText = false
        textView.isEditable = true
        applyDecorations()
        updateSummary()
        let length = (session.layout.text as NSString).length
        if keepingCaret {
            textView.selectedRange = NSRange(location: min(caret, length), length: 0)
        } else {
            // The first excerpt's first line, under its header.
            let start = session.layout.bodyStarts.first ?? 0
            textView.selectedRange = NSRange(location: min(start, length), length: 0)
        }
    }

    /// Line numbers, header bands and marks, from the session's layout.
    private func applyDecorations() {
        guard let session else { return }
        let layout = session.layout
        let width = String(layout.sourceLines.compactMap { $0 }.max() ?? 1).count
        textView.setGutterAnnotations(layout.sourceLines.enumerated().map { row, line in
            guard let line else { return nil }
            let text = String(line)
            let padded = String(repeating: " ", count: max(0, width - text.count)) + text
            return GutterAnnotation(id: row, text: padded, tooltip: "Open line \(line) in its file")
        })
        let band = IDEAppearance.NSToken.accent.withAlphaComponent(0.12).cgColor
        textView.lineBackgrounds = layout.headerRows.map { LineBackground(line: $0 + 1, lineCount: 1, color: band) }
        textView.highlightedRanges = layout.marks.map { mark in
            HighlightedRange(range: mark.range, color: Self.markColor(mark.kind), cornerRadius: 2)
        }
    }

    static func markColor(_ kind: IDEMultiBufferHit.Kind) -> NSColor {
        switch kind {
        case .match: NSColor.systemYellow.withAlphaComponent(0.35)
        case .error: NSColor.systemRed.withAlphaComponent(0.25)
        case .warning: NSColor.systemOrange.withAlphaComponent(0.25)
        case .information: NSColor.systemBlue.withAlphaComponent(0.2)
        }
    }

    private func updateSummary() {
        guard let session else { return }
        titleLabel.stringValue = session.title
        let excerpts = session.excerpts.count
        let files = session.fileCount
        var summary = "\(excerpts) \(excerpts == 1 ? "excerpt" : "excerpts") in \(files) \(files == 1 ? "file" : "files")"
        if session.isDirty {
            summary += " · edited, ⌘S writes the changes to the files"
        }
        summaryLabel.stringValue = summary
        needsLayout = true
    }

    private func takeEdits(from session: IDEMultiBufferSession) {
        guard session.takeEdits(from: textView.text) else { return }
        session.rebuildLayout()
        applyDecorations()
        updateSummary()
        onEdited?(session)
    }

    // MARK: - Editing

    /// The text of the lines `range` touches and the line after them, with where it starts.
    private func snippet(around range: NSRange) -> (text: String, start: Int)? {
        guard let first = textView.lspTextLocation(at: range.location),
              let last = textView.lspTextLocation(at: NSMaxRange(range)) else { return nil }
        let start = textView.location(atLSP: TextLocation(lineNumber: first.lineNumber, column: 0)) ?? 0
        let end = textView.location(atLSP: TextLocation(lineNumber: last.lineNumber + 2, column: 0)) ?? textView.documentLength
        guard end >= start, let text = textView.text(in: NSRange(location: start, length: end - start)) else { return nil }
        return (text, start)
    }

    fileprivate func shouldChange(_ range: NSRange, replacement: String) -> Bool {
        guard !isLoadingText, let session else { return true }
        guard let snippet = snippet(around: range) else { return false }
        let allowed = IDEMultiBufferLayout.allowsEdit(
            range: range,
            replacement: replacement,
            snippet: snippet.text,
            snippetStart: snippet.start,
            headerPrefix: session.headerPrefix
        )
        if !allowed { NSSound.beep() }
        return allowed
    }

    fileprivate func textDidChange() {
        guard !isLoadingText, let session else { return }
        session.hasPendingText = true
        reconcile.schedule(after: Self.reconcileDelay) { [weak self, weak session] in
            guard let self, let session, session === self.session, session.hasPendingText else { return }
            self.takeEdits(from: session)
        }
    }

    // MARK: - Navigation

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value else { return false }
        switch (Int(key), flags) {
        case (NSF4FunctionKey, []):
            jumpToSource(row: textView.lspTextLocation(at: textView.selectedRange.location)?.lineNumber ?? 0)
            return true
        default:
            return false
        }
    }

    /// Opens the file line a row of the text shows.
    private func jumpToSource(row: Int) {
        commitPendingEdits()
        guard let source = session?.source(atRow: row) else { return }
        onJumpToSource?(source.url, source.line)
    }

    @objc private func refreshPressed() {
        guard let session else { return }
        commitPendingEdits()
        onRefresh?(session)
    }

    private final class DelegateProxy: TextViewDelegate {
        weak var owner: IDEMultiBufferViewerView?

        func textViewDidChange(_ textView: TextView) {
            MainActor.assumeIsolated { owner?.textDidChange() }
        }

        func textView(_ textView: TextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            MainActor.assumeIsolated { owner?.shouldChange(range, replacement: text) ?? true }
        }
    }
}
