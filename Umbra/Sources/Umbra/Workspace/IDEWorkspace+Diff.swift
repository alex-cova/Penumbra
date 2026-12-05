import AppKit
import GitIntelligence
import Penumbra

/// Diff tabs: opening them from the Changes list, History, the Git menu and the editor's context
/// menu, and what their sessions need from the workspace (file contents, git, saving).
extension IDEWorkspace {
    // MARK: - Opening

    /// Opens `request` in a diff tab, or selects the tab already showing it. `siblings` are the
    /// files Previous/Next File step through.
    func openDiff(_ request: IDEDiffRequest, siblings: [IDEDiffRequest] = [], revealingRightLine line: Int? = nil) {
        for pane in workbench.panes {
            for document in pane.documents where document.contentKind == .diff {
                if diffSessionStore.session(for: document.id)?.request.id == request.id {
                    selectTab(document.id, in: pane.id)
                    return
                }
            }
        }
        let document = WorkbenchDocument(displayName: request.title)
        document.contentKind = .diff
        let session = makeDiffSession(request, siblings: siblings, documentID: document.id)
        session.revealRightLine = line
        diffSessionStore.register(session, for: document.id)
        presentDiffDocument(document)
    }

    /// A row of the Changes list: index ↔ working tree when unstaged, HEAD ↔ index when staged.
    /// Previous/Next File walk the rows of the same section. The sidebar preview builds this same request.
    func openChangeDiff(path: String, staged: Bool) {
        let requests = IDEGitChangeDiff.requests(in: gitStatus.changes, staged: staged)
        guard let request = requests.first(where: { $0.filePath == path }) else { return }
        openDiff(request, siblings: requests)
    }

    /// One file of a commit against its parent, with the commit's other files as siblings.
    func openCommitDiff(hash: String, shortHash: String, file: GitChangedFile, files: [GitChangedFile]) {
        guard let request = commitDiffRequests(hash: hash, shortHash: shortHash, files: [file]).first else { return }
        openDiff(request, siblings: commitDiffRequests(hash: hash, shortHash: shortHash, files: files))
    }

    /// One request per file of a commit (each against the commit's first parent), in `files` order.
    func commitDiffRequests(hash: String, shortHash: String, files: [GitChangedFile]) -> [IDEDiffRequest] {
        guard let root = gitStatus.repositoryRootPath else { return [] }
        return files.map {
            IDEDiffRequest.commitFile(hash: hash, shortHash: shortHash, path: $0.path, oldPath: $0.oldPath, repositoryRoot: root)
        }
    }

    /// One file of a branch comparison, branch against branch, with the other files as siblings.
    func openBranchDiff(left: String, right: String, file: GitChangedFile) {
        guard let root = gitStatus.repositoryRootPath else { return }
        func request(_ file: GitChangedFile) -> IDEDiffRequest {
            IDEDiffRequest.revisions(left: left, right: right, path: file.path, oldPath: file.oldPath, repositoryRoot: root)
        }
        let siblings = gitStatus.comparison?.files.map(request) ?? []
        openDiff(request(file), siblings: siblings)
    }

    /// The active file against HEAD, a branch or a tag.
    func openWorkingTreeDiff(against revision: GitRevision, title: String) {
        guard let url = activeFileForDiff, let relative = gitStatus.repositoryRelativePath(for: url.path) else {
            showGitNotice("No Diff", "The active file is not in a git repository.")
            return
        }
        openDiff(.workingTree(path: url.path, relativePath: relative, against: revision, revisionTitle: title))
    }

    /// Compare with Clipboard: the clipboard on the left, the active file (or buffer) on the right.
    func compareActiveFileWithClipboard() {
        guard let clipboard = NSPasteboard.general.string(forType: .string) else {
            showGitNotice("Clipboard Is Empty", "Copy some text to compare it with the file.")
            return
        }
        let pane = workbench.activePane
        guard let document = pane.selectedDocument, document.contentKind == .text else { return }
        let path = document.url?.standardizedFileURL.path
        let text = path == nil ? host(for: pane.id).textView.text : nil
        openDiff(.clipboard(clipboard, path: path, text: text, name: document.displayName))
    }

    /// Editor context-menu items: Compare with Clipboard, and for a file in the repository its
    /// diff with HEAD.
    func diffContextMenuItems(url: URL?) -> [NSMenuItem] {
        var items: [NSMenuItem] = [.separator()]
        if let url, gitStatus.repositoryRelativePath(for: url.standardizedFileURL.path) != nil {
            items.append(IDEClosureMenuItem(title: "Show Diff with HEAD") { [weak self] in
                self?.openWorkingTreeDiff(against: .head, title: "HEAD")
            })
        }
        items.append(IDEClosureMenuItem(title: "Compare with Clipboard") { [weak self] in
            self?.compareActiveFileWithClipboard()
        })
        if let url, gitStatus.repositoryRelativePath(for: url.standardizedFileURL.path) != nil {
            items.append(IDEClosureMenuItem(title: "Show History for Selection") { [weak self] in
                self?.showSelectionHistory()
            })
            items.append(IDEClosureMenuItem(title: "Show History for Method") { [weak self] in
                self?.showDeclarationHistory(.method)
            })
            items.append(IDEClosureMenuItem(title: "Show History for Class") { [weak self] in
                self?.showDeclarationHistory(.type)
            })
            items.append(IDEClosureMenuItem(title: blame.isEnabled(for: url) ? "Close Annotations" : "Annotate with Git Blame") { [weak self] in
                self?.toggleGitBlame()
            })
            items.append(IDEClosureMenuItem(title: "Rollback Change at Caret") { [weak self] in
                self?.rollbackChangeAtCaret()
            })
            items.append(IDEClosureMenuItem(title: "Open on Web") { [weak self] in
                self?.openActiveFileOnWeb()
            })
            items.append(IDEClosureMenuItem(title: "Copy Web Link") { [weak self] in
                self?.openActiveFileOnWeb(copy: true)
            })
        }
        return items
    }

