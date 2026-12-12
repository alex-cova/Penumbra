import AppKit

/// Terminal mode: the window is the bottom panel's shells covering everything else, like a terminal
/// emulator. It is `IDEWindowMode.terminal` over the panel's existing "expanded" state rather than a
/// second terminal surface, so the shells are the same views as the docked panel's and none restarts
/// when the window changes mode. The editor stays mounted underneath, as it does under AI mode.
extension IDEWorkspace {
    var isTerminalMode: Bool { windowMode == .terminal }

    /// Covers the window with the terminal, opening a shell when there is none. Safe to call again.
    func showTerminalMode() {
        bottomPanel.selectedTab = .terminal
        terminal.showTerminal()
        if !bottomPanel.tabs.contains(where: { $0.agentCommandID == nil }) {
            terminal.addTerminalTab(saveSession: false)
        }
        // Expand before the mode changes: collapsing is what leaves the mode (see
        // `toggleBottomPanelExpanded`), expanding is not.
        terminal.showTerminalFullscreen()
        windowMode = .terminal
        refreshEditorKeyLoop()
        window?.makeFirstResponder(nil)
        terminal.requestTerminalFocus()
    }

    /// Back to the editor with the terminal docked under it, as it was before it covered the window.
    /// `focusEditor` is for a switch the user asked for; a file being opened focuses itself.
    func leaveTerminalModeForEditor(focusEditor: Bool = false) {
        guard windowMode == .terminal else { return }
        windowMode = .editor
        if bottomPanel.isExpanded { terminal.toggleBottomPanelExpanded() }
        refreshEditorKeyLoop()
        if focusEditor { focusActiveEditor() }
    }

    func toggleTerminalMode() {
        if isTerminalMode { showEditorMode() } else { showTerminalMode() }
    }

    /// Applies the startup mode to a window that has nothing to restore. `.ide` leaves the window as
    /// it is, so Welcome and "Open with empty file" behave as they always did.
    func applyStartupModeIfNeeded() {
        guard windowMode == .editor, isEmpty else { return }
        applyStartupMode(preferences.startupMode)
    }

    private func applyStartupMode(_ mode: IDEStartupMode) {
        switch mode {
        case .ide: break
        case .agentic: showAIMode(tab: .code)
        case .terminal: showTerminalMode()
        }
    }

    /// The first-run guide's choice reaches the window it was made in, once the guide closes. Only a
    /// window that is still blank changes: one that already has a folder or files stays as it is.
    func applyChosenStartupModeAfterFirstRun() {
        guard windowMode == .editor, isEmpty else { return }
        applyStartupMode(preferences.startupMode)
    }
}
