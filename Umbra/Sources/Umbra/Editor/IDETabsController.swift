import AppKit
import Foundation
import Observation
import Penumbra

/// What the tabs controller asks of its window: the editor hosts, the services that follow the layout,
/// and the few window-wide effects a tab or pane change has.
@MainActor
protocol IDETabsHost: AnyObject {
    func host(for paneID: UUID) -> IDEEditorPaneHost
    /// Forgets a closed pane's editor.
    func discardHost(for paneID: UUID)
    func rebuildLayoutHosts(animated: Bool)
    func activatePane(_ paneID: UUID)
    func refreshPresentation()
    func focusActiveEditor()
    /// Closes a tab (asking nothing: the caller decided), tearing down what it held.
    func closeDocument(_ documentID: UUID, in pane: EditorPane)
    func showDocument(in pane: EditorPane, host: IDEEditorPaneHost)
    /// Flushes a pane's live buffer, caret and scroll into its document before the pane changes.
    func syncTextViewToDocument(_ textView: TextView, document: WorkbenchDocument, from host: IDEEditorPaneHost)
    func canSplitActivePane(along edge: EditorSplitEdge) -> Bool
    func syncWorkbenchToServices()
    func syncPaneToServices(_ pane: EditorPane)
    /// An editor tab was chosen: the agent page and terminal mode give way to it.
    func leaveOverlaysForEditor()
    /// The welcome screen shows when nothing is open.
    func refreshWelcome()
}

extension IDETabsHost {
    func rebuildLayoutHosts() { rebuildLayoutHosts(animated: false) }
}

/// Tabs, panes and splits: selecting, closing, moving and splitting them over the window's
/// `EditorWorkbench`. Owned by `IDEWorkspace` as `tabs`; the editors themselves (hosts, layout,
/// presentation) stay with the window, which this reaches through `IDETabsHost`.
@MainActor
@Observable
final class IDETabsController {
    let workbench: EditorWorkbench
    @ObservationIgnored private weak var host: (any IDETabsHost)?

    // MARK: - What the tab bars show

    /// Each pane's tabs as the bars draw them, republished by `publishRows()` on every change of tabs.
    var rowsByPane: [UUID: [IDETabRow]] = [:]
    /// The pane the bars and layout draw as active.
    private(set) var activePaneID = UUID()
    /// Derived from `rowsByPane` so the toolbar's close group does not re-evaluate on every tab
    /// click (`rowsByPane` is rewritten, and so notifies, on every `publishRows()`).
    private(set) var hasMultiplePanes = false
    /// The icon a tab shows in place of its file icon (a diagram's, a profile's); the window knows the kinds.
    @ObservationIgnored var symbolName: (WorkbenchDocument) -> String? = { _ in nil }

    func publishActivePane() {
        if activePaneID != workbench.activePaneID { activePaneID = workbench.activePaneID }
    }

    /// Rebuilds the rows from the workbench, writing only what changed.
    func publishRows() {
        publishActivePane()
        var rows: [UUID: [IDETabRow]] = [:]
        for pane in workbench.panes {
            rows[pane.id] = pane.documents.map { document in
                IDETabRow(
                    id: document.id,
                    title: document.displayName,
                    isDirty: document.isDirty,
                    isSelected: document.id == pane.selectedDocumentID,
                    symbolName: symbolName(document)
                )
            }
        }
        rowsByPane = rows
        let multiplePanes = rows.count > 1
        if hasMultiplePanes != multiplePanes { hasMultiplePanes = multiplePanes }
    }

    /// Publishes the dirty dot of the active pane's row for `document` when it differs. `nil` when the
    /// pane has no such row; otherwise whether the row changed.
    func publishDirtyMark(of document: WorkbenchDocument) -> Bool? {
        let paneID = workbench.activePaneID
        guard var rows = rowsByPane[paneID], let index = rows.firstIndex(where: { $0.id == document.id }) else {
            return nil
        }
        let row = rows[index]
        guard row.isDirty != document.isDirty else { return false }
        rows[index] = IDETabRow(id: row.id, title: row.title, isDirty: document.isDirty, isSelected: row.isSelected, symbolName: row.symbolName)
        rowsByPane[paneID] = rows
        return true
    }

