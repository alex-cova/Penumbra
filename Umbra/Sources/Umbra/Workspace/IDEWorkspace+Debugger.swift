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

/// The debugger's side of the workspace: the Java gutter (breakpoints, run buttons), breakpoint
/// properties, the editor's debug menu items, debugging tests, stepping beyond the basics,
/// watches and stream tracing.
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
        let verified = debugSession.isActive ? debugSession.breakpointVerification[breakpoint.id] : nil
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

    private func lineBreakpoint(at line: Int, file: URL) -> JavaBreakpoint? {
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

    private static func simpleName(_ qualifiedName: String) -> String {
        String(qualifiedName.split(separator: ".").last ?? Substring(qualifiedName)).replacing("$", with: ".")
    }

    /// Runs a command reached by a secondary key (``IDESecondaryShortcutMonitor``).
    func perform(_ command: IDEMenuCommand) {
        switch command {
        case .toggleBreakpoint: toggleBreakpointAtCaret()
        case .toggleSourceControl: toggleSourceControl()
        default: break
        }
    }

    /// Toggle Breakpoint (F3, ⌘F8 in the IntelliJ keymap) on the caret's line.
    func toggleBreakpointAtCaret() {
        guard let url = workbench.activePane.selectedDocument?.url, url.pathExtension.lowercased() == "java" else { return }
        let textView = host(for: workbench.activePaneID).textView
        let line = (textView.textLocation(at: textView.selectedRange.location)?.lineNumber ?? 0) + 1
        if let breakpoint = lineBreakpoint(at: line, file: url) {
            removeBreakpoint(breakpoint)
        } else {
            addLineBreakpoint(atLine: line, file: url, in: textView)
        }
    }

    // MARK: - Breakpoint properties

    func showBreakpointPopover(_ breakpoint: JavaBreakpoint, in textView: TextView, focusCondition: Bool) {
        breakpointPopover.present(
            breakpoint: breakpoint,
            workspace: self,
            focusCondition: focusCondition,
            in: textView
        )
    }

    func updateBreakpoint(_ breakpoint: JavaBreakpoint) {
        breakpointStore.update(breakpoint, project: project.rootURL)
        refreshBreakpoints()
        refreshBreakpointGutters()
    }

    func addBreakpoint(_ breakpoint: JavaBreakpoint) {
        breakpointStore.add(breakpoint, project: project.rootURL)
        refreshBreakpoints()
        refreshBreakpointGutters()
        selectedBreakpointID = breakpoint.id
    }

    func setBreakpointsMuted(_ muted: Bool) {
        breakpointStore.setMuted(muted, project: project.rootURL)
        refreshBreakpoints()
        refreshBreakpointGutters()
    }

    func toggleBreakpointsMuted() {
        setBreakpointsMuted(!breakpointsMuted)
    }

    /// Sends the breakpoints to a running debug session: added, changed, removed and disabled
    /// ones reach the program without restarting it.
    func syncBreakpointsToDebugger() {
        if debugSession.isActive {
            let breakpoints = breakpoints
            let muted = breakpointsMuted
            Task { await debugSession.sync(breakpoints, muted: muted) }
        }
        if dapDebugSession.isActive {
            let lines = enabledLineBreakpointsByPath()
            Task { await dapDebugSession.setLineBreakpoints(lines) }
        }
    }

    /// View Breakpoints (⇧⌘F8): the Breakpoints tab, on the caret line's breakpoint when it has one.
    func viewBreakpoints(select id: UUID? = nil) {
        if let id {
            selectedBreakpointID = id
        } else if let url = workbench.activePane.selectedDocument?.url {
            let textView = host(for: workbench.activePaneID).textView
            let line = (textView.textLocation(at: textView.selectedRange.location)?.lineNumber ?? 0) + 1
            if let breakpoint = lineBreakpoint(at: line, file: url) { selectedBreakpointID = breakpoint.id }
        }
        showSidebarTab(.breakpoints)
    }

    // MARK: - Editor context menu

    /// The Java editor's debug items: Toggle Line Breakpoint always; while stopped, Evaluate
    /// Expression, Add to Watches, Run to Cursor and Smart Step Into.
    func editorContextMenuItems(context: EditorContextMenuContext, paneID: UUID, url: URL?) -> [NSMenuItem] {
        guard let url, url.pathExtension.lowercased() == "java" else { return [] }
        let textView = host(for: paneID).textView
        let location = context.location ?? textView.selectedRange.location
        let line = (textView.textLocation(at: location)?.lineNumber ?? 0) + 1
        let preset = preferences.keymapPreset
        var items: [NSMenuItem] = []
        let toggle = IDEClosureMenuItem(title: lineBreakpoint(at: line, file: url) == nil ? "Add Line Breakpoint" : "Remove Line Breakpoint") {
            [weak self, weak textView] in
            guard let self, let textView else { return }
            if let breakpoint = self.lineBreakpoint(at: line, file: url) {
                self.removeBreakpoint(breakpoint)
            } else {
                self.addLineBreakpoint(atLine: line, file: url, in: textView)
            }
        }
        IDERunGutterMenu.showShortcut(IDEMenuShortcuts.shortcut(for: .toggleBreakpoint, in: preset), on: toggle)
        items.append(toggle)
        guard isDebuggerStopped else { return items }

        let selection = context.selectedRange ?? NSRange(location: location, length: 0)
        let expression: String? = {
            if selection.length > 0, let text = textView.text(in: selection)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty, !text.contains("\n") {
                return text
            }
            return IDEEvaluateExpressionScanner.expression(in: textView.text, selection: NSRange(location: location, length: 0))
        }()
        items.append(.separator())
        let evaluate = IDEClosureMenuItem(title: "Evaluate Expression…") { [weak self] in
            self?.showEvaluateExpression(prefill: expression)
        }
        IDERunGutterMenu.showShortcut(IDEMenuShortcuts.shortcut(for: .evaluateExpression, in: preset), on: evaluate)
        items.append(evaluate)
        if let expression {
            items.append(IDEClosureMenuItem(title: "Add to Watches") { [weak self] in self?.addWatch(expression) })
        }
        let runToCursor = IDEClosureMenuItem(title: "Run to Cursor") { [weak self] in
            self?.debugRunToCursor(file: url, line: line, force: false)
        }
        IDERunGutterMenu.showShortcut(IDEMenuShortcuts.shortcut(for: .debugRunToCursor, in: preset), on: runToCursor)
        items.append(runToCursor)
        items.append(IDEClosureMenuItem(title: "Force Run to Cursor") { [weak self] in
            self?.debugRunToCursor(file: url, line: line, force: true)
        })
        let smart = IDEClosureMenuItem(title: "Smart Step Into…") { [weak self] in self?.debugSmartStepInto() }
        IDERunGutterMenu.showShortcut(IDEMenuShortcuts.shortcut(for: .debugSmartStepInto, in: preset), on: smart)
        items.append(smart)
        return items
    }

    /// Evaluate Expression (⌥F8) opened with `prefill` in the field.
    func showEvaluateExpression(prefill: String?) {
        guard isDebuggerStopped else { return }
        showBottomTab(.debug)
        debugSession.requestEvaluationInput(prefilledWith: prefill)
    }

    // MARK: - Running and debugging tests

    func runTests(scope: JavaTestRunScope, title: String, recording: JavaRunConfiguration? = nil) {
        javaRun.runTests(scope: scope, title: title, recording: recording)
    }

    /// Runs tests under the debugger: Gradle starts the test JVM with `--debug-jvm`, which waits on
    /// the JDWP port until the adapter attaches, then the breakpoints stop in the tests. The
    /// results still arrive in the Test Results tab.
    func debugTests(scope: JavaTestRunScope, title: String, recording: JavaRunConfiguration? = nil) {
        let mavenRun = javaSupport.maven.isActive && !gradle.isActive
        guard project.rootURL != nil, gradle.isActive || mavenRun else {
            reportRunProblem("Debugging tests needs a Gradle project.")
            return
        }
        javaRun.recordTestRun(scope: scope, debug: true, from: recording)
        if mavenRun {
            guard !maven.isBusy else {
                reportRunProblem("Maven is busy. Stop the running goal first, then debug ‘\(title)’ again.")
                return
            }
        } else {
            let selected = JavaTestRunner.executionTaskPaths(scope: scope, model: gradle.model, debug: false)
            guard selected.count == 1, selected[0].hasPrefix(":") else {
                reportRunProblem("Debugging Gradle tests requires one qualified test task.")
                return
            }
            guard !gradle.isBusy, !javaRun.gradleTestLaunchPending else {
                reportRunProblem("Gradle is busy. Stop the running task first, then debug ‘\(title)’ again.")
                return
            }
        }
        let sourceFile: URL? = switch scope {
        case .testClass(let testClass): testClass.sourceFile
        case .testMethod(let method, _): method.sourceFile
        case .allInModule, .tests: nil
        }
        let classpath = sourceFile.flatMap { javaRun.runtimeClasspath(forFile: $0) } ?? []
        let maxLanguageLevel = javaRun.maxLanguageLevel
        Task { [self] in
            guard let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation else {
                reportRunProblem("No JDK found for debugging.")
                return
            }
            let breakpoints = breakpointStore.breakpoints(forProject: project.rootURL)
            let muted = breakpointsMuted
            showBottomTab(.debug)
            do {
                try await debugSession.prepareAdapter(javaHome: jdk.home)
            } catch {
                reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                return
            }
            gradleDebugActive = true
            dapDebugSession.retire()
            configureDebugSession()
            testResults.beginRun(label: "Debugging \(title)…", scope: scope, debug: true)
            let roots = debugSourceRoots()
            Task {
                await debugSession.attachForGradle(
                    suspendOnStart: false,
                    breakpoints: breakpoints,
                    muted: muted,
                    sourceRoots: roots,
                    classpath: classpath,
                    gradleIsRunning: { [weak self] in
                        mavenRun ? (self?.maven.isRunningGoals ?? false) : (self?.gradle.isRunningTasks ?? false)
                    }
                )
            }
            if mavenRun {
                javaRun.startMavenTests(scope: scope, debug: true)
            } else {
                javaRun.startGradleTests(scope: scope, debug: true, recording: recording)
            }
        }
    }

    /// Rerun (⌃⌥R in the Test Results tab): the last test run again, debugged if it was.
    func rerunTests(failedOnly: Bool, debug: Bool? = nil) {
        if gradle.isActive, testResults.gradle.summary != nil, debug != true {
            javaRun.retryGradleTests(failedOnly ? .failed : .complete)
            return
        }
        // A run another build system began (SwiftPM) repeats itself; it has no Gradle scope.
        if testResults.lastScope == nil, let handler = testResults.rerunHandler {
            handler(failedOnly)
            return
        }
        guard let last = testResults.lastScope else { return }
        let scope = failedOnly ? (testResults.failedScope ?? last) : last
        let title = testResults.title(for: scope)
        if debug ?? testResults.lastRunWasDebug {
            debugTests(scope: scope, title: title)
        } else {
            javaRun.runTests(scope: scope, title: title, instrumentation: testResults.lastInstrumentation)
        }
    }

    func openGradleTestSource(_ event: GradleTestEvent) {
        guard let root = gradle.rootURL, event.build == GradleBuildIdentity.canonicalPath(root),
              let type = event.className, let task = event.task else { return }
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            guard gradle.rootURL == root else { return }
            let declarations = classes.filter { $0.gradleTaskPath == task }
            if let method = declarations.lazy.flatMap(\.methods).first(where: {
                $0.className == type && $0.methodName == (event.methodName ?? event.name)
            }) {
                revealDebugStop(file: method.sourceFile, line: method.line)
            } else if let declaration = declarations.first(where: { $0.qualifiedName == type }) {
                revealDebugStop(file: declaration.sourceFile, line: 1)
            }
        }
    }

    func openGradleStackFrame(_ frame: IDEStackFrameReference, event: GradleTestEvent) {
        let root = gradle.rootURL.map { GradleBuildIdentity.canonicalPath($0) }
        guard event.build == root else { return }
        if let module = gradle.model?.subprojects.first(where: { $0.path == event.module }) {
            let testSet = module.testTasks.first(where: { $0.path == event.task })?.sourceSetName
            let ordered = module.sourceSets.filter { $0.name == testSet } + module.sourceSets.filter { $0.name != testSet }
            let path = frame.className.split(separator: ".").dropLast().joined(separator: "/")
            let relative = path.isEmpty ? frame.fileName : path + "/" + frame.fileName
            for source in ordered {
                for folder in source.sourceDirs {
                    let candidate = folder.appendingPathComponent(relative)
                    if FileManager.default.fileExists(atPath: candidate.path) {
                        revealDebugStop(file: candidate, line: frame.line)
                        return
                    }
                }
            }
        }
        openStackFrame(frame)
    }

    /// Opens a test case at the reported failure location, or at its method.
    func openTestSource(_ testCase: IDETestCaseResult) {
        if let file = testCase.sourceFile, let line = testCase.line, line > 0,
           FileManager.default.fileExists(atPath: file.path) {
            revealDebugStop(file: file, line: line)
            return
        }
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            let methodName = String(testCase.name.prefix { $0 != "(" && $0 != "[" && $0 != " " })
            if let method = classes.lazy.flatMap(\.methods).first(where: { $0.className == testCase.className && $0.methodName == methodName }) {
                revealDebugStop(file: method.sourceFile, line: method.line)
            } else if let file = testCase.sourceFile {
                revealDebugStop(file: file, line: testCase.line ?? 1)
            }
        }
    }

    /// Runs or debugs one test case from the Test Results tree.
    func runTestCase(_ testCase: IDETestCaseResult, debug: Bool) {
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            let methodName = String(testCase.name.prefix { $0 != "(" && $0 != "[" && $0 != " " })
            guard let testClass = classes.first(where: { $0.methods.contains { $0.className == testCase.className } }),
                  let method = testClass.methods.first(where: { $0.className == testCase.className && $0.methodName == methodName }) else {
                reportRunProblem("Cannot find the test ‘\(testCase.name)’ in the project.")
                return
            }
            let scope = JavaTestRunScope.testMethod(method, taskPath: testClass.gradleTaskPath)
            if debug { debugTests(scope: scope, title: "\(methodName)()") } else { runTests(scope: scope, title: "\(methodName)()") }
        }
    }

    /// Opens `File.java:N` of a stack frame: the class's package path under a source root.
    func openStackFrame(_ frame: IDEStackFrameReference) {
        var components = frame.className.split(separator: ".").map(String.init)
        components.removeLast()
        let relative = (components + [frame.fileName]).joined(separator: "/")
        for root in debugSourceRoots() {
            let candidate = root.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) {
                revealDebugStop(file: candidate, line: frame.line)
                return
            }
        }
        reportRunProblem("\(frame.fileName) is not in the project's sources.")
    }

    /// The test a Structure node stands for in the active test class: the class, or one method.
    func structureTestTarget(for node: StructureNode) -> (scope: JavaTestRunScope, title: String)? {
        guard let testClass = runEligibility.activeJavaTestClass, !testClass.methods.isEmpty else { return nil }
        let name = String(node.title.prefix { $0 != "(" && $0 != "<" && $0 != " " && $0 != ":" })
        switch node.kind {
        case .method:
            guard let method = testClass.methods.first(where: { $0.methodName == name }) else { return nil }
            return (.testMethod(method, taskPath: testClass.gradleTaskPath), "\(method.methodName)()")
        case .type:
            let simpleName = Self.simpleName(testClass.qualifiedName).split(separator: ".").last.map(String.init)
            guard name == simpleName else { return nil }
            return (.testClass(testClass), name)
        default:
            return nil
        }
    }

    /// Rerun in the Debug tool window: the last debugged tests, else the last configuration.
    func rerunDebugSession() {
        if testResults.lastRunWasDebug, testResults.lastScope != nil {
            rerunTests(failedOnly: false, debug: true)
        } else {
            debugLastConfiguration()
        }
    }

    // MARK: - Stepping

    func debugForceStepInto() { debugSession.forceStepInto() }
    func debugDropFrame() { debugSession.dropFrame() }

    /// Run to Cursor (⌥F9): to the caret's line in the active editor.
    func debugRunToCursor(force: Bool) {
        guard let url = workbench.activePane.selectedDocument?.url else { return }
        let textView = host(for: workbench.activePaneID).textView
        let line = (textView.textLocation(at: textView.selectedRange.location)?.lineNumber ?? 0) + 1
        debugRunToCursor(file: url, line: line, force: force)
    }

    func debugRunToCursor(file: URL, line: Int, force: Bool) {
        guard isDebuggerStopped else { return }
        debugSession.runToCursor(file: file.standardizedFileURL.path, line: line, force: force)
    }

    /// Smart Step Into (⇧F7): lists the calls on the stopped line and steps into the one picked.
    func debugSmartStepInto() {
        guard case .stopped(let file, let line, _) = debugSession.state, file.path.hasPrefix("/") else { return }
        let text = openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        Task { [self] in
            let calls = await Task.detached(priority: .userInitiated) { JavaCallSites.calls(onLine: line, in: text) }.value
            switch calls.count {
            case 0:
                debugSession.stepInto()
            case 1:
                debugSession.smartStepInto(methodName: calls[0].methodName)
            default:
                presentSmartStepChoices(calls)
            }
        }
    }

    private func presentSmartStepChoices(_ calls: [JavaLineCall]) {
        let menu = NSMenu(title: "Smart Step Into")
        menu.autoenablesItems = false
        let header = NSMenuItem(title: "Step Into", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for call in calls {
            menu.addItem(IDEClosureMenuItem(title: call.displayText) { [weak self] in
                self?.debugSession.smartStepInto(methodName: call.methodName)
            })
        }
        let textView = host(for: workbench.activePaneID).textView
        let caret = textView.caretRectInViewport(at: textView.selectedRange.location)
        menu.popUp(positioning: nil, at: NSPoint(x: caret.minX, y: caret.maxY + 2), in: textView)
    }

    /// Force Return: asks for the value when the method returns one, then returns it.
    func debugForceReturn() {
        guard isDebuggerStopped, let window else { return }
        Task { [weak self, alertPresenter] in
            guard let value = await alertPresenter.promptForText(
                "Force Return",
                detail: "The current method returns at once. Enter the value to return, or leave it empty for a void method.",
                placeholder: "Return value", confirm: "Return", isMonospaced: true, in: window),
                let self else { return }
            if let problem = await self.debugSession.forceReturn(expression: value) {
                self.reportRunProblem("Force Return: \(problem)")
            }
        }
    }

    /// Show Execution Point (⌥F10): back to the line the program is stopped at.
    func showExecutionPoint() {
        guard case .stopped(let file, let line, _) = debugSession.state, file.path.hasPrefix("/") else { return }
        revealDebugStop(file: file, line: line, selectsLine: false)
    }

    // MARK: - Execution line

    /// The band behind the line the program is stopped at, as IntelliJ paints it.
    nonisolated static let executionLineColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor

    /// The band for a text view showing `shownFile`: the stopped line when it is that file's.
    nonisolated static func executionLineBackgrounds(stopFile: URL?, stopLine: Int?, shownFile: URL?) -> [LineBackground] {
        guard let stopFile, let stopLine, stopLine >= 1, let shownFile,
              stopFile.standardizedFileURL == shownFile.standardizedFileURL else { return [] }
        return [LineBackground(line: stopLine, lineCount: 1, color: executionLineColor)]
    }

    /// The selected frame's file and line while the program is stopped. Frames only, not the
    /// session state: a teardown reports empty frames before the state changes.
    private var executionPoint: (file: URL, line: Int)? {
        if dapDebugSession.isStopped,
           let frame = dapDebugSession.frames.first(where: { $0.id == dapDebugSession.selectedFrameID }),
           let file = frame.file {
            return (file, frame.line)
        }
        guard isDebuggerStopped,
              let frame = debugSession.stackFrames.first(where: { $0.index == debugSession.selectedFrameIndex }),
              frame.filePath.hasPrefix("/") else { return nil }
        return (URL(fileURLWithPath: frame.filePath), frame.line)
    }

    /// Paints the execution line in every editor showing the stopped file and clears the others.
    func refreshExecutionLineBackgrounds() {
        for pane in workbench.panes {
            guard let textView = hostCache.peek(pane.id)?.textView else { continue }
            applyExecutionLineBackground(to: textView, shownFile: pane.selectedDocument?.url)
        }
    }

    func applyExecutionLineBackground(to textView: TextView, shownFile: URL?) {
        let point = executionPoint
        // Coverage first, the execution line over it: both live in `lineBackgrounds`, so the host
        // merges them (a replace would drop one whenever the other refreshes).
        var bands = coverageLineBackgrounds(forFile: shownFile)
            + Self.executionLineBackgrounds(stopFile: point?.file, stopLine: point?.line, shownFile: shownFile)
        // The profiler's hot lines go where nothing else is painted: coverage and the stopped line
        // matter more, and bands may not overlap.
        bands = profileHeatBackgrounds(forFile: shownFile, avoiding: bands) + bands
        if textView.lineBackgrounds != bands { textView.lineBackgrounds = bands }
    }

    // MARK: - Inline values

    /// Shows the selected frame's locals at the end of the lines that last set them, as IntelliJ's
    /// inline debugger does; clears them when the program runs on. Only the stopped method's lines
    /// are looked at, once per stop or frame change.
    func refreshInlineDebugValues() {
        for pane in workbench.panes {
            if let textView = hostCache.peek(pane.id)?.textView, !textView.supplementaryInlayHints.isEmpty {
                textView.supplementaryInlayHints = []
            }
        }
        guard isDebuggerStopped,
              let frame = debugSession.stackFrames.first(where: { $0.index == debugSession.selectedFrameIndex }),
              frame.filePath.hasPrefix("/") else { return }
        let file = URL(fileURLWithPath: frame.filePath).standardizedFileURL
        let values = debugSession.variables.filter { $0.name != nil && $0.name != "this" }
        guard !values.isEmpty,
              let pane = workbench.panes.first(where: { $0.selectedDocument?.url?.standardizedFileURL == file }),
              let textView = hostCache.peek(pane.id)?.textView else { return }
        textView.supplementaryInlayHints = Self.inlineValueHints(
            values.map { ($0.name ?? "", $0.value) }, stopLine: frame.line, text: textView.text
        )
    }

    /// One hint per line, at its end: `name = value` for each local whose last mention at or above
    /// `stopLine`, within the method, is on that line.
    nonisolated static func inlineValueHints(_ values: [(name: String, value: String)], stopLine: Int, text: String) -> [InlayHint] {
        let string = text as NSString
        // The lines up to the stop line, without their line breaks.
        var lineRanges: [NSRange] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byLines, .substringNotRequired]) {
            _, range, _, stop in
            lineRanges.append(range)
            if lineRanges.count >= stopLine { stop.pointee = true }
        }
        guard stopLine >= 1, lineRanges.count >= stopLine else { return [] }
        // Back to the method's signature, at most 200 lines.
        var firstLine = max(1, stopLine - 200)
        for line in stride(from: stopLine, through: firstLine, by: -1) {
            let content = string.substring(with: lineRanges[line - 1])
            if content.range(of: #"^\s*(?:(?:public|private|protected|static|final|synchronized|abstract)\s+)*[\w<>\[\],.? ]+\s+\w+\s*\([^;]*$"#,
                             options: .regularExpression) != nil,
               content.range(of: #"^\s*(if|for|while|switch|catch|return|else|new)\b"#, options: .regularExpression) == nil {
                firstLine = line
                break
            }
        }
        var labels: [Int: [String]] = [:]
        for (name, value) in values {
            let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"\b"#
            for line in stride(from: stopLine, through: firstLine, by: -1) {
                let content = string.substring(with: lineRanges[line - 1])
                if content.range(of: pattern, options: .regularExpression) != nil {
                    let shown = value.count > 40 ? String(value.prefix(40)) + "…" : value
                    labels[line, default: []].append("\(name) = \(shown)")
                    break
                }
            }
        }
        return labels.compactMap { line, parts -> InlayHint? in
            // In front of the line break: the hint widens the line's last character.
            let range = lineRanges[line - 1]
            guard range.length > 0 else { return nil }
            return InlayHint(utf16Offset: NSMaxRange(range), label: parts.joined(separator: ", "), kind: .other)
        }
    }

    // MARK: - Watches

    private var watchesDefaultsKey: String {
        "umbra.debug.watches." + (project.rootURL?.standardizedFileURL.path ?? "")
    }

    func loadWatches() {
        watches = UserDefaults.standard.stringArray(forKey: watchesDefaultsKey) ?? []
        debugSession.watches = watches
    }

    func addWatch(_ expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !watches.contains(trimmed) else { return }
        setWatches(watches + [trimmed])
        showBottomTab(.debug)
    }

    func replaceWatch(_ old: String, with new: String) {
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = watches.firstIndex(of: old) else { return }
        var updated = watches
        if trimmed.isEmpty { updated.remove(at: index) } else { updated[index] = trimmed }
        setWatches(updated)
    }

    func removeWatch(_ expression: String) {
        setWatches(watches.filter { $0 != expression })
    }

    private func setWatches(_ list: [String]) {
        watches = list
        UserDefaults.standard.set(list, forKey: watchesDefaultsKey)
        debugSession.watches = list
    }

    // MARK: - Stream trace

    /// Trace Current Stream Chain: finds the stream pipeline on the stopped line, runs it again
    /// with a `peek` after each stage, and shows what each stage saw.
    func traceCurrentStream() {
        guard case .stopped(let file, let line, _) = debugSession.state, file.path.hasPrefix("/") else { return }
        let text = openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        Task { [self] in
            let chains = await Task.detached(priority: .userInitiated) { JavaStreamChain.chains(onLine: line, in: text) }.value
            guard !chains.isEmpty else {
                reportRunProblem("There is no stream chain on line \(line).")
                return
            }
            if chains.count == 1 {
                await traceStream(chains[0])
                return
            }
            let menu = NSMenu(title: "Trace Stream")
            menu.autoenablesItems = false
            for chain in chains {
                let title = chain.source + chain.intermediates.map(\.text).joined() + chain.terminal.text
                menu.addItem(IDEClosureMenuItem(title: String(title.prefix(80))) { [weak self] in
                    Task { await self?.traceStream(chain) }
                })
            }
            let textView = host(for: workbench.activePaneID).textView
            let caret = textView.caretRectInViewport(at: textView.selectedRange.location)
            menu.popUp(positioning: nil, at: NSPoint(x: caret.minX, y: caret.maxY + 2), in: textView)
        }
    }

    private func traceStream(_ chain: JavaStreamChain) async {
        let controller = streamTraceWindow ?? IDEStreamTraceWindowController()
        streamTraceWindow = controller
        controller.showLoading(chain: chain)
        switch await debugSession.traceStream(expression: chain.tracedExpression()) {
        case .success(let trace):
            controller.show(chain: chain, stages: trace.stages, result: trace.result, session: debugSession)
        case .failure(let error):
            controller.showFailure(chain: chain, message: JavaDebugSession.message(for: error))
        }
    }
}

