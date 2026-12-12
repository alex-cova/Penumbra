import Foundation

/// The window as `IDEPreviewController` sees it. Window glue only; the previews' state and commands
/// are in `Editor/IDEPreviewController.swift`.
extension IDEWorkspace: IDEPreviewHost {
    var activePaneHost: IDEEditorPaneHost? { editorHosts.peek(workbench.activePaneID) }

    var activeDocumentName: String? { workbench.activePane.selectedDocument?.displayName }

    func toggleSwiftUIPreview() {
        swiftUIPreview.toggle()
    }

    func performMarkdownPreviewToggle() {
        adapter.textView?.perform(.toggleMarkdownPreview)
    }
}
