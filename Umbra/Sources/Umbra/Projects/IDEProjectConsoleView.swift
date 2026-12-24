import AppKit
import JavaIntelligence
import SwiftUI

/// Read-only live view of `IDEJavaSupport.gradleConsole`, hosted as the "Gradle" tab in the bottom
/// panel (`IDETerminalPanel`). Renders incrementally as new lines arrive instead of replacing the
/// whole text on every update, so a long sync doesn't repeatedly rebuild the text storage.
struct IDEProjectConsoleView: NSViewRepresentable {
    let log: IDEProjectConsoleLog
    let fontName: String
    let fontSize: Double
    var onReadEarlierOutput: (() -> Void)? = nil
    var onScrollPastPage: ((_ earlier: Bool) -> Void)? = nil
    var scrollToEndOnReplacement: Bool? = nil
    /// Hosts a selection in bytes of the whole log instead of AppKit's page-local one.
    var byteSelection: IDEConsoleByteSelection? = nil
    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.ideBottomTabFocus) private var focusRequest

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ConsoleScrollView()
        scrollView.onReadEarlierOutput = onReadEarlierOutput
        scrollView.onScrollPastPage = onScrollPastPage
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = IDEAppearance.NSToken.editor

        let textView = IDEReadOnlyLogTextView()
        textView.isEditable = false
        textView.isSelectable = true
        // ⌘F while this view has focus opens its find bar (`IDEWorkspace.showFind` routes it here).
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = IDEAppearance.NSToken.editor
        textView.textColor = IDEAppearance.NSToken.foreground
        textView.insertionPointColor = IDEAppearance.NSToken.foreground
        textView.font = IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize))
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        textView.delegate = context.coordinator
        textView.isAutomaticLinkDetectionEnabled = false
        textView.linkTextAttributes = [
            .foregroundColor: IDEAppearance.NSToken.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        context.coordinator.onOpenLocation = { [weak workspace] path, line, column in
            workspace?.openConsoleLocation(path: path, line: line, column: column)
        }
        context.coordinator.textView = textView
        context.coordinator.byteSelection = byteSelection
        context.coordinator.render(log, fontName: fontName, fontSize: fontSize, fullReplace: true,
                                   scrollToEndOnReplacement: scrollToEndOnReplacement)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        (scrollView as? ConsoleScrollView)?.onReadEarlierOutput = onReadEarlierOutput
        (scrollView as? ConsoleScrollView)?.onScrollPastPage = onScrollPastPage
        context.coordinator.byteSelection = byteSelection
        if let textView = context.coordinator.textView { focusRequest?.focusIfRequested(textView) }
        let fullReplace = context.coordinator.lastRunID != log.runID
            || context.coordinator.lastFontName != fontName
            || context.coordinator.lastFontSize != fontSize
        context.coordinator.render(log, fontName: fontName, fontSize: fontSize, fullReplace: fullReplace,
                                   scrollToEndOnReplacement: scrollToEndOnReplacement)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private final class ConsoleScrollView: NSScrollView {
        var onReadEarlierOutput: (() -> Void)?
        var onScrollPastPage: ((_ earlier: Bool) -> Void)?

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY
            if delta > 0 { onReadEarlierOutput?() }
            if delta != 0, let document = documentView, let onScrollPastPage,
               event.momentumPhase.isEmpty, !event.phase.contains(.ended), !event.phase.contains(.cancelled) {
                let visible = documentVisibleRect
                if delta > 0, visible.minY <= document.bounds.minY + 1 {
                    onScrollPastPage(true)
                } else if delta < 0, visible.maxY >= document.bounds.maxY - 1 {
                    onScrollPastPage(false)
                }
            }
            super.scrollWheel(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var textView: NSTextView?
        var onOpenLocation: (String, Int, Int?) -> Void = { _, _, _ in }
        var lastRunID: UUID?
        var lastFontName: String?
        var lastFontSize: Double?
        private var lastSchemeID: String?
        /// How many lines of the run the text has been given, dropped ones included, so the next
        /// line to draw is number `renderedTotal`. A count of lines *in the log* would stall once the
        /// log is full: it stays at `maxLines` while old lines fall off the front.
        private var renderedTotal = 0
        /// Character counts of the lines in the text, oldest first; `lengths.last` is line
        /// `renderedTotal - 1`.
        private var lengths: [Int] = []
        /// Characters of the "earlier lines not shown" notice at the top of the text, or 0.
        private var noticeLength = 0
        private var noticeCount = 0
        var byteSelection: IDEConsoleByteSelection?
        /// True while this coordinator edits the text or the selection itself, so the delegate does not
        /// mistake AppKit's own selection adjustments for the reader's.
        private var isApplyingSelection = false
        private var renderedLog: IDEProjectConsoleLog?
        private var cachedMap: IDEGradleLogPageMap?
        private var isDragging = false

        func render(
            _ log: IDEProjectConsoleLog, fontName: String, fontSize: Double, fullReplace: Bool,
            scrollToEndOnReplacement: Bool? = nil
        ) {
            guard let textView, let textStorage = textView.textStorage else { return }
            let font = IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize))
            let wasAtBottom = isScrolledToBottom(textView)
            isApplyingSelection = true
            defer { isApplyingSelection = false }

            if fullReplace {
                textStorage.setAttributedString(NSAttributedString(string: ""))
                lengths = []
                noticeLength = 0
                noticeCount = 0
                renderedTotal = log.droppedCount
                lastRunID = log.runID
                lastFontName = fontName
                lastFontSize = fontSize
            }

            // Text for lines the log has since dropped goes; a line dropped before it was ever drawn is skipped.
            let firstRendered = renderedTotal - lengths.count
            if log.droppedCount > firstRendered {
                let drop = min(log.droppedCount - firstRendered, lengths.count)
                if drop > 0 {
                    let characters = lengths.prefix(drop).reduce(0, +)
                    textStorage.deleteCharacters(in: NSRange(location: noticeLength, length: characters))
                    lengths.removeFirst(drop)
                }
                renderedTotal = max(renderedTotal, log.droppedCount)
            }

            let start = renderedTotal - log.droppedCount
            if start < log.lines.count {
                let appended = NSMutableAttributedString()
                for line in log.lines[start...] {
                    let text = line.text + "\n"
                    appended.append(Self.attributedString(for: text, line: line, font: font))
                    lengths.append((text as NSString).length)
                }
                textStorage.append(appended)
                renderedTotal = log.totalLineCount
            }

            if log.droppedCount != noticeCount {
                let notice = log.droppedCount > 0
                    ? NSAttributedString(
                        string: "… \(log.droppedCount) earlier line\(log.droppedCount == 1 ? "" : "s") not shown\n",
                        attributes: [.font: font, .foregroundColor: IDEAppearance.NSToken.muted]
                    )
                    : NSAttributedString(string: "")
                textStorage.replaceCharacters(in: NSRange(location: 0, length: noticeLength), with: notice)
                noticeLength = notice.length
                noticeCount = log.droppedCount
            }

            recolorIfSchemeChanged(textStorage, log: log)
            if fullReplace, let scrollToEndOnReplacement {
                if scrollToEndOnReplacement {
                    textView.scrollToEndOfDocument(nil)
                } else {
                    textView.scrollToBeginningOfDocument(nil)
                }
            } else if wasAtBottom {
                textView.scrollToEndOfDocument(nil)
            }
            syncByteSelection(log, replaced: fullReplace)
        }

        /// The colours are attributes of the text, so a new scheme sets them again. Runs after the
        /// text caught up with the log, when `lengths` has one entry per piece the log holds.
        private func recolorIfSchemeChanged(_ storage: NSTextStorage, log: IDEProjectConsoleLog) {
            let schemeID = IDEAppearance.scheme.id
            guard lastSchemeID != schemeID else { return }
            defer { lastSchemeID = schemeID }
            guard lastSchemeID != nil, let textView else { return }
            IDEConsoleAppearance.applyChrome(to: textView)
            IDEConsoleAppearance.recolor(storage, pieces: [(noticeLength, IDEAppearance.NSToken.muted)])
            IDEConsoleAppearance.recolor(
                storage, from: noticeLength, pieces: zip(lengths, log.lines).map { ($0, Self.color(for: $1)) })
        }

        /// The map from the rendered page to bytes, rebuilt only after the text changed.
        func pageMap() -> IDEGradleLogPageMap? {
            if let cachedMap { return cachedMap }
            guard let renderedLog, let byteSelection else { return nil }
            let map = IDEGradleLogPageMap(lines: renderedLog.lines, noticeLength: noticeLength, bytes: byteSelection.pageBytes)
            cachedMap = map
            return map
        }

        /// Puts the logical selection back on the text after it changed: new output, a different
        /// page or a different selection. Text edits move AppKit's selection, so this always runs last.
        private func syncByteSelection(_ log: IDEProjectConsoleLog, replaced: Bool) {
            renderedLog = log
            cachedMap = nil
            guard let textView, let hooks = byteSelection else { return }
            if let view = textView as? IDEReadOnlyLogTextView {
                view.byteSelection = hooks
                view.pageMap = { [weak self] in self?.pageMap() }
                view.onDrag = { [weak self] in self?.setDragging($0) }
            }
            guard !isDragging else { return }
            let current = textView.selectedRange()
            guard let selection = hooks.selection, let map = pageMap() else {
                if current.length > 0 { textView.setSelectedRange(NSRange(location: current.location, length: 0)) }
                firePendingExtension(replaced)
                return
            }
            let target: NSRange
            if let range = map.nsRange(for: selection.range) {
                target = range
            } else if let sourced = map.sourcedUTF16Range {
                // Off the page: a caret at the edge the selection continues past.
                target = NSRange(location: selection.range.upperBound <= hooks.pageBytes.lowerBound ? sourced.lowerBound : sourced.upperBound, length: 0)
            } else {
                return
            }
            let clamped = NSIntersectionRange(target, NSRange(location: 0, length: textView.textStorage?.length ?? 0))
            let fixed = target.length == 0 ? NSRange(location: min(target.location, textView.textStorage?.length ?? 0), length: 0) : clamped
            if current != fixed { textView.setSelectedRange(fixed) }
            firePendingExtension(replaced)
        }

        /// The move that waited for a new page is the reader's own, so the delegate must see it.
        private func firePendingExtension(_ replaced: Bool) {
            guard replaced else { return }
            // Not inside this update: the change it makes is written to SwiftUI state, which a view
            // update would drop.
            DispatchQueue.main.async { [weak self] in
                self?.isApplyingSelection = false
                (self?.textView as? IDEReadOnlyLogTextView)?.firePendingExtension()
            }
        }

        func setDragging(_ dragging: Bool) {
            isDragging = dragging
            byteSelection?.onDragging(dragging)
        }

        /// The reader moved AppKit's selection (a drag, shift-arrows, a click): make it the logical one.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingSelection, let hooks = byteSelection, let textView, let map = pageMap() else { return }
            let native = textView.selectedRange()
            guard let raw = map.rawRange(for: native) else {
                if hooks.selection != nil { hooks.onChange(nil) }
                return
            }
            var next = IDEGradleLogSelection(anchor: raw.lowerBound, head: raw.upperBound)
            if let old = hooks.selection, let sourced = map.sourcedUTF16Range {
                if old.anchor < hooks.pageBytes.lowerBound, native.location <= sourced.lowerBound {
                    next = IDEGradleLogSelection(anchor: old.anchor, head: raw.upperBound)
                } else if old.anchor >= hooks.pageBytes.upperBound, NSMaxRange(native) >= sourced.upperBound {
                    next = IDEGradleLogSelection(anchor: old.anchor, head: raw.lowerBound)
                } else if old.anchor == raw.upperBound {
                    next = IDEGradleLogSelection(anchor: raw.upperBound, head: raw.lowerBound)
                }
            }
            if next != hooks.selection { hooks.onChange(next) }
        }

        /// Only auto-scroll while the reader hasn't scrolled up to look at earlier output --
        /// otherwise a fast-moving sync would yank the viewport back to the bottom mid-read.
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let location = IDEConsoleLocations.location(from: url) else { return false }
            onOpenLocation(location.path, location.line, location.column)
            return true
        }

        private func isScrolledToBottom(_ textView: NSTextView) -> Bool {
            guard let scrollView = textView.enclosingScrollView else { return true }
            let visibleMaxY = scrollView.contentView.bounds.maxY
            let documentHeight = scrollView.documentView?.bounds.height ?? 0
            return documentHeight - visibleMaxY < 24
        }

        private static func color(for line: IDEProjectConsoleLog.Line) -> NSColor {
            switch line {
            case .process(let processLine):
                processLine.stream == .stderr ? IDEAppearance.NSToken.error : IDEAppearance.NSToken.foreground
            case .note:
                IDEAppearance.NSToken.muted
            }
        }

        private static func attributedString(for text: String, line: IDEProjectConsoleLog.Line, font: NSFont) -> NSAttributedString {
            let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color(for: line)])
            // Compiler and test output names the file and line; process output only, never the notes the app writes.
            if case .process = line {
                for location in IDEConsoleLocations.locations(in: text) {
                    if let url = IDEConsoleLocations.url(for: location) {
                        result.addAttribute(.link, value: url, range: location.range)
                    }
                }
            }
            return result
        }
    }
}

