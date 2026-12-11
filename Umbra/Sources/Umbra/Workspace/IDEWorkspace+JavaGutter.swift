import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

/// What a Java file's gutter shows besides breakpoints, from one refresh. The run buttons are the
/// active provider's ``IDERunnableLocation``s, the same lines a `main` or a test used to occupy.
struct JavaGutterContent {
    let fileURL: URL
    let locations: [IDERunnableLocation]
    var testOutcomes: [Int: GradleTestEvent.Outcome] = [:]
}

/// The Java gutter: breakpoint decorations, run and test buttons, and their menus.
extension IDEWorkspace {
    private static let breakpointDecorationPrefix = "breakpoint:"

    // MARK: - Java gutter

    /// The file the pane holding `textView` shows now.
    func documentURL(shownIn textView: TextView) -> URL? {
        workbench.panes.first { hostCache.peek($0.id)?.textView === textView }?.selectedDocument?.url?.standardizedFileURL
    }

    func applyJavaGutter(_ gutter: JavaGutterContent, to textView: TextView) {
        // A refresh that finishes after the pane moved to another file must not paint this one's.
        guard documentURL(shownIn: textView) == gutter.fileURL.standardizedFileURL else { return }
        applyExecutionLineBackground(to: textView, shownFile: gutter.fileURL)
        let fileBreakpoints = breakpointStore.breakpoints(forFile: gutter.fileURL, project: project.rootURL)
        var decorations = fileBreakpoints.map(breakpointDecoration)
        decorations.append(contentsOf: runDecorations(gutter.locations, testOutcomes: gutter.testOutcomes))
        textView.setGutterDecorations(decorations)
        textView.gutterDecorationHandler = { [weak self, weak textView] line in
            guard let self, let textView else { return }
            self.javaGutterDecorationClicked(line: line, gutter: gutter, textView: textView)
        }
        textView.gutterLineClickHandler = { [weak self, weak textView] click in
            guard let self, let textView else { return false }
            return self.javaGutterLineClicked(click, gutter: gutter, textView: textView)
        }
        let shownIDs = Set(fileBreakpoints.map(\.id))
        textView.gutterDecorationsDidMove = { [weak self, weak textView] decorations in
            guard let self, let textView,
                  self.documentURL(shownIn: textView) == gutter.fileURL.standardizedFileURL else { return }
            self.breakpointDecorationsMoved(decorations, shownIDs: shownIDs, file: gutter.fileURL)
        }
    }

    /// Red for a breakpoint that stops, orange for one that only logs, grey when disabled or
    /// muted; a `?` when it has a condition, a check once the debugger placed it. Drawn in place
    /// of the line number, so a click on it reaches `javaGutterLineClicked`.
    func breakpointDecoration(_ breakpoint: JavaBreakpoint) -> GutterDecoration {
        let active = breakpoint.isEnabled && !breakpointsMuted
        let logOnly = breakpoint.suspendPolicy == .none
        let color: NSColor = active ? (logOnly ? .systemOrange : .systemRed) : .systemGray
        let symbol = logOnly ? (breakpoint.isEnabled ? "diamond.fill" : "diamond") : (breakpoint.isEnabled ? "circle.fill" : "circle")
        let verified = debugger.java.isActive ? debugger.java.breakpointVerification[breakpoint.id] : nil
        var badge: String?
        if breakpoint.isEnabled {
            badge = breakpoint.activeCondition != nil ? "questionmark" : (verified == true ? "checkmark" : nil)
        }
        var label = breakpoint.isEnabled ? "Breakpoint" : "Disabled breakpoint"
        if let condition = breakpoint.activeCondition { label += ", when \(condition)" }
        if breakpointsMuted { label += " (muted)" }
        return GutterDecoration(
            line: breakpoint.line,
            symbolName: symbol,
            accessibilityLabel: label,
            tintColor: color.cgColor,
            badgeSymbolName: badge,
            placement: .lineNumber,
            id: Self.breakpointDecorationPrefix + breakpoint.id.uuidString
        )
    }

