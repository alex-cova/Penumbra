import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// Presenting a tab in its pane: which viewer covers the editor, loading a text document into the
/// pane's text view (`showDocument`, `applyState`), and keeping the panes that share a document in
/// step. Typing-path code: `IDEHostEditCostTests` and `IDERootViewInvalidationTests` guard it.
extension IDEWorkspace {
    /// Writes `textView`'s live content back into `document` and bumps `document.contentGeneration`
    /// when the content actually changed, so another pane showing the same document (from a split)
    /// can tell its own loaded content is now stale. `host` is the pane host `textView` belongs to:
    /// its own content already reflects this generation, so it needs no reload for itself.
    func syncTextViewToDocument(_ textView: TextView, document: WorkbenchDocument, from host: IDEEditorPaneHost) {
        var changed = false
        if document.isFileBacked {
            // File-backed `document.text` is empty by design, so compare the live buffer's
            // generation rather than treating every sync (tab switch, ⌘N) as an edit.
            changed = host.loadedBufferGeneration != textView.contentGeneration
        } else {
            let newText = textView.text
            if newText != document.text {
                document.text = newText
                changed = true
            }
        }
        // Every caret, not only the primary one: recovery copies a background tab from this
        // (audit CE-03/CE-23), and switching back puts them all back.
        document.setSelectedRanges(textView.selectedRanges, primary: textView.selectedRange)
        document.scrollOffset = textView.contentOffset
        host.loadedBufferGeneration = textView.contentGeneration
        if changed {
            document.contentGeneration &+= 1
            host.loadedGeneration = document.contentGeneration
        }
    }

    /// Keeps the other panes showing this document in step with an edit made in `textView`:
    /// replays the ranged edits there, or reloads them from this pane when the edit had no single
    /// range (replace all, undo of a batch) or a pane no longer matches.
    func mirrorEdits(from textView: TextView) {
        let changes = pendingMirrorChanges.removeValue(forKey: ObjectIdentifier(textView)) ?? []
        guard editorHosts.hostedPaneIDs.count > 1 else {
            return
        }
        let hosts = workbench.panes.compactMap { pane in editorHosts.peek(pane.id).map { (pane: pane, host: $0) } }
        guard let source = hosts.first(where: { $0.host.textView === textView }),
              let documentID = source.host.loadedDocumentID,
              let document = source.pane.selectedDocument, document.id == documentID else { return }
        let siblings = hosts.filter { $0.host !== source.host && $0.host.loadedDocumentID == documentID }
        guard !siblings.isEmpty else {
            return
        }

        var needsReload: [(pane: EditorPane, host: IDEEditorPaneHost)] = []
        for sibling in siblings {
            let applied = !changes.isEmpty && changes.allSatisfy { change in
                sibling.host.textView.applyMirroredEdit(change.range, replacementText: change.replacementText)
            }
            if applied, sibling.host.textView.documentLength == textView.documentLength {
                sibling.host.markdownPreviewController.refresh()
                sibling.host.noteJSONDiagramEdited()
                sibling.host.noteCSVTableEdited()
                scheduleSemanticHighlighting(host: sibling.host, languageIdentifier: document.intelligenceLanguageIdentifier)
            } else {
                needsReload.append(sibling)
            }
        }
        if needsReload.isEmpty {
            // Every pane holds the same buffer now, so none of them is stale: without this, the
            // next focus switch would see a newer generation and rebuild the other pane.
            document.contentGeneration &+= 1
            for entry in [source] + siblings {
                entry.host.loadedGeneration = document.contentGeneration
                entry.host.loadedBufferGeneration = entry.host.textView.contentGeneration
            }
            return
        }
        syncTextViewToDocument(textView, document: document, from: source.host)
        for sibling in needsReload {
            showDocument(in: sibling.pane, host: sibling.host)
        }
    }

