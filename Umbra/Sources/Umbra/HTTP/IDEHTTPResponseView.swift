import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI

/// Read-only live view of `IDEHTTPSupport.responseLog`, hosted as the "HTTP" tab in the bottom panel.
struct IDEHTTPResponseView: NSViewRepresentable {
    let log: HTTPResponseLog
    let fontName: String
    let fontSize: Double
    let themeID: String
    @Environment(\.ideBottomTabFocus) private var focusRequest

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = IDEAppearance.NSToken.editor

        let textView = IDEHTTPResponseTextView()
        textView.isEditable = false
        textView.isSelectable = true
        // ⌘F while this view has focus opens the find bar (`IDEWorkspace.showFind` routes it here).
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
        textView.delegate = context.coordinator
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.controlAccentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.installAppearanceObserver()
        context.coordinator.render(
            log,
            fontName: fontName,
            fontSize: fontSize,
            themeID: themeID,
            isDark: IDEAppearance.scheme.isDark,
            fullReplace: true
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let isDark = IDEAppearance.scheme.isDark
        let fullReplace = context.coordinator.lastRunID != log.runID
            || context.coordinator.lastFontName != fontName
            || context.coordinator.lastFontSize != fontSize
            || context.coordinator.lastThemeID != themeID
            || context.coordinator.lastIsDark != isDark
        context.coordinator.render(
            log,
            fontName: fontName,
            fontSize: fontSize,
            themeID: themeID,
            isDark: isDark,
            fullReplace: fullReplace
        )
        if let textView = context.coordinator.textView { focusRequest?.focusIfRequested(textView) }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var scrollView: NSScrollView?
        weak var textView: NSTextView?
        var lastRunID: UUID?
        var lastFontName: String?
        var lastFontSize: Double?
        var lastThemeID: String?
        var lastIsDark: Bool?
        private var lastLog: HTTPResponseLog?
        private var renderedLineCount = 0
        private var renderGeneration: UInt64 = 0
        private var asyncHighlightTasks: [Task<Void, Never>] = []
        private var appearanceObserver: IDEAppearanceObserver?

        func installAppearanceObserver() {
            guard appearanceObserver == nil else { return }
            appearanceObserver = IDEAppearanceObserver { [weak self] in
                self?.handleAppearanceChange()
            }
        }

        private func handleAppearanceChange() {
            let editorBackground = IDEAppearance.NSToken.editor
            let foreground = IDEAppearance.NSToken.foreground
            scrollView?.backgroundColor = editorBackground
            textView?.backgroundColor = editorBackground
            textView?.textColor = foreground
            textView?.insertionPointColor = foreground
            guard let log = lastLog,
                  let fontName = lastFontName,
                  let fontSize = lastFontSize,
                  let themeID = lastThemeID else { return }
            render(
                log,
                fontName: fontName,
                fontSize: fontSize,
                themeID: themeID,
                isDark: IDEAppearance.scheme.isDark,
                fullReplace: true
            )
        }

        func render(
            _ log: HTTPResponseLog,
            fontName: String,
            fontSize: Double,
            themeID: String,
            isDark: Bool,
            fullReplace: Bool
        ) {
            guard let textView, let textStorage = textView.textStorage else { return }
            let font = IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize))
            let syntaxTheme = IDEEditorTheme.shared.syntaxTheme(dark: isDark)
            let wasAtBottom = isScrolledToBottom(textView)

            lastLog = log
            if fullReplace {
                cancelAsyncHighlights()
                renderGeneration &+= 1
                textStorage.setAttributedString(NSAttributedString(string: ""))
                renderedLineCount = 0
                lastRunID = log.runID
                lastFontName = fontName
                lastFontSize = fontSize
                lastThemeID = themeID
                lastIsDark = isDark
            }

