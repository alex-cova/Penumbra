import AppKit
import EditorIntelligence
import func EditorIntelligence.runDetached
import JavaIntelligence
import Penumbra

/// Multibuffer tabs: opening one from Find in Files, Usages or Problems, showing it in a pane,
/// writing its edits to the files, and letting it go when the tab closes.
extension IDEWorkspace {
    // MARK: - Opening

    /// Opens `hits` in a new multibuffer tab: a few lines around each, grouped by file.
    /// - Parameter requery: asks for the hits again, for a tab whose list goes stale; Reload then
    ///   shows what it finds now (a tab with unsaved edits just reads its files again).
    func openMultiBuffer(
        title: String,
        hits: [IDEMultiBufferHit],
        requery: (@MainActor () async -> [IDEMultiBufferHit])? = nil
    ) {
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits) { [weak self] url in
            self?.multiBufferSourceText(of: url)
        }
        guard !excerpts.isEmpty else {
            notifications.post("Nothing to show in a multibuffer", detail: "None of the files could be read.", severity: .warning)
            return
        }
        let session = IDEMultiBufferSession(title: title, projectRoot: projectRootURL, excerpts: excerpts)
        session.requery = requery
        let document = WorkbenchDocument(displayName: title)
        document.contentKind = .multiBuffer
        multiBuffers.register(session, for: document.id)
        presentDiagramDocument(document)
    }

    /// Every file git sees as changed, at the places it differs from `HEAD`: the working tree
    /// against `HEAD`, so staged and unstaged changes are both in it. Reload asks git again.
    func openChangesInMultiBuffer() {
        guard gitStatus.isRepository else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.gitChangeHits()
            guard !result.hits.isEmpty else {
                self.notifications.post("No changes to show", detail: "The working tree matches HEAD.", severity: .info)
                return
            }
            if result.omittedFiles > 0 {
                self.notifications.post(
                    "Some changed files are not in the multibuffer",
                    detail: "Only the first \(IDEMultiBufferChanges.fileLimit) of \(IDEMultiBufferChanges.fileLimit + result.omittedFiles) changed files are shown.",
                    severity: .info
                )
            }
            let title = "Changes (\(result.fileCount) \(result.fileCount == 1 ? "file" : "files"))"
            self.openMultiBuffer(title: title, hits: result.hits) { [weak self] in
                await self?.gitChangeHits().hits ?? []
            }
        }
    }

    /// The hits of every changed file, and how many files they come from.
    func gitChangeHits() async -> (hits: [IDEMultiBufferHit], fileCount: Int, omittedFiles: Int) {
        let changes = gitStatus.changes.filter { change in
            let statuses = [change.staged, change.unstaged].compactMap { $0 }
            return !statuses.isEmpty && !statuses.contains(.ignored)
        }
        var hits: [IDEMultiBufferHit] = []
        var files = 0
        for change in changes.prefix(IDEMultiBufferChanges.fileLimit) {
            if Task.isCancelled { break }
            let url = URL(fileURLWithPath: change.path).standardizedFileURL
            // A deleted file has nothing to show; a folder (an untracked directory) has no text.
            guard let buffer = multiBufferSourceText(of: url) else { continue }
            let head = await gitStatus.headContents(relativePath: change.originalPath ?? change.relativePath)
            guard head.found else { continue }
            let fileHits = await runDetached {
                IDEMultiBufferChanges.hits(head: head.data, buffer: buffer, url: url)
            }
            if !fileHits.isEmpty {
                hits += fileHits
                files += 1
            }
        }
        return (hits, files, max(0, changes.count - IDEMultiBufferChanges.fileLimit))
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

    /// Go to Implementation (and the other navigation lists) with every target in one tab.
    func openNavigationChoicesInMultiBuffer(_ locations: [Location], title: String) {
        let (hits, skipped) = IDEMultiBufferHit.hits(from: locations) { url in
            url.isFileURL && !JavaAttachedSources.isExtractedSource(url) && !DependencySourceLocation.isGeneratedInterface(url)
        }
        guard !hits.isEmpty else { return }
        if skipped > 0 {
            notifications.post(
                "Some targets are not in the multibuffer",
                detail: "\(skipped) \(skipped == 1 ? "target is" : "targets are") in library code or not a file, which a multibuffer does not edit.",
                severity: .info
            )
        }
        openMultiBuffer(title: "\(title) (\(hits.count))", hits: hits)
    }

    /// Whether a navigation list is worth offering as a multibuffer: two or more targets that are files.
    static func canOpenInMultiBuffer(_ locations: [Location]) -> Bool {
        locations.filter { $0.target == .source && $0.url?.isFileURL == true }.count >= 2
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
        if multiBuffers.session(for: document.id) == nil {
            restoreMultiBufferSession(for: document)
        }
        guard let session = multiBuffers.session(for: document.id) else {
            // Nothing to show it from (its files are gone, or it came from an older build): the tab goes.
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
            if session.requery != nil, !session.isDirty {
                self.requeryMultiBuffer(session, document: document, viewer: viewer)
                return
            }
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

    /// Reload on a tab whose hits are a query (the git changes): asks again and shows the answer in
    /// a new session, since the hits decide the headers' language.
    private func requeryMultiBuffer(_ session: IDEMultiBufferSession, document: WorkbenchDocument, viewer: IDEMultiBufferViewerView?) {
        guard let requery = session.requery else { return }
        Task { @MainActor [weak self, weak viewer] in
            guard let self else { return }
            let hits = await requery()
            let excerpts = IDEMultiBufferBuilder.excerpts(for: hits) { [weak self] url in self?.multiBufferSourceText(of: url) }
            guard !excerpts.isEmpty else {
                self.notifications.post("Nothing left to show", detail: "The query finds no places any more.", severity: .info)
                return
            }
            // A pause in typing may have left edits unread, or the user may have typed since the click.
            guard self.multiBuffers.session(for: document.id) === session, !session.isDirty else { return }
            let files = Set(excerpts.map { $0.url }).count
            let title = session.title.replacingOccurrences(
                of: #"\(\d+ files?\)"#, with: "(\(files) \(files == 1 ? "file" : "files"))", options: .regularExpression
            )
            let fresh = IDEMultiBufferSession(title: title, projectRoot: self.projectRootURL, excerpts: excerpts)
            fresh.requery = requery
            self.multiBuffers.register(fresh, for: document.id)
            document.displayName = title
            viewer?.show(fresh, preferences: self.preferences)
            self.refreshPresentation()
        }
    }

    // MARK: - Session restore

    /// Writes each shown multibuffer's recipe into its tab, so the session file can bring it back.
    /// A tab that was restored and not shown yet keeps the recipe it came with.
    func storeMultiBufferRecipes() {
        for document in workbench.allDocuments() where document.contentKind == .multiBuffer {
            guard let session = multiBuffers.session(for: document.id) else { continue }
            document.hostData = IDEMultiBufferRecipe.make(
                title: session.title,
                excerpts: session.excerpts,
                collapsed: session.collapsedExcerptIDs,
                root: projectRootURL
            ).encoded()
        }
    }

    /// A restored tab starts clean: it is rebuilt from the recipe when it is first shown, with the
    /// lines as the files have them now.
    func markRestoredMultiBuffersClean() {
        for document in workbench.allDocuments() where document.contentKind == .multiBuffer {
            document.isDirty = false
        }
    }

    /// Builds the session of a restored tab from the recipe it carries. Nothing happens for a tab
    /// without one, or when none of its excerpts can be read.
    func restoreMultiBufferSession(for document: WorkbenchDocument) {
        guard let data = document.hostData, let recipe = IDEMultiBufferRecipe.decode(data) else { return }
        let restored = recipe.excerpts(root: projectRootURL) { [weak self] url in
            self?.multiBufferSourceText(of: url)
        }
        guard !restored.excerpts.isEmpty else { return }
        let session = IDEMultiBufferSession(title: recipe.title, projectRoot: projectRootURL, excerpts: restored.excerpts)
        session.restoreCollapsed(restored.collapsed)
        multiBuffers.register(session, for: document.id)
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