    init(workbench: EditorWorkbench) {
        self.workbench = workbench
    }

    func attach(host: any IDETabsHost) {
        self.host = host
    }

    private var window: any IDETabsHost {
        guard let host else { preconditionFailure("IDETabsController used before attach(host:)") }
        return host
    }

    func splitRight() {
        split(edge: .trailing)
    }

    func splitDown() {
        split(edge: .bottom)
    }

    /// Pane-scoped variants for the tab context menu, so right-clicking a tab in a pane that
    /// isn't currently active still splits that pane rather than whichever one is.
    func splitRight(in paneID: UUID) {
        guard workbench.layout.findPane(id: paneID) != nil else {
            return
        }
        if paneID != workbench.activePaneID {
            window.activatePane(paneID)
        }
        splitRight()
    }

    func splitDown(in paneID: UUID) {
        guard workbench.layout.findPane(id: paneID) != nil else {
            return
        }
        if paneID != workbench.activePaneID {
            window.activatePane(paneID)
        }
        splitDown()
    }

    /// Splits the active pane, opening its currently selected document into the new pane too —
    /// two views on the same file, like Sublime Text/VS Code. Edits made in either pane are replayed
    /// in the other as they happen (`mirrorEdits`); the focus switch (`activatePane`'s outgoing sync
    /// + `showDocument`'s same-document refresh) is the fallback for an edit that has no single
    /// range, and for the document's saved state.
    func split(edge: EditorSplitEdge) {
        guard window.canSplitActivePane(along: edge) else {
            NSSound.beep()
            return
        }
        let sourcePane = workbench.activePane
        let sourceHost = window.host(for: sourcePane.id)
        let document = sourcePane.selectedDocument
        if let document {
            // Flush the active pane's current selection/scroll into the document so the new pane
            // starts at the same spot, not wherever it was last explicitly synced.
            window.syncTextViewToDocument(sourceHost.textView, document: document, from: sourceHost)
        }
        let placesBefore = IDEEditorLayoutPaths.paths(of: workbench.layout)
        let newPane = workbench.splitActivePane(edge: edge)
        if let document {
            workbench.openDocument(document, in: newPane)
        }
        window.rebuildLayoutHosts(
            animated: IDEEditorLayoutPaths.keepsPlaces(from: placesBefore, to: IDEEditorLayoutPaths.paths(of: workbench.layout))
        )
        window.activatePane(workbench.activePaneID)
        window.syncWorkbenchToServices()
    }

    /// Moves a tab to another place in its pane's bar (dragging it there).
    func reorderTab(_ documentID: UUID, in paneID: UUID, to index: Int) {
        guard let pane = workbench.layout.findPane(id: paneID),
              let current = pane.documents.firstIndex(where: { $0.id == documentID }) else { return }
        let target = min(max(index, 0), pane.documents.count - 1)
        guard target != current else {
            return
        }
        let document = pane.documents.remove(at: current)
        pane.documents.insert(document, at: target)
        window.refreshPresentation()
    }

    /// Moves a tab from one pane to another's bar (dragging it onto that pane), at `index` among the
    /// tabs there or at the end, and shows it there. No close prompt: nothing is closed. A
    /// source pane left without tabs closes, as when its last tab is closed.
    func moveTab(_ documentID: UUID, from sourceID: UUID, toPane targetID: UUID, at index: Int? = nil) {
        guard sourceID != targetID,
              let source = workbench.layout.findPane(id: sourceID),
              let target = workbench.layout.findPane(id: targetID),
              let sourceIndex = source.documents.firstIndex(where: { $0.id == documentID }) else { return }
        // Flush the source pane's live state into the document first.
        if let document = source.selectedDocument {
            window.syncTextViewToDocument(window.host(for: source.id).textView, document: document, from: window.host(for: source.id))
        }
        let document = source.documents[sourceIndex]
        let wasTemporary = source.temporaryDocumentID == documentID
        source.documents.remove(at: sourceIndex)
        if source.temporaryDocumentID == documentID { source.temporaryDocumentID = nil }
        if source.selectedDocumentID == documentID {
            source.selectedDocumentID = source.documents.last?.id
        }
        source.tabHistory.remove(documentID: documentID)
        if let existing = target.documents.firstIndex(where: { $0.id == documentID }) {
            target.documents.remove(at: existing)
        }
        target.documents.insert(document, at: min(max(index ?? target.documents.count, 0), target.documents.count))
        if wasTemporary { target.temporaryDocumentID = documentID }
        target.selectDocument(documentID)
        if source.documents.isEmpty {
            // Rebuilds the layout itself, animated when the other panes stay in place.
            closePane(sourceID)
        } else {
            window.rebuildLayoutHosts()
        }
        window.activatePane(targetID)
        window.focusActiveEditor()
        window.refreshPresentation()
        window.syncWorkbenchToServices()
    }

