import Foundation
import Penumbra

/// The window as `IDEDiffController` sees it. Window glue only; the diff tabs' logic is in
/// `Diff/IDEDiffController.swift`.
extension IDEWorkspace: IDEDiffHost {
    func detachDiffViewer(_ session: IDEDiffSession, in paneID: UUID) {
        editorHosts.peek(paneID)?.createdDiffViewer?.detach(session)
    }

    func detachMergeViewer(_ session: IDEMergeSession, in paneID: UUID) {
        editorHosts.peek(paneID)?.createdDiffViewer?.createdMergeViewer?.detach(session)
    }

    func askToOverwriteChangedFile(named name: String) -> Bool {
        Self.askToOverwriteChangedFile(named: name)
    }

    func openDiffTarget(_ url: URL, selecting range: NSRange) async {
        await openDocument(from: url, selecting: range)
    }
}
