import Foundation

/// The Git workspace's window: the repository model it reads and the two window operations it needs.
extension IDEWorkspace: IDEGitWorkspaceHost {
    func leaveGitWorkspace() {
        mode.showEditorMode()
    }

    func openTerminalForGitWorkspace(at url: URL) {
        mode.leaveGitModeForEditor()
        terminal.showTerminal()
        terminal.addTerminalTab(cwd: url)
    }

    func openCommitOnWebForGitWorkspace(_ hash: String, copy: Bool) {
        openCommitOnWeb(hash, copy: copy)
    }

    func showChangesForGitWorkspace() {
        mode.leaveGitModeForEditor()
        sidebar.showSidebarTab(.changes)
    }
}