    /// Moves a tab into a new pane split off `edge` of the pane `targetID` (dropping it on that edge).
    /// The target may be the pane the tab comes from, when that leaves a tab in it. A source pane left
    /// without tabs closes, as when its last tab is closed. No close prompt: nothing is closed.
    func moveTab(_ documentID: UUID, from sourceID: UUID, toNewPaneAt edge: EditorSplitEdge, of targetID: UUID) {
        guard let source = workbench.layout.findPane(id: sourceID),
              workbench.layout.findPane(id: targetID) != nil,
              let index = source.documents.firstIndex(where: { $0.id == documentID }) else { return }
        if sourceID == targetID, source.documents.count < 2 {
            return
        }
        guard window.canSplitActivePane(along: edge) else {
            NSSound.beep()
            return
        }
        let document = source.documents[index]
        let sourceHost = window.host(for: source.id)
        if document.contentKind == .text, sourceHost.loadedDocumentID == document.id {
            // The new pane's editor starts from the live buffer, caret and scroll, not from what
            // the model last saw (a file-backed document keeps no text of its own).
            window.syncTextViewToDocument(sourceHost.textView, document: document, from: sourceHost)
            document.pendingState = sourceHost.textView.makeCapturedState()
        }
        let placesBefore = IDEEditorLayoutPaths.paths(of: workbench.layout)
        let newPane = EditorPane()
        workbench.layout.splitPane(targetID, edge: edge, newPane: newPane)

        let wasTemporary = source.temporaryDocumentID == documentID
        source.documents.remove(at: index)
        if source.temporaryDocumentID == documentID { source.temporaryDocumentID = nil }
        if source.selectedDocumentID == documentID {
            source.selectedDocumentID = source.documents.last?.id
        }
        source.tabHistory.remove(documentID: documentID)
        newPane.documents.append(document)
        if wasTemporary { newPane.temporaryDocumentID = documentID }
        newPane.selectDocument(documentID)
        if source.documents.isEmpty {
            workbench.closePane(sourceID)
            window.discardHost(for: sourceID)
        }
        workbench.activatePane(newPane.id)
        window.rebuildLayoutHosts(
            animated: IDEEditorLayoutPaths.keepsPlaces(from: placesBefore, to: IDEEditorLayoutPaths.paths(of: workbench.layout))
        )
        window.activatePane(newPane.id)
        window.focusActiveEditor()
        window.refreshPresentation()
        window.syncWorkbenchToServices()
    }

    func closeActivePane() {
        closePane(workbench.activePaneID)
    }

    /// Selects the tab after (or before) the active one in the active pane, wrapping around.
    func selectAdjacentTab(forward: Bool) {
        let pane = workbench.activePane
        let documents = pane.documents
        guard documents.count > 1,
              let current = documents.firstIndex(where: { $0.id == pane.selectedDocumentID }),
              let target = forward
                ? TabListEngine.nextIndex(after: current, count: documents.count)
                : TabListEngine.previousIndex(before: current, count: documents.count) else { return }
        selectTab(documents[target].id, in: pane.id)
    }

    /// Moves focus to the next (or previous) editor split, wrapping around, in layout order.
    func focusAdjacentPane(forward: Bool) {
        let panes = workbench.layout.flattenedPanes()
        guard panes.count > 1,
              let current = panes.firstIndex(where: { $0.id == workbench.activePaneID }),
              let target = forward
                ? TabListEngine.nextIndex(after: current, count: panes.count)
                : TabListEngine.previousIndex(before: current, count: panes.count) else { return }
        focusPane(panes[target].id)
    }

