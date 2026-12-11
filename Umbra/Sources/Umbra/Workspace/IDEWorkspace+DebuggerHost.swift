import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// The window as `IDEDebuggerController` sees it: the editors, the tabs, navigation and the
/// build tools. Window glue only; the debugger's own logic is in `Debug/IDEDebuggerController.swift`.
extension IDEWorkspace: IDEDebuggerHost {

    var activeEditor: IDEDebuggerEditor? {
        IDEDebuggerEditor(
            textView: host(for: workbench.activePaneID).textView,
            url: workbench.activePane.selectedDocument?.url
        )
    }

    var visibleEditors: [IDEDebuggerEditor] {
        workbench.panes.compactMap { pane in
            guard let textView = hostCache.peek(pane.id)?.textView else { return nil }
            return IDEDebuggerEditor(textView: textView, url: pane.selectedDocument?.url)
        }
    }

    func showDebugTab() {
        showBottomTab(.debug)
    }

    func showEditorHint(_ text: String) {
        host(for: workbench.activePaneID).intelligenceController?.showHint(text)
    }

    func cancelGradleTasks() {
        gradle.cancelTasks()
    }

    func cancelMavenTasks() {
        maven.cancelTasks()
    }

    func debuggerRemovedBreakpointByHit(_ id: UUID) {
        breakpointStore.remove(breakpointID: id, project: project.rootURL)
        refreshBreakpoints()
        refreshBreakpointGutters()
    }

    func debuggerBreakpointVerificationChanged() {
        refreshBreakpointGutters()
    }

    func debugSourceRoots() -> [URL] {
        javaRun.debugSourceRoots()
    }

    /// Shows the value of the selection, or of the name at the caret, in a popover (⌥⌘F8). The
    /// popover is SwiftUI content that reads the window, so it is presented from here.
    func quickEvaluate() {
        guard debugger.isStopped, let textView = activeEditor?.textView else { return }
        let range = textView.selectedRange
        guard let expression = IDEEvaluateExpressionScanner.expression(in: textView.text, selection: range) else {
            showEditorHint("No expression at the caret")
            return
        }
        quickEvaluatePopover.present(expression: expression, session: debugger.java, workspace: self, in: textView, at: range.location)
    }

    // MARK: - Execution line

    /// Paints the execution line in every editor showing the stopped file and clears the others.
    func refreshExecutionLineBackgrounds() {
        for pane in workbench.panes {
            guard let textView = hostCache.peek(pane.id)?.textView else { continue }
            applyExecutionLineBackground(to: textView, shownFile: pane.selectedDocument?.url)
        }
    }

    func applyExecutionLineBackground(to textView: TextView, shownFile: URL?) {
        // Coverage first, the execution line over it: both live in `lineBackgrounds`, so the host
        // merges them (a replace would drop one whenever the other refreshes).
        var bands = coverageLineBackgrounds(forFile: shownFile) + debugger.executionLineBackgrounds(forFile: shownFile)
        // The profiler's hot lines go where nothing else is painted: coverage and the stopped line
        // matter more, and bands may not overlap.
        bands = profileHeatBackgrounds(forFile: shownFile, avoiding: bands) + bands
        if textView.lineBackgrounds != bands { textView.lineBackgrounds = bands }
    }

    // MARK: - Navigation

    /// Opens the file the program stopped in and selects the stopped line. The execution point
    /// passes `selectsLine: false`: it puts the caret at the line's start and leaves the line to
    /// the background band of `refreshExecutionLineBackgrounds`.
    func revealDebugStop(file: URL, line: Int, selectsLine: Bool = true) {
        let text = openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let start = TextPosition(line: max(0, line - 1), column: 0, utf16Offset: 0)
        let end = TextPosition(line: max(0, line - 1), column: Int.max / 2, utf16Offset: 0)
        let nsRange = ProblemLocator.nsRange(for: EditorIntelligence.TextRange(start: start, end: end), in: text)
        let stopped = Self.canonicalFilePath(file.path)
        let document = workbench.allDocuments().first { document in
            guard let path = document.url?.path else { return false }
            return Self.canonicalFilePath(path) == stopped
        }
        let url = document?.url ?? file
        _ = openNavigationLocation(Location(
            documentID: document?.documentID ?? DocumentID(),
            url: url,
            range: EditorIntelligence.TextRange(
                start: TextPosition(line: start.line, column: 0, utf16Offset: nsRange.location),
                end: selectsLine
                    ? TextPosition(line: start.line, column: nsRange.length, utf16Offset: nsRange.location + nsRange.length)
                    : TextPosition(line: start.line, column: 0, utf16Offset: nsRange.location)
            ),
            displayName: file.lastPathComponent
        ))
    }

    /// `realpath`. Foundation leaves `/var` unresolved, so a document and a compiler path for the
    /// same file would not compare equal.
    private static func canonicalFilePath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return path }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
