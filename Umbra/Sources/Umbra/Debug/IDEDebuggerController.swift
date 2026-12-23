import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Observation
import Penumbra

/// What the debugger asks of its window. `IDEWorkspace` conforms (`IDEWorkspace+DebuggerHost.swift`)
/// and the controller holds it weakly, so a debug session never keeps a window alive. The window
/// owns the tabs, the navigation and the sheets; the controller owns the sessions and what a stop
/// means for the editor.
@MainActor
protocol IDEDebuggerHost: IDEProjectRoot, IDEWindowAccess, IDEProblemReporting, IDEEditorAccess, IDEEditorNavigation {
    func showDebugTab()
    /// Repaints the line bands of every editor (the execution line shares them with coverage and the profiler).
    func refreshExecutionLineBackgrounds()
    func showEditorHint(_ text: String)
    func cancelGradleTasks()
    func cancelMavenTasks()
    /// Redraws the breakpoint dots of every open editor after breakpoints changed or were verified.
    func refreshBreakpointGutters()
}

/// One window's debugger: the Java (JDI) and Swift / JavaScript (DAP) sessions, stepping, the
/// execution line, inline values, watches and the stream debugger.
///
/// It also owns the project's breakpoints: the shared store, the observable mirror the Breakpoints
/// tab reads, mute, and the sync to a running session. What touches editors (the gutter, toggling at
/// the caret, the popover, the context menu) and debug launches and test runs are still in the window
/// (`IDEWorkspace+JavaGutter`, `+BreakpointActions`, `+Tests`, `+DebugLaunch`) and reach this through
/// `workspace.debugger`. New debugger features go in this class, not in another `IDEWorkspace`
/// extension.
@MainActor
@Observable
final class IDEDebuggerController {
    /// Java debugging through the JDI adapter.
    let java = JavaDebugSession()
    /// Swift debugging through `lldb-dap`, and JavaScript / TypeScript through js-debug. The Debug
    /// tool window shows this while it is active.
    let dap = DAPDebugSession()
    /// Expressions the Debug tab re-evaluates at every stop, per project (UserDefaults).
    private(set) var watches: [String] = []
    /// The shared store (not observable). Mutate through the methods here so the mirror and a running
    /// session follow.
    let breakpointStore: JavaBreakpointStore
    /// The project's breakpoints, mirrored from `breakpointStore` for the Breakpoints tab. Refreshed
    /// by `refreshBreakpoints()` after every change to the store.
    private(set) var breakpoints: [JavaBreakpoint] = []
    /// Mute Breakpoints: every breakpoint stays, none stops. Mirrors the store, per project.
    private(set) var breakpointsMuted = false
    /// The breakpoint the Breakpoints tab shows in its detail pane.
    var selectedBreakpointID: UUID?
    /// A Gradle run was started for debugging; Stop cancels it.
    var gradleDebugActive = false
    /// The run session of a debugged single file: the JVM the debugger is attached to, stopped with it.
    var debugRunSession: IDERunSession?
    @ObservationIgnored var streamTraceWindow: IDEStreamTraceWindowController?
    @ObservationIgnored private weak var host: (any IDEDebuggerHost)?

    init(breakpointStore: JavaBreakpointStore = IDESharedServices.shared.breakpoints) {
        self.breakpointStore = breakpointStore
    }

    // MARK: - Lifecycle