    /// One run button per line. A breakpoint's line keeps its run button: the breakpoint is drawn
    /// in the line number and the button right of it. The first location on a line wins.
    private func runDecorations(
        _ locations: [IDERunnableLocation], testOutcomes: [Int: GradleTestEvent.Outcome] = [:]
    ) -> [GutterDecoration] {
        var occupied = Set<Int>()
        let green = NSColor.systemGreen.cgColor
        var decorations: [GutterDecoration] = []
        for location in locations where occupied.insert(location.line).inserted {
            let symbol: String
            let label: String
            switch location.kind {
            case .entryPoint:
                symbol = "play.fill"
                label = "Run \(location.title)"
            case .test:
                symbol = "play.circle"
                label = "Run \(location.title)"
            case .testGroup:
                symbol = "play.circle.fill"
                label = "Run the tests in \(location.title)"
            case .preview:
                symbol = "eye.circle"
                label = "Show the preview \(location.title)"
            }
            var isPreview = false
            if case .preview = location.kind { isPreview = true }
            let outcome = location.kind == .test || location.kind == .testGroup ? testOutcomes[location.line] : nil
            let badge: String? = switch outcome {
            case .passed: "checkmark"
            case .failed, .aborted: "xmark"
            case .skipped: "minus"
            default: nil
            }
            let status = outcome.map { ", previous result \($0.rawValue)" } ?? ""
            decorations.append(GutterDecoration(
                line: location.line, symbolName: symbol, accessibilityLabel: label + status,
                tintColor: isPreview ? NSColor.systemBlue.cgColor : green, badgeSymbolName: badge,
                placement: .lineMarkerColumn
            ))
        }
        return decorations
    }

    /// Run buttons for a file that is not Java: no breakpoints, no line-number clicks.
    func applyRunLocationGutter(
        fileURL: URL, locations: [IDERunnableLocation], testOutcomes: [Int: GradleTestEvent.Outcome] = [:], to textView: TextView
    ) {
        guard documentURL(shownIn: textView) == fileURL.standardizedFileURL else { return }
        let gutter = JavaGutterContent(fileURL: fileURL, locations: locations)
        textView.setGutterDecorations(runDecorations(locations, testOutcomes: testOutcomes))
        textView.gutterDecorationHandler = { [weak self, weak textView] line in
            guard let self, let textView else { return }
            guard let location = gutter.locations.first(where: { $0.line == line }) else { return }
            self.showRunnableLocationMenu(location, file: fileURL, in: textView)
        }
        textView.gutterLineClickHandler = nil
        textView.gutterDecorationsDidMove = nil
        textView.alwaysShowGutterDecorationColumn = false
    }

    /// A click on a decoration: a run button opens its Run / Debug menu, a breakpoint goes. The
    /// run button wins on a line with both; a breakpoint only lands here without line numbers.
    private func javaGutterDecorationClicked(line: Int, gutter: JavaGutterContent, textView: TextView) {
        if let location = gutter.locations.first(where: { $0.line == line }) {
            showRunnableLocationMenu(location, file: gutter.fileURL, in: textView)
            return
        }
        if let breakpoint = lineBreakpoint(at: line, file: gutter.fileURL) {
            removeBreakpoint(breakpoint)
        }
    }

    /// The Run / Debug menu for a provider location. Modify Run Configuration is offered when the
    /// provider has a configuration for it, which Java does for a `main`.
    private func showRunnableLocationMenu(_ location: IDERunnableLocation, file: URL, in textView: TextView) {
        guard let provider = activeRunProvider else { return }
        let document = gutterRunDocument(file: file, textView: textView)
        if case .preview = location.kind {
            // A preview is shown, not run: no Run / Debug menu.
            provider.run(document, location: location, mode: .run)
            return
        }
        let modify: (() -> Void)? = provider.canEditRunConfiguration(location)
            ? { provider.editRunConfiguration(document, location: location) }
            : nil
        let menu = IDERunGutterMenu.make(
            title: location.title,
            keymapPreset: preferences.keymapPreset,
            run: { provider.run(document, location: location, mode: .run) },
            debug: { provider.run(document, location: location, mode: .debug) },
            coverage: provider.supportsInstrumentation(at: location)
                ? { provider.run(document, location: location, instrumentation: .coverage) } : nil,
            profile: provider.supportsInstrumentation(at: location)
                ? { provider.run(document, location: location, instrumentation: .profile) } : nil,
            modify: modify
        )
        let historyItems = gradleTestHistoryItems(for: location, file: file)
        if !historyItems.isEmpty {
            menu.addItem(.separator())
            historyItems.forEach(menu.addItem)
        }
        IDERunGutterMenu.popUp(menu, in: textView)
    }

