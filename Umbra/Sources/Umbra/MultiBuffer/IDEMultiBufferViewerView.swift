import AppKit
import Penumbra

/// A multibuffer tab's content, laid over the pane's editor while the tab is selected: a bar with
/// the tab's title, then one editor holding every excerpt under its file's header.
///
/// The text is edited in place. Edits that would break a header are refused as they are typed
/// (`IDEMultiBufferLayout.allowsEdit`), and the excerpts read the text back after a pause in
/// typing, so the gutter's file line numbers follow the edit. Writing the edits to the files is
/// the workspace's job (⌘S, Save All, closing the tab).
///
/// The header gutter's ⋯, the bar's expand button, ⌃⌥↑ and ⌃⌥↓ show more of the file around an
/// excerpt. The bar's cursor button puts a caret on every hit (multi-cursor editing across files).
@MainActor
final class IDEMultiBufferViewerView: NSView {
    private(set) var session: IDEMultiBufferSession?
    let textView = TextView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let refreshButton = NSButton()
    private let expandButton = NSButton()
    private let selectHitsButton = NSButton()
    /// The excerpts' languages, when they differ (``IDEMultiBufferSession/injections``).
    private let injections = IDEMultiBufferInjections()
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
    /// A file's text as it is now (its open buffer, else the disk), for showing more of it.
    var sourceText: ((URL) -> String?)?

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
        Self.configure(
            expandButton,
            symbol: "arrow.up.and.down",
            tip: "Show \(IDEMultiBufferExpansion.step) more lines around the excerpt at the caret (⌃⌥↑ above, ⌃⌥↓ below)",
            target: self,
            action: #selector(expandPressed)
        )
        Self.configure(
            selectHitsButton,
            symbol: "character.cursor.ibeam",
            tip: "Put a caret on every hit, to edit them all at once",
            target: self,
            action: #selector(selectHitsPressed)
        )
        for view in [titleLabel, summaryLabel, selectHitsButton, expandButton, refreshButton] as [NSView] {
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
            let row = click.line - 1
            if let session = self.session, session.layout.headerRows.contains(row) {
                // A header's ⋯: show more of the file on both sides.
                self.expand(rowOf: row, up: IDEMultiBufferExpansion.step, down: IDEMultiBufferExpansion.step)
            } else {
                self.jumpToSource(row: row)
            }
            return true
        }
        isHidden = true
    }

    private static func configure(_ button: NSButton, symbol: String, tip: String, target: AnyObject, action: Selector) {
        button.bezelStyle = .accessoryBarAction
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.isBordered = false
        button.toolTip = tip
        button.target = target
        button.action = action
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
        var buttonX = bounds.width - inset - buttonSize
        for button in [refreshButton, expandButton, selectHitsButton] {
            button.frame = CGRect(x: buttonX, y: (bar - buttonSize) / 2, width: buttonSize, height: buttonSize)
            buttonX -= buttonSize + 4
        }
        let titleWidth = min(titleLabel.intrinsicContentSize.width, max(0, bounds.width * 0.5))
        titleLabel.frame = CGRect(x: inset, y: (bar - 16) / 2, width: titleWidth, height: 16)
        let summaryX = titleLabel.frame.maxX + 10
        summaryLabel.frame = CGRect(x: summaryX, y: (bar - 15) / 2, width: max(0, selectHitsButton.frame.minX - 8 - summaryX), height: 15)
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

    /// Where the caret is, as a line of a file. Taken before the excerpts change, it puts the caret
    /// back on the same file line when lines around it moved.
    struct CaretAnchor {
        let url: URL
        let line: Int
        let column: Int
    }

    /// Lays the session's text out again: after a save or a reload changed the headers. With an
    /// anchor the caret goes back to that file line, else to the same offset.
    func reloadText(keeping anchor: CaretAnchor? = nil) {
        loadText(keepingCaret: true, anchor: anchor)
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
        if let session, let identifier = session.languageIdentifier,
           let language = IDELanguageSupport.language(forIdentifier: identifier, fileURL: session.hostLanguageURL) {
            guard session.isMixedLanguage else {
                return TextViewState(
                    text: text,
                    theme: theme,
                    lineHeightMultiplier: lineHeightMultiplier,
                    language: language,
                    languageProvider: IDEWorkspace.languageProvider
                )
            }
            // Excerpts in other languages: the host language parses the text (its comments hide the
            // headers), and each excerpt is injected in its own, the host colouring none of them.
            injections.set(session.injections.map {
                ManualLanguageInjection(utf16Range: $0.range, languageIdentifier: $0.languageIdentifier, source: .temporary)
            })
            return TextViewState(
                text: text,
                theme: theme,
                lineHeightMultiplier: lineHeightMultiplier,
                language: language,
                languageProvider: IDEWorkspace.languageProvider,
                manualInjectionProvider: injections
            )
        }
        return TextViewState(text: text, theme: theme, lineHeightMultiplier: lineHeightMultiplier)
    }

    private func loadText(keepingCaret: Bool, anchor: CaretAnchor? = nil) {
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
            // The caret stays on the same line of its file when the lines around it moved.
            let target = anchor.flatMap { self.location(of: $0) } ?? min(caret, length)
            textView.selectedRange = NSRange(location: min(target, length), length: 0)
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
        let headerTip = "Show \(IDEMultiBufferExpansion.step) more lines around this excerpt"
        textView.setGutterAnnotations(layout.sourceLines.enumerated().map { row, line in
            guard let line else {
                return GutterAnnotation(id: row, text: String(repeating: " ", count: max(0, width - 1)) + "⋯", tooltip: headerTip)
            }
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
            jumpToSource(row: caretRow)
            return true
        case (NSUpArrowFunctionKey, [.control, .option]):
            expand(rowOf: caretRow, up: IDEMultiBufferExpansion.step, down: 0)
            return true
        case (NSDownArrowFunctionKey, [.control, .option]):
            expand(rowOf: caretRow, up: 0, down: IDEMultiBufferExpansion.step)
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

    private var caretRow: Int {
        textView.lspTextLocation(at: textView.selectedRange.location)?.lineNumber ?? 0
    }

    // MARK: - Expanding and multi-cursor

    /// Shows more of the file around the excerpt that `row` belongs to.
    func expand(rowOf row: Int, up: Int, down: Int) {
        commitPendingEdits()
        let anchor = captureCaret()
        guard let session, let index = session.excerptIndex(atRow: row),
              let source = sourceText?(session.excerpts[index].url),
              session.expand(excerptAt: index, up: up, down: down, source: source) else {
            NSSound.beep()
            return
        }
        reloadText(keeping: anchor)
        onEdited?(session)
    }

    /// A caret on every hit still marked (excerpts edited since lose theirs).
    func selectAllHits() {
        commitPendingEdits()
        guard let session, !session.layout.marks.isEmpty else {
            NSSound.beep()
            return
        }
        textView.selectedRanges = session.layout.marks.map(\.range)
        focus()
    }

    /// The caret as a file line. Call it while the text still matches the session's layout (after
    /// `commitPendingEdits`, before the excerpts change).
    func captureCaret() -> CaretAnchor? {
        guard let session, !session.hasPendingText,
              let location = textView.lspTextLocation(at: textView.selectedRange.location) else { return nil }
        let row = location.lineNumber
        guard session.layout.sourceLines.indices.contains(row), let line = session.layout.sourceLines[row] else { return nil }
        return CaretAnchor(url: session.excerpts[session.layout.rowExcerpts[row]].url, line: line, column: location.column)
    }

    private func location(of anchor: CaretAnchor) -> Int? {
        guard let session, let row = session.row(showing: anchor.url, line: anchor.line),
              let start = textView.location(atLSP: TextLocation(lineNumber: row, column: 0)) else { return nil }
        let next = textView.location(atLSP: TextLocation(lineNumber: row + 1, column: 0)) ?? textView.documentLength + 1
        return min(start + anchor.column, max(start, next - 1))
    }

    @objc private func expandPressed() {
        expand(rowOf: caretRow, up: IDEMultiBufferExpansion.step, down: IDEMultiBufferExpansion.step)
    }

    @objc private func selectHitsPressed() {
        selectAllHits()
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

/// The multibuffer's language injections: one per excerpt, read by the parser off the main thread
/// and shifted by it across edits.
final class IDEMultiBufferInjections: ManualInjectionProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var injections: [ManualLanguageInjection] = []

    func set(_ newInjections: [ManualLanguageInjection]) {
        lock.lock()
        injections = newInjections
        lock.unlock()
    }

    func manualInjections() -> [ManualLanguageInjection] {
        lock.lock()
        defer { lock.unlock() }
        return injections
    }

    func manualInjectionsDidShift(_ shifted: [ManualLanguageInjection]) {
        set(shifted)
    }

    var hostYieldsToTemporaryInjections: Bool { true }
}