            if let httpView = textView as? IDEHTTPResponseTextView {
                httpView.logLines = log.lines
            }
            guard renderedLineCount < log.lines.count else { return }
            let newLines = log.lines[renderedLineCount...]
            let generation = renderGeneration
            for line in newLines {
                if textStorage.length > 0 {
                    textStorage.append(NSAttributedString(string: "\n"))
                }
                let lineStartOffset = textStorage.length
                let (attributed, pendingBody) = Self.attributedString(for: line, font: font, theme: syntaxTheme)
                textStorage.append(attributed)
                if let pendingBody {
                    scheduleAsyncBodyHighlight(
                        pendingBody,
                        lineStartOffset: lineStartOffset,
                        generation: generation,
                        font: font,
                        theme: syntaxTheme
                    )
                }
            }
            renderedLineCount = log.lines.count

            if wasAtBottom {
                textView.scrollToEndOfDocument(nil)
            }
        }

        private func cancelAsyncHighlights() {
            for task in asyncHighlightTasks {
                task.cancel()
            }
            asyncHighlightTasks.removeAll(keepingCapacity: true)
        }

        private func scheduleAsyncBodyHighlight(
            _ pending: HTTPResponseHighlighter.PendingAsyncBody,
            lineStartOffset: Int,
            generation: UInt64,
            font: NSFont,
            theme: PaletteTheme
        ) {
            let targetOffset = lineStartOffset + pending.localRange.location
            let body = pending.body
            let kind = pending.kind
            let task = Task { @MainActor [weak self] in
                let spans = await runDetached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return [HTTPResponseHighlightSpan]() }
                    return HTTPResponseHighlighter.bodySpans(for: body, kind: kind, theme: theme)
                }
                guard !Task.isCancelled, !spans.isEmpty,
                      let self,
                      self.renderGeneration == generation,
                      let textStorage = self.textView?.textStorage else { return }
                HTTPResponseHighlighter.apply(
                    spans: spans,
                    offset: targetOffset,
                    to: textStorage,
                    baseFont: font
                )
            }
            asyncHighlightTasks.append(task)
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.isFileURL else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return true
        }

        private func isScrolledToBottom(_ textView: NSTextView) -> Bool {
            guard let scrollView = textView.enclosingScrollView else { return true }
            let visibleMaxY = scrollView.contentView.bounds.maxY
            let documentHeight = scrollView.documentView?.bounds.height ?? 0
            return documentHeight - visibleMaxY < 24
        }

        private static func attributedString(
            for line: HTTPResponseLog.Line,
            font: NSFont,
            theme: PaletteTheme
        ) -> (NSAttributedString, HTTPResponseHighlighter.PendingAsyncBody?) {
            let color: NSColor
            switch line {
            case .savedFile(let url):
                let result = NSMutableAttributedString(string: line.text + "  ", attributes: [
                    .font: font,
                    .foregroundColor: IDEAppearance.NSToken.muted
                ])
                result.append(NSAttributedString(string: "Reveal in Finder", attributes: [
                    .font: font,
                    .link: url
                ]))
                return (result, nil)
            case .note, .request:
                color = IDEAppearance.NSToken.muted
            case .response(let text):
                let rendered = HTTPResponseHighlighter.highlightResponse(
                    text,
                    font: font,
                    theme: theme,
                    defaultForeground: IDEAppearance.NSToken.foreground
                )
                return (rendered.attributedString, rendered.pendingAsyncBody)
            case .error:
                color = NSColor.systemRed
            }
            return (NSAttributedString(string: line.text, attributes: [
                .font: font,
                .foregroundColor: color
            ]), nil)
        }
    }
}

/// HTTP response log. A click in a JSON body copies the path; Option-click copies the value.
final class IDEHTTPResponseTextView: IDEReadOnlyLogTextView {
    var logLines: [HTTPResponseLog.Line] = []

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard selectedRange().length == 0 else { return }
        guard let hit = HTTPJSONInspect.hit(inLog: logLines, utf16Offset: selectedRange().location) else {
            return
        }
        let text = event.modifierFlags.contains(.option) ? hit.value : hit.path
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