// MARK: - Debug launches

extension IDEWorkspace {
    func debugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool = false) {
        // The program starts from what is on disk, so unsaved buffers go first (at once when there are none).
        afterSavingUnsaved { [self] in
            startDebugLaunch(configuration, skippingBeforeLaunch: skippingBeforeLaunch)
        }
    }

    private func startDebugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool) {
        guard configuration.supportsDebugLaunch else {
            reportRunProblem("“\(configuration.displayName)” can't be debugged yet.")
            return
        }
        // Gradle launches have no run session to carry the before-launch steps; do them here first.
        if !skippingBeforeLaunch,
           configuration.kind == .gradle || configuration.kind == .junit || configuration.kind == .maven,
           !configuration.beforeLaunch.isEmpty {
            javaRun.runBeforeLaunchSteps(for: configuration) { [self] in
                debugLaunch(configuration, skippingBeforeLaunch: true)
            }
            return
        }
        let root = project.rootURL
        switch configuration.target {
        case .gradleRun(let projectPath, let taskName):
            guard root != nil else {
                reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !gradle.isBusy else {
                reportRunProblem("Gradle is busy. Stop the running task first, then debug “\(configuration.displayName)” again.")
                return
            }
            let maxLanguageLevel = javaRun.maxLanguageLevel
            Task { [self] in
                let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation
                guard let jdk else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = breakpointStore.breakpoints(forProject: root)
                let muted = breakpointsMuted
                showBottomTab(.debug)
                do {
                    try await debugSession.prepareAdapter(javaHome: jdk.home)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                gradleDebugActive = true
                dapDebugSession.retire()
                configureDebugSession()
                let roots = debugSourceRoots()
                Task {
                    await debugSession.attachForGradle(
                        suspendOnStart: configuration.suspendOnStart,
                        breakpoints: breakpoints,
                        muted: muted,
                        sourceRoots: roots,
                        gradleIsRunning: { [weak self] in self?.gradle.isRunningTasks ?? false }
                    )
                }
                showGradleOutput()
                let task = JavaLaunchCommand.gradleRunTask(for: projectPath, taskName: taskName ?? "run")
                gradle.runGradleTasks(
                    [task],
                    extraArguments: JavaLaunchCommand.gradleRunArguments(configuration: configuration, debug: true),
                    runsApplication: true
                )
            }
        case .classpathMain(_, let sourceFile):
            if let problem = validationProblems(for: configuration).first {
                reportRunProblem("“\(configuration.displayName)” can't be debugged: \(problem.message)")
                runConfigurationDraft = configuration
                return
            }
            let epoch = javaRun.launchEpoch
            Task { [self] in
                // Before-launch steps and the build come first, as for a run; Stop cancels them.
                let progress = IDEJavaRunProvider.LaunchProgress(
                    isActive: { [weak self] in self?.javaRun.launchEpoch == epoch },
                    note: { _ in },
                    fail: { [weak self] in self?.reportRunProblem("“\(configuration.displayName)”: \($0)") }
                )
                var chain: Set<UUID> = [configuration.id]
                guard await javaRun.prepareLaunch(configuration, progress: progress, chain: &chain), javaRun.launchEpoch == epoch else { return }
                guard let jdk = await javaRun.resolveRunJDK(for: configuration) else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                guard let classpath = javaRun.runtimeClasspath(forFile: URL(fileURLWithPath: sourceFile)) else {
                    let build = javaSupport.maven.isActive && !gradle.isActive ? "Maven" : "Gradle"
                    reportRunProblem("“\(configuration.displayName)” needs a synced \(build) project.")
                    return
                }
                let newProtocol = javaRun.usesNewLaunchProtocol(configuration)
                if newProtocol, jdk.featureVersion < JavaLaunchCommand.minimumJavaForNewLaunchProtocol {
                    reportRunProblem("“\(configuration.displayName)”: its main method needs Java \(JavaLaunchCommand.minimumJavaForNewLaunchProtocol) or later.")
                    return
                }
                let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
                guard let launch = JavaLaunchCommand.makeManagedLaunch(
                    configuration: configuration,
                    javaHome: jdk.home,
                    runtimeClasspath: classpath,
                    jdwpPort: port,
                    projectRoot: root,
                    extraVMArguments: javaRun.addModulesArguments(forFile: URL(fileURLWithPath: sourceFile))
                        + JavaLaunchCommand.newLaunchProtocolArguments(
                            usesNewLaunchProtocol: newProtocol, jdkFeatureVersion: jdk.featureVersion, sourceLaunch: false
                        )
                ) else {
                    reportRunProblem("Could not build a debug launch for “\(configuration.displayName)”.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = breakpointStore.breakpoints(forProject: root)
                showBottomTab(.debug)
                dapDebugSession.retire()
                configureDebugSession()
                await debugSession.start(launch: launch, breakpoints: breakpoints, muted: breakpointsMuted, sourceRoots: debugSourceRoots())
            }
        case .singleFile:
            var configuration = configuration
            let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
            configuration.jdwpPort = port
            guard let session = javaRun.startRunSession(configuration) else { return }
            debugRunSession = session
            let breakpoints = breakpointStore.breakpoints(forProject: root)
            let muted = breakpointsMuted
            Task { [self, session] in
                guard let jdk = await javaRun.resolveRunJDK(for: configuration) else { return }
                showBottomTab(.debug)
                do {
                    try await debugSession.prepareAdapter(javaHome: jdk.home, output: .run)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                dapDebugSession.retire()
                configureDebugSession()
                await debugSession.attachForGradle(
                    port: port,
                    // The JVM was started suspended so the breakpoints are in before `main`; release it, as a managed launch does.
                    suspendOnStart: false,
                    breakpoints: breakpoints,
                    muted: muted,
                    sourceRoots: debugSourceRoots(),
                    gradleIsRunning: { [weak session = session] in session?.isActive ?? false }
                )
            }
        case .gradleTest:
            guard let scope = configuration.testScope else { return }
            debugTests(scope: scope, title: configuration.displayName, recording: configuration)
        case .mavenGoals(let module, let goals):
            guard root != nil else {
                reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !maven.isBusy else {
                reportRunProblem("Maven is busy. Stop the running goal first, then debug “\(configuration.displayName)” again.")
                return
            }
            let selector = module.flatMap { javaRun.mavenSelector(modulePath: $0) }
            if let module, selector == nil {
                reportRunProblem("There is no Maven module “\(module)”.")
                return
            }
            let maxLanguageLevel = javaRun.maxLanguageLevel
            Task { [self] in
                let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation
                guard let jdk else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = breakpointStore.breakpoints(forProject: root)
                let muted = breakpointsMuted
                showBottomTab(.debug)
                do {
                    try await debugSession.prepareAdapter(javaHome: jdk.home, output: .maven)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                dapDebugSession.retire()
                configureDebugSession()
                let roots = debugSourceRoots()
                Task {
                    await debugSession.attachForGradle(
                        suspendOnStart: configuration.suspendOnStart,
                        breakpoints: breakpoints,
                        muted: muted,
                        sourceRoots: roots,
                        gradleIsRunning: { [weak self] in self?.maven.isRunningGoals ?? false }
                    )
                }
                showMavenOutput()
                maven.runGoals(
                    goals,
                    module: selector,
                    extraArguments: javaRun.mavenGoalArguments(configuration, goals: goals, debug: true)
                )
            }
        case .mavenTest:
            guard let scope = configuration.mavenTestScope else { return }
            debugTests(scope: scope, title: configuration.displayName, recording: configuration)
        }
    }

    func debugLastConfiguration() {
        guard var configuration = lastRunConfiguration ?? javaRun.activeRunConfiguration() else { return }
        configuration.launchMode = .debug
        debugLaunch(configuration)
    }
}
