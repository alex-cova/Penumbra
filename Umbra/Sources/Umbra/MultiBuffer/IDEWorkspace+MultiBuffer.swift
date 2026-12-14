import AppKit
import EditorIntelligence
import Penumbra

/// Multibuffer tabs: opening one from Find in Files, Usages or Problems, showing it in a pane,
/// writing its edits to the files, and letting it go when the tab closes.
extension IDEWorkspace {
    // MARK: - Opening

    /// Opens `hits` in a new multibuffer tab: a few lines around each, grouped by file.
    func openMultiBuffer(title: String, hits: [IDEMultiBufferHit]) {
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits) { [weak self] url in
            self?.multiBufferSourceText(of: url)
        }
        guard !excerpts.isEmpty else {
            notifications.post("Nothing to show in a multibuffer", detail: "None of the files could be read.", severity: .warning)
            return
        }
        let session = IDEMultiBufferSession(title: title, projectRoot: projectRootURL, excerpts: excerpts)
        let document = WorkbenchDocument(displayName: title)
        document.contentKind = .multiBuffer
        multiBuffers.register(session, for: document.id)
        presentDiagramDocument(document)
    }

    /// Find in Files' results.
    func openSearchResultsInMultiBuffer() {
        let model = findInFiles
        guard !model.hits.isEmpty else { return }
        let hits = model.hits.map { IDEMultiBufferHit(url: $0.url, range: $0.range, kind: .match) }
        openMultiBuffer(title: "Search: \(model.query)", hits: hits)
    }

    /// The last Find Usages.
    func openUsagesInMultiBuffer() {
        let hits = usages.files.flatMap { file in
            file.usages.map { IDEMultiBufferHit(url: file.url, range: $0.range, kind: .match) }
        }
        guard !hits.isEmpty else { return }
        openMultiBuffer(title: "Usages (\(hits.count))", hits: hits)
    }

    /// The problems the Problems tab shows (its scope and severity filters applied).
    func openProblemsInMultiBuffer() {
        let hits = visibleProblems().files.flatMap { file in
            file.rows.map { row in
                IDEMultiBufferHit(url: row.url, range: row.diagnostic.range, kind: Self.multiBufferKind(of: row.diagnostic.severity))
            }
        }
        guard !hits.isEmpty else { return }
        openMultiBuffer(title: "Problems", hits: hits)
    }

    static func multiBufferKind(of severity: DiagnosticSeverity) -> IDEMultiBufferHit.Kind {
        switch severity {
        case .error: .error
        case .warning: .warning
        case .information, .hint: .information
        }
    }

    /// A file's text as the user sees it: the open buffer with its unsaved edits, else the disk.
    func multiBufferSourceText(of url: URL) -> String? {
        openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
    }

    // MARK: - Showing

    /// Puts a multibuffer tab's viewer over the pane's editor, keeping the text document it replaces.
    func showMultiBufferDocument(_ document: WorkbenchDocument, in pane: EditorPane, host: IDEEditorPaneHost) {
        guard let session = multiBuffers.session(for: document.id) else {
            // A multibuffer is not restored with the session: a tab without one goes.
            let id = document.id
            Task { @MainActor [weak self] in self?.closeTab(id, in: pane.id) }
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
        host.diagramViewer.hide()
        host.hexViewer.hide()
        host.profileViewer.hide()
        host.heapDumpViewer.hide()
        // Files may have changed since the tab was last shown: the excerpts without edits follow.
        let refreshed = refreshMultiBufferExcerpts(session)
        let viewer = host.multiBufferViewer
        viewer.onJumpToSource = { [weak self] url, line in
            self?.revealSource(file: url, line: line, selectsLine: false)
        }
        viewer.onEdited = { [weak self] session in
            self?.multiBufferDidChange(session)
        }
        viewer.onRefresh = { [weak self, weak viewer] session in
            guard let self else { return }
            let anchor = viewer?.captureCaret()
            if self.refreshMultiBufferExcerpts(session) { viewer?.reloadText(keeping: anchor) }
        }
        viewer.sourceText = { [weak self] url in
            self?.multiBufferSourceText(of: url)
        }
        viewer.show(session, preferences: preferences)
        if refreshed { viewer.reloadText() }
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            viewer.focus()
        }
    }

    /// Reads the files of the session's excerpts again. True when an excerpt moved or changed.
    @discardableResult
    func refreshMultiBufferExcerpts(_ session: IDEMultiBufferSession) -> Bool {
        var changed = false
        for url in Set(session.excerpts.map(\.url)) {
            guard let source = multiBufferSourceText(of: url) else { continue }
            if session.refresh(url, source: source) { changed = true }
        }
        if changed { session.rebuildLayout() }
        return changed
    }

    // MARK: - Live updates

    /// Files changed (typed in another tab, or on disk): the multibuffers showing them follow,
    /// once the changes pause. Hidden tabs catch up when they are shown again.
    func noteMultiBufferSourcesChanged(_ urls: [URL]) {
        guard !multiBuffers.isEmpty, !urls.isEmpty else { return }
        let watched = multiBuffers.all.reduce(into: Set<URL>()) { $0.formUnion($1.session.sourceURLs) }
        let relevant = urls.map(\.standardizedFileURL).filter(watched.contains)
        guard !relevant.isEmpty else { return }
        multiBuffers.pendingSourceURLs.formUnion(relevant)
        multiBuffers.liveRefresh.schedule(after: IDEMultiBufferStore.liveRefreshDelay) { [weak self] in
            self?.refreshVisibleMultiBuffers()
        }
    }

    /// Brings every multibuffer on screen up to date with the files that changed. Excerpts with
    /// edits keep them; the caret stays on its file line.
    func refreshVisibleMultiBuffers() {
        let changedURLs = multiBuffers.pendingSourceURLs
        multiBuffers.pendingSourceURLs = []
        guard !changedURLs.isEmpty else { return }
        for pane in workbench.panes {
            guard let viewer = editorHosts.peek(pane.id)?.createdMultiBufferViewer,
                  !viewer.isHidden,
                  let session = viewer.session else { continue }
            viewer.commitPendingEdits()
            let anchor = viewer.captureCaret()
            var changed = false
            for url in session.sourceURLs where changedURLs.contains(url) {
                guard let source = multiBufferSourceText(of: url) else { continue }
                if session.refresh(url, source: source) { changed = true }
            }
            guard changed else { continue }
            session.rebuildLayout()
            viewer.reloadText(keeping: anchor)
            multiBufferDidChange(session)
        }
    }

    /// The excerpts read an edit back: the tab's unsaved mark follows them.
    func multiBufferDidChange(_ session: IDEMultiBufferSession) {
        guard let documentID = multiBuffers.documentID(of: session),
              let document = workbench.allDocuments().first(where: { $0.id == documentID }) else { return }
        guard document.isDirty != session.isDirty else { return }
        document.isDirty = session.isDirty
        refreshPresentation()
        updateUnsavedMarkers()
    }

    // MARK: - Saving

    /// Writes a multibuffer tab's edits to their files. Typing pauses do not: each write is a step
    /// in the undo history and Local History, and one per pause would bury the user's own.
    func saveMultiBuffer(_ document: WorkbenchDocument, reason: IDESaveReason) async -> IDESaveOutcome {
        guard reason != .autosaveIdle, let session = multiBuffers.session(for: document.id) else { return .clean }
        livePaneViewer(showing: document)?.commitPendingEdits()
        guard session.isDirty else {
            multiBufferDidChange(session)
            return .clean
        }
        let result = await writeMultiBuffer(session)
        // Zed saves a multibuffer by saving the buffers under it: the open files the edit went
        // into are saved too (closed ones were written on disk already).
        for url in result.applied {
            for open in workbench.allDocuments() where open.isDirty && open.contentKind == .text
                && open.url?.standardizedFileURL == url.standardizedFileURL {
                _ = await saveDocument(open, reason: reason)
            }
        }
        // Actions on save (a formatter) may have moved lines.
        refreshMultiBufferExcerpts(session)
        livePaneViewer(showing: document)?.reloadText()
        multiBufferDidChange(session)
        if !result.conflicts.isEmpty {
            let places = result.conflicts.prefix(3).map { "\(IDEMultiBufferSession.relativePath(of: $0.url, root: projectRootURL)):\($0.line)" }
            notifications.post(
                "Some multibuffer edits were not written",
                detail: "Their lines changed in the file since they were read: \(places.joined(separator: ", ")). Reload the multibuffer to see the file as it is now.",
                severity: .warning
            )
            return .conflict
        }
        if !result.failures.isEmpty {
            let detail = result.failures.map { "\($0.key.lastPathComponent): \($0.value)" }.joined(separator: "\n")
            notifications.post("Some multibuffer edits were not written", detail: detail, severity: .warning)
            return .failed(detail)
        }
        return .saved
    }

    /// Applies the session's edits as one refactoring step ("Edit in Multibuffer"): open files get
    /// the edit in their buffer (their tabs become unsaved), closed files are rewritten on disk.
    func writeMultiBuffer(
        _ session: IDEMultiBufferSession
    ) async -> (applied: [URL], conflicts: [IDEMultiBufferSession.Conflict], failures: [URL: String]) {
        var plans: [IDEMultiBufferSession.FilePlan] = []
        var conflicts: [IDEMultiBufferSession.Conflict] = []
        var failures: [URL: String] = [:]
        var urls: [URL] = []
        for excerpt in session.excerpts where excerpt.isDirty && !urls.contains(excerpt.url) {
            urls.append(excerpt.url)
        }
        for url in urls {
            guard let source = multiBufferSourceText(of: url) else {
                failures[url] = "The file could not be read."
                continue
            }
            let plan = session.planSave(of: url, source: source)
            conflicts += plan.conflicts
            if !plan.edits.isEmpty { plans.append(plan) }
        }
        guard !plans.isEmpty else { return ([], conflicts, failures) }
        var changes: [URL: [EditorIntelligence.TextEdit]] = [:]
        for plan in plans { changes[plan.url] = plan.edits }
        let result = await refactorings.apply(WorkspaceEdit(changes: changes, title: "Edit in Multibuffer"))
        let applied = Set(result.appliedFiles.map(\.standardizedFileURL))
        for plan in plans where applied.contains(plan.url.standardizedFileURL) {
            session.didSave(plan)
        }
        for (url, message) in result.failures { failures[url] = message }
        session.rebuildLayout()
        return (result.appliedFiles, conflicts, failures)
    }

    /// The viewer of the pane showing `document`, if one does.
    private func livePaneViewer(showing document: WorkbenchDocument) -> IDEMultiBufferViewerView? {
        for pane in workbench.panes {
            if let host = editorHosts.peek(pane.id), host.loadedDocumentID == document.id {
                return host.createdMultiBufferViewer
            }
        }
        return nil
    }

    // MARK: - Closing

    /// The tab closed: its viewer lets go, and edits not written yet are written now.
    func closeMultiBufferSession(_ documentID: UUID, in pane: EditorPane) {
        guard let session = multiBuffers.session(for: documentID) else { return }
        // A split may show the same tab in another pane: the session stays until the last one goes.
        let shownElsewhere = workbench.panes.contains { other in
            other.id != pane.id && other.documents.contains { $0.id == documentID }
        }
        editorHosts.peek(pane.id)?.createdMultiBufferViewer?.detach(session)
        guard !shownElsewhere else { return }
        multiBuffers.removeSession(for: documentID)
        guard session.isDirty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.writeMultiBuffer(session)
            if !result.conflicts.isEmpty || !result.failures.isEmpty {
                self.notifications.post(
                    "Some multibuffer edits were not written",
                    detail: "Their lines changed in the file, or the file could not be written.",
                    severity: .warning
                )
            }
        }
    }
}