/// A read-only log text view. It takes focus on a click and answers ⌘C and ⌘A itself, so copying
/// does not depend on the menu bar's Copy item finding this view in the responder chain (the editor
/// and the terminal share the window). The HTTP response log and the project consoles use it.
///
/// With `byteSelection` set (the Gradle console) the selection is a byte range of the whole log:
/// ⌘A, ⌘C, shift-click and shift-arrows at the edge of the page act on it instead of the page's text.
class IDEReadOnlyLogTextView: NSTextView {
    var byteSelection: IDEConsoleByteSelection?
    var pageMap: (() -> IDEGradleLogPageMap?)?
    var onDrag: ((Bool) -> Void)?
    private var pendingExtension: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    private var hasByteSelection: Bool { byteSelection?.selection != nil }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let hooks = byteSelection, let current = hooks.selection, event.modifierFlags.contains(.shift),
           let map = pageMap?() {
            // The anchor may be on another page, where AppKit's own shift-click has nothing to extend.
            let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            hooks.onChange(current.extended(to: map.boundary(atUTF16: index, isEnd: false)))
            return
        }
        guard byteSelection != nil else {
            super.mouseDown(with: event)
            return
        }
        onDrag?(true)
        defer { onDrag?(false) }
        super.mouseDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === self, modifiers == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c" where selectedRange().length > 0 || hasByteSelection:
            copy(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func selectAll(_ sender: Any?) {
        if let hooks = byteSelection { hooks.onSelectAll() } else { super.selectAll(sender) }
    }

    override func copy(_ sender: Any?) {
        if let hooks = byteSelection, hooks.selection != nil { hooks.onCopy() } else { super.copy(sender) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if hasByteSelection, let menu {
            menu.addItem(.separator())
            let item = NSMenuItem(title: "Export Selection…", action: #selector(exportSelection(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func exportSelection(_ sender: Any?) {
        byteSelection?.onExport()
    }

    // Extending past the first or last line asks for the neighbouring page, then repeats the move there.
    override func moveDownAndModifySelection(_ sender: Any?) {
        if !extendBeyondPage(forward: true, { super.moveDownAndModifySelection(sender) }) {
            super.moveDownAndModifySelection(sender)
        }
    }

    override func pageDownAndModifySelection(_ sender: Any?) {
        if !extendBeyondPage(forward: true, { super.pageDownAndModifySelection(sender) }) {
            super.pageDownAndModifySelection(sender)
        }
    }

    override func moveUpAndModifySelection(_ sender: Any?) {
        if !extendBeyondPage(forward: false, { super.moveUpAndModifySelection(sender) }) {
            super.moveUpAndModifySelection(sender)
        }
    }

    override func pageUpAndModifySelection(_ sender: Any?) {
        if !extendBeyondPage(forward: false, { super.pageUpAndModifySelection(sender) }) {
            super.pageUpAndModifySelection(sender)
        }
    }

    private func extendBeyondPage(forward: Bool, _ move: @escaping () -> Void) -> Bool {
        guard let hooks = byteSelection, hooks.selection != nil, hooks.canPage(forward) else { return false }
        let range = selectedRange()
        let length = (string as NSString).length
        let atEdge = forward ? NSMaxRange(range) >= length : range.location <= 0
        guard atEdge else { return false }
        pendingExtension = move
        hooks.onPage(forward)
        return true
    }

    /// Runs the move that was waiting for the adjacent page to load.
    func firePendingExtension() {
        guard let move = pendingExtension else { return }
        pendingExtension = nil
        move()
    }
}
