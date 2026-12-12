import Foundation

/// The window as `IDERecentsController` sees it. Window glue only; the lists are in
/// `App/IDERecentsController.swift`.
extension IDEWorkspace: IDERecentsHost {
    func openRecentDocument(_ url: URL) {
        Task { await openDocument(from: url) }
    }

    func openRecentFolder(_ url: URL) {
        IDEWindowRegistry.shared.open(urls: [url], origin: .window(windowID))
    }

    func closeCleanTabs(atPath path: String) {
        for pane in workbench.panes {
            for document in pane.documents where document.url?.standardizedFileURL.path == path && !document.isDirty {
                closeTab(document.id, in: pane.id)
            }
        }
    }
}