    private func gradleTestHistoryItems(for location: IDERunnableLocation, file: URL) -> [NSMenuItem] {
        guard gradle.isActive, location.kind == .test || location.kind == .testGroup,
              let summary = testResults.gradle.summary, summary.state != .running else { return [] }
        return [
            IDEClosureMenuItem(title: "Rerun Last Gradle Test Run") { [weak self] in
                self?.javaRun.retryGradleTests(.complete)
            },
            IDEClosureMenuItem(title: "Show Previous Result") { [weak self] in
                guard let self else { return }
                self.showTestResults()
                Task {
                    guard let declaration = await self.javaSupport.tests(for: file) else { return }
                    let method = location.kind == .test ? declaration.methods.first { $0.line == location.line } : nil
                    self.testResults.gradle.showPreviousResult(for: declaration, method: method)
                }
            }
        ]
    }

    private func gutterRunDocument(file: URL, textView: TextView) -> IDERunDocument {
        let language = workbench.panes.first { hostCache.peek($0.id)?.textView === textView }?.selectedDocument?.languageIdentifier
        return IDERunDocument(
            url: file, languageIdentifier: language,
            caretUTF16Offset: textView.selectedRange.location, text: textView.text
        )
    }

    /// A click on a line number or an empty part of the decoration column adds or removes a
    /// breakpoint; a right click opens the breakpoint's properties, or the line's menu. A right
    /// click on a run button opens the line's menu even when the line has a breakpoint.
    private func javaGutterLineClicked(_ click: GutterLineClick, gutter: JavaGutterContent, textView: TextView) -> Bool {
        let breakpoint = lineBreakpoint(at: click.line, file: gutter.fileURL)
        if click.isSecondary {
            if let breakpoint, click.decoration?.placement != .lineMarkerColumn {
                showBreakpointPopover(breakpoint, in: textView, focusCondition: false)
            } else {
                showGutterLineMenu(click, gutter: gutter, textView: textView)
            }
            return true
        }
        if let breakpoint {
            removeBreakpoint(breakpoint)
        } else {
            addLineBreakpoint(atLine: click.line, file: gutter.fileURL, in: textView)
        }
        return true
    }

    private func showGutterLineMenu(_ click: GutterLineClick, gutter: JavaGutterContent, textView: TextView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let toggle = IDEClosureMenuItem(title: "Toggle Line Breakpoint") { [weak self, weak textView] in
            guard let self, let textView else { return }
            if let breakpoint = self.lineBreakpoint(at: click.line, file: gutter.fileURL) {
                self.removeBreakpoint(breakpoint)
            } else {
                self.addLineBreakpoint(atLine: click.line, file: gutter.fileURL, in: textView)
            }
        }
        IDERunGutterMenu.showShortcut(IDEMenuShortcuts.shortcut(for: .toggleBreakpoint, in: preferences.keymapPreset), on: toggle)
        menu.addItem(toggle)
        menu.addItem(IDEClosureMenuItem(title: "Add Conditional Breakpoint…") { [weak self, weak textView] in
            guard let self, let textView,
                  let breakpoint = self.addLineBreakpoint(atLine: click.line, file: gutter.fileURL, in: textView) else { return }
            self.showBreakpointPopover(breakpoint, in: textView, focusCondition: true)
        })
        var runItems: [NSMenuItem] = []
        if let location = gutter.locations.first(where: { $0.line == click.line }), let provider = activeRunProvider {
            let document = gutterRunDocument(file: gutter.fileURL, textView: textView)
            if case .preview = location.kind {
                runItems = [IDEClosureMenuItem(title: "Show Preview ‘\(location.title)’") {
                    provider.run(document, location: location, mode: .run)
                }]
            } else {
                runItems = IDERunGutterMenu.items(
                    title: location.title,
                    keymapPreset: preferences.keymapPreset,
                    run: { provider.run(document, location: location, mode: .run) },
                    debug: { provider.run(document, location: location, mode: .debug) },
                    coverage: provider.supportsInstrumentation(at: location)
                        ? { provider.run(document, location: location, instrumentation: .coverage) } : nil,
                    profile: provider.supportsInstrumentation(at: location)
                        ? { provider.run(document, location: location, instrumentation: .profile) } : nil
                )
            }
            let historyItems = gradleTestHistoryItems(for: location, file: gutter.fileURL)
            if !historyItems.isEmpty {
                runItems.append(.separator())
                runItems += historyItems
            }
            if provider.canEditRunConfiguration(location) {
                runItems.append(.separator())
                runItems.append(IDEClosureMenuItem(title: "Modify Run Configuration…") {
                    provider.editRunConfiguration(document, location: location)
                })
            }
        }
        if !runItems.isEmpty {
            menu.addItem(.separator())
            runItems.forEach(menu.addItem)
        }
        if gitStatus.isRepository {
            menu.addItem(.separator())
            menu.addItem(IDEClosureMenuItem(title: blame.isEnabled(for: gutter.fileURL) ? "Close Annotations" : "Annotate with Git Blame") { [weak self] in
                self?.toggleGitBlame()
            })
        }
        NSMenu.popUpContextMenu(menu, with: click.event, for: textView)
    }

