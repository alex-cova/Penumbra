import Foundation
import Penumbra

/// The window's side of `IDETabsController`: glue over the hosts, the services and the chrome.
extension IDEWorkspace: IDETabsHost {
    func discardHost(for paneID: UUID) {
        editorHosts.discard(paneID)
    }

    func syncWorkbenchToServices() {
        Task { await workspaceBridge.syncWorkbench(workbench) }
    }

    func syncPaneToServices(_ pane: EditorPane) {
        Task { await workspaceBridge.syncPane(pane) }
    }

    func leaveOverlaysForEditor() {
        agent.dismissPage()
        leaveTerminalModeForEditor()
        mode.leaveGitModeForEditor()
    }
}
