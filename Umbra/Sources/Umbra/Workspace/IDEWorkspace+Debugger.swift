import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

/// Debugger stepping beyond the basics, the execution line, inline values, watches and stream tracing.
/// Moves into `IDEDebuggerController`.
extension IDEWorkspace {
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