    func lineBreakpoint(at line: Int, file: URL) -> JavaBreakpoint? {
        breakpointStore.breakpoints(forFile: file, project: project.rootURL).first { $0.line == line }
    }

    /// Adds a line breakpoint, refusing a line with no code on it (blank, a comment, an import).
    @discardableResult
    func addLineBreakpoint(atLine line: Int, file: URL, in textView: TextView) -> JavaBreakpoint? {
        if let existing = lineBreakpoint(at: line, file: file) { return existing }
        if let text = Self.lineText(line, in: textView), !Self.canHoldBreakpoint(text) {
            host(for: workbench.activePaneID).intelligenceController?.showHint("No code on line \(line) to stop at")
            return nil
        }
        guard let breakpoint = breakpointStore.toggle(atLine: line, file: file, project: project.rootURL) else { return nil }
        refreshBreakpoints()
        refreshBreakpointGutters()
        return breakpoint
    }

    /// The line's text, at most 400 characters; nil when it cannot be read (the check is skipped).
    private static func lineText(_ line: Int, in textView: TextView) -> String? {
        guard line >= 1, line <= textView.lineCount,
              let start = textView.location(at: TextLocation(lineNumber: line - 1, column: 0)) else { return nil }
        let next = line < textView.lineCount ? textView.location(at: TextLocation(lineNumber: line, column: 0)) : nil
        let length = min(max(0, (next ?? start + 400) - start), 400)
        return textView.text(in: NSRange(location: start, length: length))
    }

    /// Whether a line could have code a breakpoint stops at: not blank, a comment or a declaration
    /// that compiles to nothing.
    nonisolated static func canHoldBreakpoint(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        for prefix in ["//", "/*", "*", "import ", "package ", "@"] where trimmed.hasPrefix(prefix) {
            return false
        }
        return true
    }

    /// Keeps the store's lines in step with the gutter after an edit moved breakpoints; one on a
    /// deleted line goes with it.
    private func breakpointDecorationsMoved(_ decorations: [GutterDecoration], shownIDs: Set<UUID>, file: URL) {
        var lines: [UUID: Int] = [:]
        for decoration in decorations {
            guard let id = decoration.id, id.hasPrefix(Self.breakpointDecorationPrefix),
                  let uuid = UUID(uuidString: String(id.dropFirst(Self.breakpointDecorationPrefix.count))) else { continue }
            lines[uuid] = decoration.line
        }
        let removed = shownIDs.subtracting(lines.keys)
        if breakpointStore.moveLines(in: file, to: lines, removing: removed, project: project.rootURL) {
            refreshBreakpoints()
        }
    }

    static func simpleName(_ qualifiedName: String) -> String {
        String(qualifiedName.split(separator: ".").last ?? Substring(qualifiedName)).replacing("$", with: ".")
    }
}