    /// Wires both sessions' callbacks to the editor. Called once, when the window is set up.
    func attach(host: any IDEDebuggerHost) {
        self.host = host
        java.onStopped = { [weak self] file, line in
            self?.host?.revealSource(file: file, line: line, selectsLine: false)
        }
        java.onBreakpointRemovedByHit = { [weak self] id in
            self?.removeBreakpoint(id: id)
        }
        // An open file's imports come from its buffer, which may be ahead of the disk.
        java.importsProvider = { [weak self] path in
            if let text = self?.host?.openBufferText(for: URL(fileURLWithPath: path)) {
                return JavaDebugSession.imports(inSource: text)
            }
            return JavaDebugSession.imports(ofFile: path)
        }
        java.watches = watches
        java.onBreakpointVerificationChanged = { [weak self] in
            self?.host?.refreshBreakpointGutters()
        }
        java.onVariablesChanged = { [weak self] in
            self?.host?.refreshExecutionLineBackgrounds()
            self?.refreshInlineDebugValues()
        }
        dap.onBreakpointRemoved = { [weak self] id in self?.removeBreakpoint(id: id) }
        dap.onStopped = { [weak self] file, line in
            self?.host?.revealSource(file: file, line: line, selectsLine: false)
            self?.host?.refreshExecutionLineBackgrounds()
        }
    }

    /// Wires the sessions again before a launch (`attach` is safe to repeat): picks up the current watches.
    func reconfigureSessions() {
        guard let host else { return }
        attach(host: host)
        updateSwiftThrowBreakpoint()
    }

    private func updateSwiftThrowBreakpoint() {
        dap.breaksOnSwiftThrow = !breakpointStore.isMuted(project: projectRoot)
            && breakpointStore.breakpoints(forProject: projectRoot).contains { $0.isEnabled && $0.kind == .swiftError }
    }

