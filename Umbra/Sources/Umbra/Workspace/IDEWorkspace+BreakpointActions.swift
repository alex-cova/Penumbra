import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

/// Breakpoint editing from the editor: toggling, properties, mute, sync to a running session, and the
/// editor's debug context-menu items.
extension IDEWorkspace {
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
}