    /// The freshest known text for `document`: the live content of whichever open pane's host is
    /// currently caught up with `document.contentGeneration`, then any host still showing this
    /// document (its buffer is valid even if a sibling just bumped generation), then
    /// `document.text`. File-backed documents keep `text` empty, so the host fallbacks are what
    /// stop a tab/split switch from rebuilding an empty editor.
    func sourceText(for document: WorkbenchDocument) -> String {
        var staleHostText: String?
        for pane in workbench.panes {
            guard let host = editorHosts.peek(pane.id),
                  host.loadedDocumentID == document.id
            else { continue }
            let text = host.textView.text
            if host.loadedGeneration == document.contentGeneration {
                return text
            }
            if staleHostText == nil {
                staleHostText = text
            }
        }
        if let staleHostText {
            return staleHostText
        }
        // A tab no pane shows keeps its text in the piece tree (`document.text` is empty for a
        // file-backed document), so read it from there; the disk copy would miss edits the
        // refactoring just applied to it.
        if document.isFileBacked, let stored = document.storedFileBackedText() {
            return stored
        }
        return document.text
    }

    /// Re-shows the auxiliary viewers (JSON diagram, CSV table) that are still
    /// applicable, hiding the ones the new document replaced.
    private func syncAuxiliaryViewers(for host: IDEEditorPaneHost) {
        if host.isJSONDiagramVisible {
            host.revealJSONDiagramIfVisible()
        } else {
            host.diagramViewer.hide()
        }
        if host.isCSVTableVisible {
            host.revealCSVTableIfVisible()
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func showDocument(
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        guard let document = pane.selectedDocument else {
            return
        }
        // What VoiceOver calls the editor's text area: the file it shows.
        host.textView.accessibilityEditorLabel = "\(document.displayName), editor"
        if document.contentKind != .profile { host.profileViewer.hide() }
        if document.contentKind != .heapDump { host.heapDumpViewer.hide() }
        if document.contentKind != .multiBuffer { host.hideMultiBufferViewer() }
        if let handler = Self.documentKindHandlers[document.contentKind] {
            handler.show(self, document, pane, host)
            return
        }
        host.hexViewer.hide()
        host.hideDiffViewer()
        host.imageViewerController.hide()
        host.textView.languageIdentifier = document.intelligenceLanguageIdentifier
        host.markdownPreviewController.documentBaseURL = document.url
        host.markdownPreviewController.closeIfNotMarkdown()
        host.closeJSONDiagramIfNotJSON()
        host.closeCSVTableIfNotCSV()
        syncAuxiliaryViewers(for: host)
        adapter.bindNavigationHistory(to: host.textView, document: document)
        let isSameDocument = host.loadedDocumentID == document.id
        if isSameDocument, document.pendingState == nil, host.loadedGeneration == document.contentGeneration {
            return
        }
        if isSameDocument {
            // A different pane showing this same document (from a split) just synced newer
            // content into it. Capture this pane's own scroll/selection before reloading so
            // `applyState` can restore them instead of jumping to wherever the other pane's
            // cursor happens to be.
            host.lastSelectedRange = host.textView.selectedRange
            host.lastScrollOffset = host.textView.contentOffset
        } else if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            // File-backed documents don't store text on the model. Snapshot the live buffer
            // before this TextView is overwritten so switching back (or a sibling pane
            // picking up edits) can restore it instead of rebuilding from empty `text`.
            previous.pendingState = host.textView.makeCapturedState()
        }
        if let state = document.pendingState {
            document.pendingState = nil
            host.applyGate.bump()
            applyState(state, for: document, in: pane, host: host)
            return
        }
        // Untitled / empty in-memory buffers can apply on the main queue immediately. Doing
        // this through `prepareAndApply` raced sibling panes: they would reload from empty
        // `document.text` while this pane still held the previous file's buffer.
        if !document.isFileBacked, document.text.isEmpty {
            host.applyGate.bump()
            applyState(
                TextViewState(text: "", theme: IDEEditorTheme.shared.current),
                for: document,
                in: pane,
                host: host
            )
            return
        }
        // A restored tab's bytes are still on their way. Applying the empty stand-in here builds a
        // text state the reload throws away, and it competes with that read.
        if isRestoringFileBackedDocuments, document.isFileBacked, document.pendingState == nil {
            return
        }
        let generation = host.applyGate.bump()
        PenumbraStateBuilder.prepareAndApply(
            text: sourceText(for: document),
            theme: IDEEditorTheme.shared.current,
            lineHeightMultiplier: CGFloat(preferences.lineHeightMultiplier),
            language: document.language,
            languageProvider: Self.languageProvider,
            manualInjectionProvider: manualInjectionProvider(for: document),
            generation: generation,
            isCurrent: { [host] gen in host.applyGate.matches(gen) },
            apply: { [weak self, weak host] state in
                guard let self, let host else {
                    return
                }
                self.applyState(state, for: document, in: pane, host: host)
            }
        )
    }

    /// Puts a diff tab's viewer over the pane's editor, keeping the text document it replaces.
    func showDiffDocument(
        _ document: WorkbenchDocument,
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        if let merge = diffs.sessions.mergeSession(for: document.id) {
            showMergeDocument(merge, document: document, in: pane, host: host)
            return
        }
        guard let session = diffs.sessions.session(for: document.id) else {
            return
        }
        changeMarkers.hide(on: host.textView)
        if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            previous.pendingState = host.textView.makeCapturedState()
        }
        host.markdownPreviewController.closeIfNotMarkdown()
        host.hideJSONDiagram()
        host.hideCSVTable()
        host.imageViewerController.hide()
        host.diffViewer.onJumpToSource = { [weak self] path, line in
            self?.diffs.openDiffSource(path: path, line: line)
        }
        host.diffViewer.show(session, preferences: preferences)
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            host.diffViewer.focus()
        }
    }

    /// Puts a merge tab's viewer over the pane's editor, keeping the text document it replaces.
    private func showMergeDocument(
        _ session: IDEMergeSession,
        document: WorkbenchDocument,
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        changeMarkers.hide(on: host.textView)
        if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            previous.pendingState = host.textView.makeCapturedState()
        }
        host.markdownPreviewController.closeIfNotMarkdown()
        host.hideJSONDiagram()
        host.hideCSVTable()
        host.imageViewerController.hide()
        host.diffViewer.show(session, preferences: preferences)
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            host.diffViewer.focus()
        }
    }

    /// Puts a diagram tab's viewer over the pane's editor, keeping the text document it replaces.
    func showDiagramDocument(
        _ document: WorkbenchDocument,
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        guard let session = diagrams.store.session(for: document.id) else {
            return
        }
        changeMarkers.hide(on: host.textView)
        if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            previous.pendingState = host.textView.makeCapturedState()
        }
        host.markdownPreviewController.closeIfNotMarkdown()
        host.hideJSONDiagram(hidingViewer: false)
        host.hideCSVTable()
        host.imageViewerController.hide()
        host.hideDiffViewer()
        host.diagramViewer.show(session)
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            host.diagramViewer.focus()
        }
    }

    /// Opens a diagram tab (already set up with its session) in the active pane.
    func presentDiagramDocument(_ document: WorkbenchDocument) {
        presentDiffDocument(document)
    }

    /// Opens a diff tab (already set up with its session) in the active pane.
    func presentDiffDocument(_ document: WorkbenchDocument) {
        workbench.openDocument(document)
        agent.dismissPage()
        mode.leaveTerminalModeForEditor()
        mode.leaveGitModeForEditor()
        showsWelcome = false
        rebuildLayoutHosts()
        activatePane(workbench.activePaneID)
        refreshPresentation()
    }

    /// Re-shows the tab bar after a diff tab's title changed.
    func refreshTabPresentation() {
        refreshPresentation()
    }

    func showImageDocument(
        _ document: WorkbenchDocument,
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        guard let url = document.url else {
            return
        }
        let isSameDocument = host.loadedDocumentID == document.id
        if isSameDocument, host.imageViewerController.isShowing(url: url) {
            return
        }
        if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            previous.pendingState = host.textView.makeCapturedState()
        }
        host.markdownPreviewController.closeIfNotMarkdown()
        host.hideJSONDiagram()
        host.hideCSVTable()
        changeMarkers.hide(on: host.textView)
        host.imageViewerController.show(url: url)
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            adapter.refreshCachedDocuments()
            host.imageViewerController.focusForInteraction()
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func applyState(
        _ state: TextViewState,
        for document: WorkbenchDocument,
        in pane: EditorPane,
        host: IDEEditorPaneHost
    ) {
        // A same-document refresh (another pane on the same document just synced newer content)
        // restores this pane's own captured position; a genuine switch to a different document
        // uses that document's last-known position instead.
        let isSameDocumentRefresh = host.loadedDocumentID == document.id
        host.textView.setState(state)
        // Before preferences and editability are applied below: the tier overrides both (F25).
        host.textView.largeFileTier = document.largeFileNotice?.tier ?? .normal
        if isSameDocumentRefresh, let lastSelectedRange = host.lastSelectedRange {
            host.textView.selectedRange = lastSelectedRange
        } else if document.multipleSelectedRanges.count > 1 {
            let length = host.textView.documentLength
            let valid = document.multipleSelectedRanges.filter { $0.location >= 0 && $0.length >= 0 && NSMaxRange($0) <= length }
            if valid.isEmpty {
                host.textView.selectedRange = document.selectedRange
            } else {
                host.textView.selectedRanges = valid
            }
        } else {
            host.textView.selectedRange = document.selectedRange
        }
        if isSameDocumentRefresh, let lastScrollOffset = host.lastScrollOffset {
            host.textView.contentOffset = lastScrollOffset
        } else if document.scrollOffset != .zero {
            host.textView.contentOffset = document.scrollOffset
        }
        host.lastSelectedRange = nil
        host.lastScrollOffset = nil
        preferences.apply(to: host.textView)
        let readOnlySource = document.url.map { url in
            JavaAttachedSources.isExtractedSource(url) || DependencySourceLocation.isGeneratedInterface(url)
        } ?? false
        host.textView.isEditable = !readOnlySource
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        host.loadedBufferGeneration = host.textView.contentGeneration
        if let controller = host.intelligenceController {
            configureAnnotations(on: controller, for: document)
            controller.refreshInlayHints(reusingSharedResults: true)
            controller.refreshCodeVision(reusingSharedResults: true)
        }
        host.textView.layoutSubtreeIfNeeded()
        if let pending = host.pendingReveal, pending.documentID == document.id {
            host.pendingReveal = nil
            host.textView.selectedRange = pending.range
            host.textView.scrollRangeToCenter(pending.range)
        }
        // `setState` above does not route through `textViewDidChange`, so a preview left open
        // from the previous document in this pane would otherwise keep showing stale content
        // until the next keystroke.
        host.markdownPreviewController.refresh()
        host.refreshJSONDiagram()
        host.refreshCSVTable()
        scheduleSemanticHighlighting(host: host, languageIdentifier: document.intelligenceLanguageIdentifier, delay: .zero)
        scheduleLineMarkers(host: host, languageIdentifier: document.intelligenceLanguageIdentifier, delay: .zero)
        languageSettle.schedule(
            for: host.textView, delay: .zero, settle: documentSettle, languages: languages, proposesEdits: false
        )
        // `setState` cleared the blame column and the change spans; bring both back.
        blame.refresh(textView: host.textView, url: document.url, git: gitStatus, force: true)
        profiler.applyLineHints(to: host.textView, url: document.url)
        applyBookmarkGutter(to: host, document: document)
        changeMarkers.refresh(textView: host.textView, url: document.url, git: gitStatus, force: true, delay: .zero)
        if pane.id == workbench.activePaneID {
            adapter.refreshCachedDocuments()
            // The same document again is a reload nobody asked for by key: the agent, git or another
            // program wrote the file. Whoever is typing, often in the chat that caused it, goes on.
            if isSameDocumentRefresh {
                // The keyboard stays where it is.
            } else if host.isJSONDiagramVisible {
                host.diagramViewer.focus()
            } else if host.isCSVTableVisible {
                host.csvTableView.focus()
            } else {
                host.textView.focusTextInputWhenReady()
            }
            host.intelligenceController?.refreshDiagnostics()
        }
    }
}