    /// Attaches the Swift debugger to a process that is already running.
    func attach(to process: IDEProcessInfo) {
        guard let host else { return }
        guard !java.isActive, !dap.isActive else {
            host.reportRunProblem("Stop the current debug session before attaching.")
            return
        }
        reconfigureSessions()
        dap.beginLaunch(of: process.name, verb: "Preparing")
        host.showDebugTab()
        let lines = enabledLineBreakpointsByPath()
        let userPath = UserDefaults.standard.string(forKey: "umbra.lldbDapPath")
            ?? ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
        Task {
            guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
                dap.noteFailure("lldb-dap was not found.")
                return
            }
            await dap.attach(
                adapterPath: adapter, processID: process.processID, name: process.name, lineBreakpoints: lines)
        }
    }

    /// The Debug tool window shows a Java session, or a DAP one that has been started and not dismissed.
    var presentsDebugger: Bool {
        if case .idle = java.state, !dap.presentsDebugger { return false }
        return true
    }

    /// The project went away but the window stays: back to idle, so a finished session does not
    /// keep its tab.
    func resetForClosedProject() {
        java.reset()
        dap.retire()
        gradleDebugActive = false
    }

    /// Stops both sessions when the project goes away. The DAP session needs the explicit stop:
    /// nothing else on the close path retires it, and its adapter process and event pumps would
    /// otherwise outlive the window.
    func stopForProjectClose() {
        java.stop()
        if dap.isActive { dap.stop() }
    }

    /// Quick Evaluate's popover at the caret; one at a time.
    @ObservationIgnored let quickEvaluatePopover = IDEQuickEvaluatePopover()

    func teardown() {
        quickEvaluatePopover.dismiss()
        streamTraceWindow?.close()
        streamTraceWindow = nil
    }

    /// Shows the value of the selection, or of the name at the caret, in a popover (⌥⌘F8).
    func quickEvaluate() {
        guard isStopped, let textView = host?.activeEditor?.textView else { return }
        let range = textView.selectedRange
        guard let expression = IDEEvaluateExpressionScanner.expression(in: textView.text, selection: range) else {
            host?.showEditorHint("No expression at the caret")
            return
        }
        quickEvaluatePopover.present(expression: expression, debugger: self, in: textView, at: range.location)
    }

    // MARK: - State

    /// True while a debug session is stopped at a line, so stepping and Resume mean something.
    var isStopped: Bool {
        if dap.isStopped { return true }
        if case .stopped = java.state { return true }
        return false
    }

    var isRunning: Bool {
        if dap.state == .running { return true }
        if case .running = java.state { return true }
        return false
    }

    /// The Swift / JavaScript session is the one the toolbar drives.
    var dapIsCurrent: Bool { dap.isActive }

    // MARK: - Stepping

    func resume() {
        if dapIsCurrent { dap.resume(); return }
        java.resume()
    }

    func pause() {
        if dapIsCurrent { dap.pause(); return }
        java.pause()
    }

    func stepOver() {
        if dapIsCurrent { dap.stepOver(); return }
        java.stepOver()
    }

    func stepInto() {
        if dapIsCurrent { dap.stepInto(); return }
        java.stepInto()
    }

    func stepOut() {
        if dapIsCurrent { dap.stepOut(); return }
        java.stepOut()
    }

    func forceStepInto() { java.forceStepInto() }
    func dropFrame() { java.dropFrame() }

    func stop() {
        if gradleDebugActive || java.attachOutput == .gradle {
            gradleDebugActive = false
            host?.cancelGradleTasks()
        }
        if java.attachOutput == .maven { host?.cancelMavenTasks() }
        if dap.isActive { dap.stop() }
        java.stop()
        debugRunSession?.stop()
        debugRunSession = nil
    }

    /// Run to Cursor (⌥F9): to the caret's line in the active editor.
    func runToCursor(force: Bool) {
        guard let editor = host?.activeEditor, let url = editor.url else { return }
        let textView = editor.textView
        let line = (textView.textLocation(at: textView.selectedRange.location)?.lineNumber ?? 0) + 1
        runToCursor(file: url, line: line, force: force)
    }

    func runToCursor(file: URL, line: Int, force: Bool) {
        guard isStopped else { return }
        java.runToCursor(file: file.standardizedFileURL.path, line: line, force: force)
    }

    /// Smart Step Into (⇧F7): lists the calls on the stopped line and steps into the one picked.
    func smartStepInto() {
        guard case .stopped(let file, let line, _) = java.state, file.path.hasPrefix("/") else { return }
        let text = host?.openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        Task { [self] in
            let calls = await Task.detached(priority: .userInitiated) { JavaCallSites.calls(onLine: line, in: text) }.value
            switch calls.count {
            case 0:
                java.stepInto()
            case 1:
                java.smartStepInto(methodName: calls[0].methodName)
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
                self?.java.smartStepInto(methodName: call.methodName)
            })
        }
        popUpAtCaret(menu)
    }

    /// Force Return: asks for the value when the method returns one, then returns it.
    func forceReturn() {
        guard isStopped, let host, let window = host.window else { return }
        Task { [weak self, alertPresenter = host.alertPresenter] in
            guard let value = await alertPresenter.promptForText(
                "Force Return",
                detail: "The current method returns at once. Enter the value to return, or leave it empty for a void method.",
                placeholder: "Return value", confirm: "Return", isMonospaced: true, in: window),
                let self else { return }
            if let problem = await self.java.forceReturn(expression: value) {
                self.host?.reportRunProblem("Force Return: \(problem)")
            }
        }
    }

    /// Show Execution Point (⌥F10): back to the line the program is stopped at.
    func showExecutionPoint() {
        guard case .stopped(let file, let line, _) = java.state, file.path.hasPrefix("/") else { return }
        host?.revealSource(file: file, line: line, selectsLine: false)
    }

    private func popUpAtCaret(_ menu: NSMenu) {
        guard let textView = host?.activeEditor?.textView else { return }
        let caret = textView.caretRectInViewport(at: textView.selectedRange.location)
        menu.popUp(positioning: nil, at: NSPoint(x: caret.minX, y: caret.maxY + 2), in: textView)
    }

    // MARK: - Breakpoints

    private var projectRoot: URL? { host?.projectRootURL }

    /// Enabled line breakpoints, keyed by file path. Empty while breakpoints are muted.
    func enabledLineBreakpointsByPath() -> [String: [DAPLineBreakpoint]] {
        guard !breakpointsMuted else { return [:] }
        var lines: [String: [DAPLineBreakpoint]] = [:]
        for breakpoint in breakpoints where breakpoint.isEnabled && breakpoint.kind == .line && !breakpoint.filePath.isEmpty {
            lines[breakpoint.filePath, default: []].append(DAPLineBreakpoint(breakpoint))
        }
        return lines
    }

    /// The breakpoints of one file, straight from the store.
    func breakpoints(forFile url: URL) -> [JavaBreakpoint] {
        breakpointStore.breakpoints(forFile: url, project: projectRoot)
    }

    func lineBreakpoint(at line: Int, file: URL) -> JavaBreakpoint? {
        breakpoints(forFile: file).first { $0.line == line }
    }

    /// Reads the store into the mirror and sends the result to a running session.
    func refreshBreakpoints() {
        breakpoints = breakpointStore.breakpoints(forProject: projectRoot)
        breakpointsMuted = breakpointStore.isMuted(project: projectRoot)
        syncBreakpointsToDebugger()
    }

    /// Sends the breakpoints to a running debug session: added, changed, removed and disabled
    /// ones reach the program without restarting it.
    func syncBreakpointsToDebugger() {
        if java.isActive {
            let breakpoints = breakpoints
            let muted = breakpointsMuted
            Task { await java.sync(breakpoints, muted: muted) }
        }
        updateSwiftThrowBreakpoint()
        if dap.isActive {
            let lines = enabledLineBreakpointsByPath()
            Task { await dap.setLineBreakpoints(lines) }
        }
    }

    func toggleBreakpoint(atLine line: Int, file url: URL) {
        _ = breakpointStore.toggle(atLine: line, file: url, project: projectRoot)
        refreshBreakpoints()
    }

    func addBreakpoint(_ breakpoint: JavaBreakpoint) {
        breakpointStore.add(breakpoint, project: projectRoot)
        changed()
        selectedBreakpointID = breakpoint.id
    }

    func updateBreakpoint(_ breakpoint: JavaBreakpoint) {
        breakpointStore.update(breakpoint, project: projectRoot)
        changed()
    }

    func setBreakpointEnabled(_ breakpoint: JavaBreakpoint, enabled: Bool) {
        breakpointStore.setEnabled(enabled, breakpointID: breakpoint.id, project: projectRoot)
        changed()
    }

    func removeBreakpoint(_ breakpoint: JavaBreakpoint) {
        removeBreakpoint(id: breakpoint.id)
    }

    /// Also what a breakpoint that removes itself once hit calls.
    func removeBreakpoint(id: UUID) {
        breakpointStore.remove(breakpointID: id, project: projectRoot)
        changed()
    }

    func removeAllBreakpoints() {
        breakpointStore.removeAll(project: projectRoot)
        changed()
    }

    func setBreakpointsMuted(_ muted: Bool) {
        breakpointStore.setMuted(muted, project: projectRoot)
        changed()
    }

    func toggleBreakpointsMuted() {
        setBreakpointsMuted(!breakpointsMuted)
    }

    /// Breakpoints follow edits: lines they moved to and the ones whose line was deleted.
    func moveBreakpointLines(in file: URL, to lines: [UUID: Int], removing removed: Set<UUID>) {
        if breakpointStore.moveLines(in: file, to: lines, removing: removed, project: projectRoot) {
            refreshBreakpoints()
        }
    }

    func openBreakpoint(_ breakpoint: JavaBreakpoint) {
        host?.revealSource(file: URL(fileURLWithPath: breakpoint.filePath), line: breakpoint.line, selectsLine: true)
    }

    /// The mirror, the session and the editors' gutters after a change to the store.
    private func changed() {
        refreshBreakpoints()
        host?.refreshBreakpointGutters()
    }

    // MARK: - Evaluate

    /// Opens the Debug tool window on its Evaluate field (⌥F8), starting from the selection.
    func showEvaluateExpression() {
        guard isStopped, let textView = host?.activeEditor?.textView else { return }
        let range = textView.selectedRange
        let selected = range.length > 0 ? (textView.text as NSString).substring(with: range) : nil
        showEvaluateExpression(prefill: selected.flatMap { $0.contains("\n") ? nil : $0 })
    }

    /// Evaluate Expression (⌥F8) opened with `prefill` in the field.
    func showEvaluateExpression(prefill: String?) {
        guard isStopped else { return }
        host?.showDebugTab()
        java.requestEvaluationInput(prefilledWith: prefill)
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

    /// The band for an editor showing `shownFile`, for the selected frame while the program is stopped.
    func executionLineBackgrounds(forFile shownFile: URL?) -> [LineBackground] {
        let point = executionPoint
        return Self.executionLineBackgrounds(stopFile: point?.file, stopLine: point?.line, shownFile: shownFile)
    }

    /// The selected frame's file and line while the program is stopped. Frames only, not the
    /// session state: a teardown reports empty frames before the state changes.
    private var executionPoint: (file: URL, line: Int)? {
        if dap.isStopped,
           let frame = dap.frames.first(where: { $0.id == dap.selectedFrameID }),
           let file = frame.file {
            return (file, frame.line)
        }
        guard isStopped,
              let frame = java.stackFrames.first(where: { $0.index == java.selectedFrameIndex }),
              frame.filePath.hasPrefix("/") else { return nil }
        return (URL(fileURLWithPath: frame.filePath), frame.line)
    }

    // MARK: - Inline values

    /// Shows the selected frame's locals at the end of the lines that last set them, as IntelliJ's
    /// inline debugger does; clears them when the program runs on. Only the stopped method's lines
    /// are looked at, once per stop or frame change.
    func refreshInlineDebugValues() {
        let editors = host?.visibleEditors ?? []
        for editor in editors where !editor.textView.supplementaryInlayHints.isEmpty {
            editor.textView.supplementaryInlayHints = []
        }
        guard isStopped,
              let frame = java.stackFrames.first(where: { $0.index == java.selectedFrameIndex }),
              frame.filePath.hasPrefix("/") else { return }
        let file = URL(fileURLWithPath: frame.filePath).standardizedFileURL
        let values = java.variables.filter { $0.name != nil && $0.name != "this" }
        guard !values.isEmpty,
              let textView = editors.first(where: { $0.url?.standardizedFileURL == file })?.textView else { return }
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
        "umbra.debug.watches." + (host?.projectRootURL?.standardizedFileURL.path ?? "")
    }

    func loadWatches() {
        watches = UserDefaults.standard.stringArray(forKey: watchesDefaultsKey) ?? []
        java.watches = watches
    }

    func addWatch(_ expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !watches.contains(trimmed) else { return }
        setWatches(watches + [trimmed])
        host?.showDebugTab()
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
        java.watches = list
    }

    // MARK: - Stream trace

    /// Trace Current Stream Chain: finds the stream pipeline on the stopped line, runs it again
    /// with a `peek` after each stage, and shows what each stage saw.
    func traceCurrentStream() {
        guard case .stopped(let file, let line, _) = java.state, file.path.hasPrefix("/") else { return }
        let text = host?.openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        Task { [self] in
            let chains = await Task.detached(priority: .userInitiated) { JavaStreamChain.chains(onLine: line, in: text) }.value
            guard !chains.isEmpty else {
                host?.reportRunProblem("There is no stream chain on line \(line).")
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
            popUpAtCaret(menu)
        }
    }

    private func traceStream(_ chain: JavaStreamChain) async {
        let controller = streamTraceWindow ?? IDEStreamTraceWindowController()
        streamTraceWindow = controller
        controller.showLoading(chain: chain)
        switch await java.traceStream(expression: chain.tracedExpression()) {
        case .success(let trace):
            controller.show(chain: chain, stages: trace.stages, result: trace.result, session: java)
        case .failure(let error):
            controller.showFailure(chain: chain, message: JavaDebugSession.message(for: error))
        }
    }
}
