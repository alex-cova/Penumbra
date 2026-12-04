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
    @Environment(IDEWorkspace.self) private var workspace

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ConsoleScrollView()
        scrollView.onReadEarlierOutput = onReadEarlierOutput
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
        context.coordinator.render(log, fontName: fontName, fontSize: fontSize, fullReplace: true)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        (scrollView as? ConsoleScrollView)?.onReadEarlierOutput = onReadEarlierOutput
        let fullReplace = context.coordinator.lastRunID != log.runID
            || context.coordinator.lastFontName != fontName
            || context.coordinator.lastFontSize != fontSize
        context.coordinator.render(log, fontName: fontName, fontSize: fontSize, fullReplace: fullReplace)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private final class ConsoleScrollView: NSScrollView {
        var onReadEarlierOutput: (() -> Void)?

        override func scrollWheel(with event: NSEvent) {
            if event.scrollingDeltaY > 0 { onReadEarlierOutput?() }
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

        func render(_ log: IDEProjectConsoleLog, fontName: String, fontSize: Double, fullReplace: Bool) {
            guard let textView, let textStorage = textView.textStorage else { return }
            let font = IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize))
            let wasAtBottom = isScrolledToBottom(textView)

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

            if wasAtBottom {
                textView.scrollToEndOfDocument(nil)
            }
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

        private static func attributedString(for text: String, line: IDEProjectConsoleLog.Line, font: NSFont) -> NSAttributedString {
            let color: NSColor
            switch line {
            case .process(let processLine):
                color = processLine.stream == .stderr ? IDEAppearance.NSToken.error : IDEAppearance.NSToken.foreground
            case .note:
                color = IDEAppearance.NSToken.muted
            }
            let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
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
final class IDEReadOnlyLogTextView: NSTextView {
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === self, modifiers == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c" where selectedRange().length > 0:
            copy(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }
}