    /// Moves focus to `paneID`'s editor (Vim's `<C-w>h` and its like pick which).
    func focusPane(_ paneID: UUID) {
        guard paneID != workbench.activePaneID, workbench.layout.findPane(id: paneID) != nil else { return }
        // Flush the pane being left so it keeps its caret and scroll position.
        let leaving = workbench.activePane
        if let document = leaving.selectedDocument {
            window.syncTextViewToDocument(window.host(for: leaving.id).textView, document: document, from: window.host(for: leaving.id))
        }
        workbench.activatePane(paneID)
        window.activatePane(paneID)
        window.focusActiveEditor()
    }

    func selectTab(_ id: UUID, in paneID: UUID? = nil) {
        window.leaveOverlaysForEditor()
        let pane: EditorPane
        if let paneID, let found = workbench.layout.findPane(id: paneID) {
            pane = found
        } else {
            pane = workbench.activePane
        }
        if pane.id != workbench.activePaneID {
            workbench.activatePane(pane.id)
        }
        guard pane.selectedDocumentID != id else {
            window.activatePane(pane.id)
            window.focusActiveEditor()
            return
        }
        pane.selectDocument(id)
        let host = window.host(for: pane.id)
        window.showDocument(in: pane, host: host)
        window.refreshPresentation()
        window.activatePane(pane.id)
        window.focusActiveEditor()
        window.syncPaneToServices(pane)
    }

    func closeTab(_ id: UUID, in paneID: UUID? = nil) {
        let pane: EditorPane
        if let paneID, let found = workbench.layout.findPane(id: paneID) {
            pane = found
        } else {
            pane = workbench.activePane
        }
        window.closeDocument(id, in: pane)
    }

    /// Closes every tab in `paneID` except `id`.
    func closeOtherTabs(_ id: UUID, in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID) else {
            return
        }
        for document in pane.documents where document.id != id {
            window.closeDocument(document.id, in: pane)
        }
    }

    /// Closes every tab to the right of `id` within `paneID`, tab-order matching `pane.documents`.
    func closeTabsToRight(_ id: UUID, in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID),
              let index = pane.documents.firstIndex(where: { $0.id == id }) else { return }
        for document in pane.documents[(index + 1)...] {
            window.closeDocument(document.id, in: pane)
        }
    }

    /// Closes every tab in `paneID`, which in turn closes the pane itself once it's empty.
    func closeAllTabs(in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID) else {
            return
        }
        for document in pane.documents {
            window.closeDocument(document.id, in: pane)
        }
    }

    /// Collapses the split layout back to a single pane by closing every pane except `paneID`.
    func unsplit(from paneID: UUID) {
        let otherPaneIDs = workbench.panes.map(\.id).filter { $0 != paneID }
        guard !otherPaneIDs.isEmpty else {
            return
        }
        let placesBefore = IDEEditorLayoutPaths.paths(of: workbench.layout)
        for otherPaneID in otherPaneIDs {
            workbench.closePane(otherPaneID)
            window.discardHost(for: otherPaneID)
        }
        workbench.activatePane(paneID)
        window.rebuildLayoutHosts(
            animated: IDEEditorLayoutPaths.keepsPlaces(from: placesBefore, to: IDEEditorLayoutPaths.paths(of: workbench.layout))
        )
        window.activatePane(workbench.activePaneID)
        window.refreshWelcome()
        window.syncWorkbenchToServices()
    }

    func closePane(_ paneID: UUID) {
        let placesBefore = IDEEditorLayoutPaths.paths(of: workbench.layout)
        workbench.closePane(paneID)
        window.discardHost(for: paneID)
        window.rebuildLayoutHosts(
            animated: IDEEditorLayoutPaths.keepsPlaces(from: placesBefore, to: IDEEditorLayoutPaths.paths(of: workbench.layout))
        )
        window.activatePane(workbench.activePaneID)
        window.refreshWelcome()
        window.syncWorkbenchToServices()
    }
}