    /// The Log narrowed to the commits that changed the selected lines (the caret's line when
    /// nothing is selected) of the active file.
    func showSelectionHistory() {
        let pane = workbench.activePane
        guard let document = pane.selectedDocument, document.contentKind == .text,
              let url = document.url?.standardizedFileURL,
              gitStatus.repositoryRelativePath(for: url.path) != nil else {
            showGitNotice("No Line History", "The active file is not in a git repository.")
            return
        }
        let textView = host(for: pane.id).textView
        let range = textView.selectedRange
        let first = textView.textLocation(at: range.location)?.lineNumber ?? 0
        let lastOffset = range.length > 0 ? max(range.location, NSMaxRange(range) - 1) : range.location
        let last = textView.textLocation(at: lastOffset)?.lineNumber ?? first
        gitStatus.showLineHistory(path: url.path, startLine: first + 1, endLine: max(first, last) + 1)
        showBottomTab(.sourceControl)
    }

    private var activeFileForDiff: URL? {
        guard let document = workbench.activePane.selectedDocument, document.contentKind == .text else { return nil }
        return document.url?.standardizedFileURL
    }

    // MARK: - Sessions

    /// A session for a viewer that is not a tab. Nothing retitles. History passes `embeddedPrefix`
    /// and starts unified; the Changes preview passes `changesPrefix` and starts side-by-side.
    /// The caller reloads this session: it is not registered in `IDEDiffSessionStore`.
    func makeEmbeddedDiffSession(
        _ request: IDEDiffRequest,
        siblings: [IDEDiffRequest],
        settingsPrefix: String = IDEDiffSettings.embeddedPrefix,
        defaultLayout: IDEDiffLayout = .unified
    ) -> IDEDiffSession {
        makeDiffSession(
            request,
            siblings: siblings,
            documentID: nil,
            settings: .load(prefix: settingsPrefix, defaultLayout: defaultLayout),
            settingsPrefix: settingsPrefix
        )
    }

    private func makeDiffSession(
        _ request: IDEDiffRequest,
        siblings: [IDEDiffRequest],
        documentID: UUID?,
        settings: IDEDiffSettings = .load(),
        settingsPrefix: String = IDEDiffSettings.tabPrefix
    ) -> IDEDiffSession {
        let session = IDEDiffSession(request: request, siblings: siblings, settings: settings, settingsPrefix: settingsPrefix)
        session.loadContent = { [weak self] source in
            guard let self else { return .failed("The window was closed.") }
            if case .workingTree(let path) = source, let live = self.unsavedEditorText(atPath: path) {
                return .text(live)
            }
            return await self.gitStatus.diffContent(source)
        }
        session.readOnlyReasonProvider = { [weak self] path in
            self?.unsavedEditorText(atPath: path) == nil ? nil : "Unsaved changes in the editor tab: save them to edit here"
        }
        session.indexBlobID = { [weak self] path in
            await self?.gitStatus.indexBlobID(relativePath: path)
        }
        session.applyIndexPatch = { [weak self] request in
            await self?.gitStatus.applyHunk(request) ?? "The window was closed."
        }
        session.confirmOverwrite = { path in
            IDEWorkspace.askToOverwriteChangedFile(named: (path as NSString).lastPathComponent)
        }
        session.onSaved = { [weak self] _ in
            // Clean editor tabs of the file pick up the new text; git sees the change.
            self?.gitStatus.onWorkingTreeChanged?()
            self?.gitStatus.refresh()
        }
        session.onRequestChanged = { [weak self, weak session] in
            guard let self, let session, let documentID else { return }
            self.workbench.allDocuments().first { $0.id == documentID }?.displayName = session.request.title
            self.refreshTabPresentation()
        }
        return session
    }

    /// The live text of an open editor holding unsaved changes to `path`, else nil (the disk is current).
    private func unsavedEditorText(atPath path: String) -> String? {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard workbench.allDocuments().contains(where: {
            $0.contentKind == .text && $0.isDirty && $0.url?.standardizedFileURL.path == standardized
        }) else { return nil }
        return openBufferText(for: URL(fileURLWithPath: standardized))
    }

    /// After git or the disk changed (a save, a stage, a pull), every diff tab reloads; one whose
    /// texts did not change keeps its scroll position and caret.
    func reloadDiffSessions() {
        diffSessionStore.reloadAll()
    }

    func closeDiffSession(_ documentID: UUID, in pane: EditorPane) {
        if let merge = diffSessionStore.removeMerge(for: documentID) {
            hostCache.peek(pane.id)?.createdDiffViewer?.mergeViewer.detach(merge)
            merge.cancel()
            return
        }
        guard let session = diffSessionStore.removeSession(for: documentID) else { return }
        hostCache.peek(pane.id)?.createdDiffViewer?.detach(session)
        session.save()
        session.cancel()
    }

    func closeAllDiffSessions() {
        let removed = diffSessionStore.removeAll()
        for merge in removed.merges { merge.cancel() }
        for session in removed.diffs {
            session.save()
            session.cancel()
        }
    }

    /// Jump to Source: the file at a 0-based line.
    func openDiffSource(path: String, line: Int) {
        let url = URL(fileURLWithPath: path)
        let text = openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let lines = IDEDiffText(text)
        let location = lines.lines[min(max(line, 0), lines.lineCount - 1)].location
        Task { await openDocument(from: url, selecting: NSRange(location: location, length: 0)) }
    }
}
