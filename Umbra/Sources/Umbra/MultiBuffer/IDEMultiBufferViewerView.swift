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
    var onReviewDiff: ((IDEMultiBufferRemoval) -> Void)?
    var onReviewConflicts: ((IDEMultiBufferSession) -> Void)?
    private let conflictButton = NSButton()
    private let reviewButton = NSButton()
    private let review = NSView()
    private let removalPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let diffButton = NSButton(title: "Open Diff", target: nil, action: nil)
    private let removedText = NSTextView.scrollableTextView()
    private let refreshButton = NSButton()
    private let expandButton = NSButton()
    private let selectHitsButton = NSButton()
    private let foldAllButton = NSButton()
    /// Folds each excerpt under its header; which ones start folded comes from the session.
    private let folding = IDEMultiBufferFoldingProvider()
    /// The excerpts' languages, when they differ (``IDEMultiBufferSession/injections``).
    private let injections = IDEMultiBufferInjections()
    private let delegateProxy = DelegateProxy()
    private let reconcile = Debouncer()
    private var preferences: IDEPreferences?
    /// True while the text is being set, so its change callbacks are not taken for edits.
    private var isLoadingText = false
    /// The text was laid out again and the editor's folds have not been matched to the session's yet.
    private var needsFoldReconcile = false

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
        textView.allowsSyntaxSelectionMove = { [weak self] source, target in
            guard let session = self?.session, !session.hasPendingText else { return false }
            return session.layout.bodyRanges.contains { body in
                body.location <= min(source.location, target.location)
                    && max(NSMaxRange(source), NSMaxRange(target)) <= NSMaxRange(body)
            }
        }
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
        Self.configure(
            foldAllButton,
            symbol: "rectangle.compress.vertical",
            tip: "Fold every excerpt under its header, or unfold them all if they are all folded",
            target: self,
            action: #selector(foldAllPressed)
        )
        conflictButton.bezelStyle = .accessoryBarAction
        conflictButton.target = self
        conflictButton.action = #selector(reviewConflicts)
        conflictButton.toolTip = "Compare unsaved excerpts with their changed source lines"
        conflictButton.isHidden = true
        addSubview(conflictButton)
        reviewButton.bezelStyle = .accessoryBarAction
        reviewButton.setButtonType(.toggle)
        reviewButton.target = self
        reviewButton.action = #selector(toggleReview)
        reviewButton.toolTip = "Review lines removed since HEAD"
        reviewButton.isHidden = true
        review.isHidden = true
        removalPicker.target = self
        removalPicker.action = #selector(displayRemoval)
        removalPicker.setAccessibilityLabel("Removed block in HEAD")
        diffButton.target = self
        diffButton.action = #selector(openRemovalDiff)
        if let preview = removedText.documentView as? NSTextView {
            preview.isEditable = false
            preview.isSelectable = true
            preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            preview.textContainerInset = NSSize(width: 8, height: 6)
            preview.setAccessibilityLabel("Removed text from HEAD")
        }
        review.addSubview(removalPicker)
        review.addSubview(diffButton)
        review.addSubview(removedText)
        addSubview(review)
        addSubview(reviewButton)
        for view in [titleLabel, summaryLabel, foldAllButton, selectHitsButton, expandButton, refreshButton] as [NSView] {
            addSubview(view)
        }
        textView.backgroundColor = IDEAppearance.NSToken.editor
        textView.theme = IDEEditorTheme.shared.current
        addSubview(textView)
        delegateProxy.owner = self
        textView.editorDelegate = delegateProxy
        textView.foldingProviderOverride = folding
        // The text is laid out again whenever the files move, which the editor's own undo cannot
        // follow: undo is the session's, by excerpt.
        textView.undoOverride = TextUndoOverride(
            undo: { [weak self] in MainActor.assumeIsolated { self?.performUndo(redo: false) } },
            redo: { [weak self] in MainActor.assumeIsolated { self?.performUndo(redo: true) } },
            canUndo: { [weak self] in MainActor.assumeIsolated { self?.canUndo ?? false } },
            canRedo: { [weak self] in MainActor.assumeIsolated { self?.canRedo ?? false } }
        )
        textView.addFoldObserver { [weak self] in
            MainActor.assumeIsolated { self?.foldsChanged() }
        }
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
        for button in [refreshButton, expandButton, selectHitsButton, foldAllButton] {
            button.frame = CGRect(x: buttonX, y: (bar - buttonSize) / 2, width: buttonSize, height: buttonSize)
            buttonX -= buttonSize + 4
        }
        let buttonWidth = reviewButton.isHidden ? 0 : reviewButton.intrinsicContentSize.width + 6
        let reviewX = foldAllButton.frame.minX - 8 - buttonWidth
        reviewButton.frame = CGRect(x: reviewX, y: 3, width: buttonWidth, height: 24)
        let conflictWidth = conflictButton.isHidden ? 0 : conflictButton.intrinsicContentSize.width + 6
        let end = reviewX - conflictWidth
        conflictButton.frame = CGRect(x: end, y: 3, width: conflictWidth, height: 24)
        let titleWidth = min(titleLabel.intrinsicContentSize.width, max(0, min(end - inset, bounds.width * 0.5)))
        titleLabel.frame = CGRect(x: inset, y: (bar - 16) / 2, width: titleWidth, height: 16)
        let summaryX = titleLabel.frame.maxX + 10
        summaryLabel.frame = CGRect(x: summaryX, y: (bar - 15) / 2, width: max(0, end - summaryX), height: 15)
        let height = review.isHidden ? 0 : min(260, bounds.height * 0.4)
        textView.frame = CGRect(x: 0, y: bar, width: bounds.width, height: max(0, bounds.height - bar - height))
        review.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
        let controlsY = max(0, height - 30)
        removalPicker.frame = CGRect(x: inset, y: controlsY, width: max(0, bounds.width - 125), height: 26)
        diffButton.frame = CGRect(x: bounds.width - 106, y: controlsY, width: 96, height: 26)
        removedText.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, controlsY - 3))
    }

    @objc private func reviewConflicts() {
        commitPendingEdits()
        if let session { onReviewConflicts?(session) }
    }

    /// The comparison is selectable for copying. Neither column is an editable buffer.
    static func conflictComparison(_ review: IDEMultiBufferSession.ConflictReview) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 660, height: 248))
        let columns = [("Current source", review.current), ("Staged excerpt", review.excerpt.text)]
        for (index, column) in columns.enumerated() {
            let x = CGFloat(index) * 336
            let label = NSTextField(labelWithString: column.0)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.frame = NSRect(x: x, y: 226, width: 324, height: 18)
            container.addSubview(label)
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: x, y: 0, width: 324, height: 220)
            scroll.borderType = .bezelBorder
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.isSelectable = true
                text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                text.textContainerInset = NSSize(width: 6, height: 6)
                text.string = column.1
                text.setAccessibilityLabel(column.0)
            }
            container.addSubview(scroll)
        }
        return container
    }

    @objc func toggleReview() {
        review.isHidden.toggle()
        reviewButton.state = review.isHidden ? .off : .on
        if review.isHidden {
            focus()
        } else {
            removalPicker.removeAllItems()
            for (index, removal) in (session?.removals ?? []).enumerated() {
                let path = IDEMultiBufferSession.relativePath(of: removal.url, root: session?.projectRoot)
                let lines = removal.headLines
                let label = lines.count == 1 ? "line \(lines.lowerBound + 1)" : "lines \(lines.lowerBound + 1)–\(lines.upperBound)"
                let suffix = removal.isTruncated ? " (truncated)" : ""
                removalPicker.addItem(withTitle: "\(index + 1) · HEAD · \(path) · \(label)\(suffix)")
            }
            displayRemoval()
        }
        needsLayout = true
    }

    private var selectedRemoval: IDEMultiBufferRemoval? {
        let index = removalPicker.indexOfSelectedItem
        guard let session, session.removals.indices.contains(index) else { return nil }
        return session.removals[index]
    }

    @objc private func displayRemoval() {
        guard let removal = selectedRemoval, let preview = removedText.documentView as? NSTextView else { return }
        preview.string = removal.preview
        preview.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    @objc private func openRemovalDiff() {
        if let selectedRemoval { onReviewDiff?(selectedRemoval) }
    }

    // MARK: - Showing

    func show(_ session: IDEMultiBufferSession, preferences: IDEPreferences) {
        self.preferences = preferences
        review.isHidden = true
        reviewButton.state = .off
        reviewButton.isHidden = session.removals.isEmpty
        reviewButton.title = "Removed (\(session.removals.count))"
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
        // Each excerpt folds under its header, whatever the editor's own folding setting says.
        textView.isLineFoldingEnabled = true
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
        // A selection inside one excerpt keeps its length (the headers around it may change length,
        // its own text does not).
        let selectionLength: Int = {
            let selection = textView.selectedRange
            guard selection.length > 0 else { return 0 }
            return session.layout.bodyRanges.contains {
                $0.location <= selection.location && NSMaxRange(selection) <= NSMaxRange($0)
            } ? selection.length : 0
        }()
        pushFoldState()
        needsFoldReconcile = true
        isLoadingText = true
        textView.setState(state(for: session.layout.text))
        isLoadingText = false
        textView.isEditable = true
        applyDecorations()
        updateSummary()
        let length = (session.layout.text as NSString).length
        if keepingCaret {
            // The caret stays on the same line of its file when the lines around it moved.
            var target = min(anchor.flatMap { self.location(of: $0) } ?? min(caret, length), length)
            // A caret inside a folded excerpt would type into lines nobody can see: it goes to the header.
            if let row = textView.lspTextLocation(at: target)?.lineNumber,
               let index = session.excerptIndex(atRow: row), session.isCollapsed(excerptAt: index),
               session.layout.headerRows.indices.contains(index),
               let header = textView.location(atLSP: TextLocation(lineNumber: session.layout.headerRows[index], column: 0)) {
                target = header
            }
            var keptLength = 0
            if selectionLength > 0, let body = session.layout.bodyRanges.last(where: { $0.location <= target }),
               target < NSMaxRange(body) {
                keptLength = min(selectionLength, NSMaxRange(body) - target)
            }
            textView.selectedRange = NSRange(location: target, length: keptLength)
        } else {
            // The first excerpt's first line, under its header.
            let start = session.layout.bodyStarts.first ?? 0
            textView.selectedRange = NSRange(location: min(start, length), length: 0)
        }
    }

    /// The editor's highlight for a mark. Its id comes from the mark, not from a fresh UUID: the
    /// editor compares ranges by id, so a random one made every read-back look like new marks and
    /// laid the whole multibuffer out again for ranges that had not changed.
    static func highlightedRange(for mark: IDEMultiBufferMark) -> HighlightedRange {
        HighlightedRange(id: "multibuffer-mark:\(mark.range.location):\(mark.range.length):\(mark.kind)",
                         range: mark.range, color: markColor(mark.kind), cornerRadius: 2)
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
            Self.highlightedRange(for: mark)
        }
    }

    static func markColor(_ kind: IDEMultiBufferHit.Kind) -> NSColor {
        switch kind {
        case .match: NSColor.systemYellow.withAlphaComponent(0.35)
        case .error: NSColor.systemRed.withAlphaComponent(0.25)
        case .warning: NSColor.systemOrange.withAlphaComponent(0.25)
        case .information: NSColor.systemBlue.withAlphaComponent(0.2)
        case .added: NSColor.systemGreen.withAlphaComponent(0.22)
        case .modified: NSColor.systemBlue.withAlphaComponent(0.25)
        case .deleted: NSColor.systemRed.withAlphaComponent(0.4)
        }
    }

    private func updateSummary() {
        guard let session else { return }
        conflictButton.isHidden = session.saveConflicts.isEmpty || !session.isDirty
        conflictButton.title = "Review Conflicts (\(session.saveConflicts.count))"
        selectHitsButton.isEnabled = session.layout.marks.contains { $0.kind != .deleted }
        titleLabel.stringValue = session.title
        let excerpts = session.excerpts.count
        let files = session.fileCount
        var summary = "\(excerpts) \(excerpts == 1 ? "excerpt" : "excerpts") in \(files) \(files == 1 ? "file" : "files")"
        if session.isDirty {
            let pending = Set(session.excerpts.lazy.filter(\.isDirty).map(\.url)).count
            if session.linkedSources.isEmpty {
                summary += " · ⌘S saves changes to \(pending) \(pending == 1 ? "file" : "files")"
            } else {
                summary += " · \(pending) staged"
            }
        }
        if !session.linkedSources.isEmpty {
            let count = session.linkedSources.count
            summary += " · \(count) linked \(count == 1 ? "editor" : "editors")"
        }
        summaryLabel.stringValue = summary
        needsLayout = true
    }

    private func takeEdits(from session: IDEMultiBufferSession) {
        guard session.takeEdits(from: textView.text) else { return }
        session.rebuildLayout()
        applyDecorations()
        syncFoldState()
        publishEdits(session)
    }

    /// The edit is already in the viewer. Live synchronization may additionally
    /// renumber headers. Map both ends of every selection across those headers.
    private func publishEdits(_ session: IDEMultiBufferSession) {
        let revision = session.headerRevision
        let old = session.layout
        onEdited?(session)
        guard self.session === session else { return }
        guard revision != session.headerRevision else {
            updateSummary()
            return
        }
        let updated = session.layout
        func remap(_ offset: Int) -> Int {
            var low = 0
            var high = old.bodyStarts.count
            while low < high {
                let middle = (low + high) / 2
                if old.bodyStarts[middle] <= offset { low = middle + 1 } else { high = middle }
            }
            let shift = low == 0 ? 0 : updated.bodyStarts[low - 1] - old.bodyStarts[low - 1]
            let limit = low < updated.bodyStarts.count ? updated.bodyStarts[low] : updated.text.utf16.count
            return min(offset + shift, limit)
        }
        let selections = textView.selectedRanges.map { range in
            let start = remap(range.location)
            return NSRange(location: start, length: remap(NSMaxRange(range)) - start)
        }
        let scroll = textView.contentOffset
        reloadText()
        textView.selectedRanges = selections
        textView.contentOffset = scroll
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
        guard let session else { return }
        let editable = session.layout.marks.filter { $0.kind != .deleted }
        guard !editable.isEmpty else {
            NSSound.beep()
            return
        }
        // A hit in a folded excerpt would take its caret into hidden lines: those excerpts open first.
        let hitExcerpts = Set(editable.compactMap { mark in
            textView.lspTextLocation(at: mark.range.location).flatMap { session.excerptIndex(atRow: $0.lineNumber) }
        })
        if session.expandCollapsed(hitExcerpts) {
            reloadText(keeping: captureCaret())
        }
        textView.selectedRanges = editable.map(\.range)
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

    // MARK: - Undo

    private var canUndo: Bool {
        guard let session else { return false }
        return session.hasPendingText || session.undoHistory.canUndo
    }

    private var canRedo: Bool {
        guard let session, !session.hasPendingText else { return false }
        return session.undoHistory.canRedo
    }

    /// ⌘Z and ⌘⇧Z: the typing since the last pause is a step first, then the newest step is played
    /// back into its excerpts and the text laid out again with the caret on its file line.
    private func performUndo(redo: Bool) {
        commitPendingEdits()
        guard let session else { return }
        let anchor = captureCaret()
        guard let touched = redo ? session.redoEdit() : session.undoEdit() else {
            NSSound.beep()
            return
        }
        reloadText(keeping: anchor)
        // A caret outside every excerpt the step changed goes to the first of them, so the change is seen.
        let caretRow = textView.lspTextLocation(at: textView.selectedRange.location)?.lineNumber ?? 0
        let caretExcerpt = session.excerptIndex(atRow: caretRow)
        let changed = session.excerpts.indices.filter { touched.contains(session.excerpts[$0].id) }
        if let first = changed.first, !changed.contains(caretExcerpt ?? -1), session.layout.bodyStarts.indices.contains(first) {
            textView.selectedRange = NSRange(location: session.layout.bodyStarts[first], length: 0)
        }
        publishEdits(session)
    }

    // MARK: - Folding

    /// Tells the fold provider which excerpts start folded, before the text is laid out.
    private func pushFoldState() {
        guard let session else { return }
        folding.configure(headerPrefix: session.headerPrefix, collapsed: session.collapsedFlags)
    }

    /// The editor's folds changed (the user folded or unfolded an excerpt, or a scan landed):
    /// the session remembers them so a reload can fold the same excerpts again.
    private func foldsChanged() {
        syncFoldState()
    }

    private func syncFoldState() {
        // Rows are the session's only while the text is what it read last, and a scan that is still
        // running has not described the new text yet.
        guard !isLoadingText, let session, !session.hasPendingText, !textView.isFoldScanPending else { return }
        let regions = textView.foldRegionStates
        guard !regions.isEmpty else { return }
        let stateByRow = Dictionary(regions.map { ($0.headerRow, $0.isCollapsed) }, uniquingKeysWith: { first, _ in first })
        if needsFoldReconcile {
            // The text was laid out again. The editor keeps the folds it had across that, so what
            // the session wants is put on it now, as one change (which comes back here).
            needsFoldReconcile = false
            var wanted: [Int: Bool] = [:]
            for (index, row) in session.layout.headerRows.enumerated() {
                let collapsed = session.isCollapsed(excerptAt: index)
                if stateByRow[row] != nil, stateByRow[row] != collapsed { wanted[row] = collapsed }
            }
            if !wanted.isEmpty {
                textView.setFoldRegionStates(wanted)
                return
            }
        }
        session.setCollapsed(session.layout.headerRows.map { stateByRow[$0] })
        pushFoldState()
    }

    @objc private func foldAllPressed() {
        guard session != nil else { return }
        commitPendingEdits()
        let states = textView.foldRegionStates
        guard !states.isEmpty else {
            NSSound.beep()
            return
        }
        _ = textView.perform(states.allSatisfy(\.isCollapsed) ? .expandAllRegions : .collapseAllRegions)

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
