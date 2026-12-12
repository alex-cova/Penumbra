import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// The window as `IDEDebuggerController` sees it: the editors, the tabs, navigation and the
/// build tools. Window glue only; the debugger's own logic is in `Debug/IDEDebuggerController.swift`.
extension IDEWorkspace: IDEDebuggerHost {

    func showDebugTab() {
        bottomTabs.show(.debug)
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

    /// Redraws the breakpoint dots of every open Java, Swift or JavaScript / TypeScript file.
    func refreshBreakpointGutters() {
        for pane in workbench.panes {
            guard let url = pane.selectedDocument?.url,
                  let textView = hostCache.peek(pane.id)?.textView else { continue }
            let ext = url.pathExtension.lowercased()
            guard ["java", "swift", "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx"].contains(ext) else { continue }
            Task { await refreshJavaTestDecorations(from: textView, fileURL: url, isJava: ext == "java") }
        }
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
        bands = profiler.heatBackgrounds(forFile: shownFile, avoiding: bands) + bands
        if textView.lineBackgrounds != bands { textView.lineBackgrounds = bands }
    }
}
