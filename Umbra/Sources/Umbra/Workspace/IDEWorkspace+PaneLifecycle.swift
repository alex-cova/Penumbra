import AppKit
import EditorIntelligence
import Foundation
import Penumbra

/// The window's side of `IDETabsController` for what changes a pane: closing a tab, rebuilding the
/// hosts after a layout change and activating a pane.
extension IDEWorkspace {
    func closeDocument(_ documentID: UUID, in pane: EditorPane) {
        guard !databaseSupport.refuseDiscardingEdits(consoleID: documentID) else {
            notifyDatabaseCloseBlocker(databaseSupport.banner ?? "Review the staged database edits first.")
            return
        }
        for closer in Self.paneSessionClosers {
            closer(self, documentID, pane)
        }
        let closingDocument = pane.documents.first { $0.id == documentID }
        let closingURL = closingDocument?.url
        pane.closeDocument(documentID)
        let stillOpen = workbench.panes.contains { $0.documents.contains { $0.id == documentID } }
        if !stillOpen {
            for step in Self.documentGoneSteps {
                step(self, documentID, closingDocument)
            }
        }
        if let closingURL, paneAndDocument(matching: closingURL) == nil {
            for step in Self.fileClosedSteps {
                step(self, closingURL)
            }
        }
        if pane.documents.isEmpty {
            tabs.closePane(pane.id)
            showsWelcome = !hasOpenDocuments
            // The last tab: an editor shown beside AI mode's chat gives the chat its width back.
            agentEntry.syncChatEditor(hasDocuments: hasOpenDocuments)
            return
        }
        let host = host(for: pane.id)
        showDocument(in: pane, host: host)
        refreshPresentation()
        focusActiveEditor()
        Task { await workspaceBridge.syncPane(pane) }
    }

    /// Brings the hosts and the views in line with `workbench.layout`. `animated` runs the change of
    /// layout through the pane animation: panes opening, closing and re-spreading. Pass it only when
    /// `IDEEditorLayoutPaths.keepsPlaces` holds, or a pane that moves would play its own removal.
    func rebuildLayoutHosts(animated: Bool = false) {
        let panes = workbench.layout.flattenedPanes()
        let live = Set(panes.map(\.id))
        editorHosts.prune(keeping: live)
        // A pane's view reports its frame as it lays out, but its replacement (the tree is rebuilt
        // with a new identity on every layout change) reports before the old view disappears, so
        // clearing on disappear dropped the frame of a pane that survived a split.
        editorPaneFrames = editorPaneFrames.filter { live.contains($0.key) }
        tabBarGeometry = tabBarGeometry.filter { live.contains($0.key) }
        for pane in panes {
            let host = host(for: pane.id)
            if pane.selectedDocument != nil {
                showDocument(in: pane, host: host)
            }
        }
        if animated {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { editorHosts.bumpLayoutEpoch() }
        } else {
            editorHosts.bumpLayoutEpoch()
        }
        refreshPresentation()
    }

    func activatePane(_ paneID: UUID) {
        let host = host(for: paneID)
        let alreadyActive = workbench.activePaneID == paneID && adapter.textView === host.textView
        let sameDocument = host.loadedDocumentID == workbench.activePane.selectedDocumentID
        if alreadyActive && sameDocument {
            return
        }
        // Sync whichever pane is currently wired up (identified by `adapter.textView`, not
        // `workbench.activePaneID` — a caller such as `split(edge:)` may have already moved that
        // forward) into its document before switching away, so a second pane on the same document
        // picks up these edits instead of showing stale content.
        if let outgoingTextView = adapter.textView, outgoingTextView !== host.textView,
           let outgoingPane = workbench.panes.first(where: { editorHosts.peek($0.id)?.textView === outgoingTextView }),
           let outgoingHost = editorHosts.peek(outgoingPane.id),
           let outgoingDocument = outgoingPane.selectedDocument {
            syncTextViewToDocument(outgoingTextView, document: outgoingDocument, from: outgoingHost)
        }
        workbench.activatePane(paneID)
        tabs.publishActivePane()
        adapter.textView = host.textView
        host.textView.editorDelegate = adapter
        palette.retarget(to: host.textView)
        showDocument(in: workbench.activePane, host: host)
        adapter.refreshCachedDocuments()
        if workbench.activePane.selectedDocument?.contentKind != .binary {
            host.intelligenceController?.refreshDiagnostics()
            host.intelligenceController?.refreshBreadcrumbs()
        }
        structure.refresh()
        updateStatus(from: host.textView)
        refreshPresentation()
        Task { await workspaceBridge.syncPane(workbench.activePane) }
    }
}
