import Foundation

/// The window's side of `IDEBufferFindController`.
extension IDEWorkspace: IDEBufferFindHost {
    func focusCSVSearchIfVisible() -> Bool {
        guard let host = editorHosts.peek(workbench.activePaneID), host.isCSVTableVisible else { return false }
        host.csvTableView.focusSearch()
        return true
    }

    func toggleEditorFindPanel() {
        adapter.textView?.perform(.toggleFindPanel)
    }

    func toggleEditorReplacePanel() {
        adapter.textView?.perform(.toggleReplacePanel)
    }
}
