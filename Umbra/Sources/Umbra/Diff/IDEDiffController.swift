import AppKit
import GitIntelligence
import Penumbra

/// What diff tabs ask of the window: the tabs, git, the pane viewers and navigation.
@MainActor
protocol IDEDiffHost: IDEEditorAccess {
    var gitStatus: IDEGitStatusModel { get }
    func selectTab(_ documentID: UUID, in paneID: UUID?)
    func presentDiffDocument(_ document: WorkbenchDocument)
    /// Re-shows the tab bar after a diff tab's title changed.
    func refreshTabPresentation()
    func detachDiffViewer(_ session: IDEDiffSession, in paneID: UUID)
    func detachMergeViewer(_ session: IDEMergeSession, in paneID: UUID)
    func showGitNotice(_ title: String, _ detail: String)
    func askToOverwriteChangedFile(named name: String) -> Bool
    /// Jump to Source.
    func openDiffTarget(_ url: URL, selecting range: NSRange) async
}

/// Diff tabs: opening them from the Changes list, History, the Git menu and the editor's context
/// menu, and what their sessions need from the window (file contents, git, saving).
@MainActor @Observable
final class IDEDiffController {
    weak var host: (any IDEDiffHost)?

    /// The diff and merge sessions of the diff tabs.
    let sessions = IDEDiffSessionStore()

    @ObservationIgnored private let workbench: EditorWorkbench
    @ObservationIgnored private let pasteboard: NSPasteboard

    init(workbench: EditorWorkbench, pasteboard: NSPasteboard = .general) {
        self.workbench = workbench
        self.pasteboard = pasteboard
    }

    func attach(host: any IDEDiffHost) {
        self.host = host
    }

    // MARK: - Opening

    /// Opens `request` in a diff tab, or selects the tab already showing it. `siblings` are the
    /// files Previous/Next File step through.
    func openDiff(_ request: IDEDiffRequest, siblings: [IDEDiffRequest] = [], revealingRightLine line: Int? = nil) {
        for pane in workbench.panes {
            for document in pane.documents where document.contentKind == .diff {
                if sessions.session(for: document.id)?.request.id == request.id {
                    host?.selectTab(document.id, in: pane.id)
                    return
                }
            }
        }
        let document = WorkbenchDocument(displayName: request.title)
        document.contentKind = .diff
        let session = makeDiffSession(request, siblings: siblings, documentID: document.id)
        session.revealRightLine = line
        sessions.register(session, for: document.id)
        host?.presentDiffDocument(document)
    }

    /// A row of the Changes list: index ↔ working tree when unstaged, HEAD ↔ index when staged.
    /// Previous/Next File walk the rows of the same section. The sidebar preview builds this same request.
    func openChangeDiff(path: String, staged: Bool) {
        let requests = IDEGitChangeDiff.requests(in: host?.gitStatus.changes ?? [], staged: staged)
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
        guard let root = host?.gitStatus.repositoryRootPath else { return [] }
        return files.map {
            IDEDiffRequest.commitFile(hash: hash, shortHash: shortHash, path: $0.path, oldPath: $0.oldPath, repositoryRoot: root)
        }
    }

    /// One file of a branch comparison, branch against branch, with the other files as siblings.
    func openBranchDiff(left: String, right: String, file: GitChangedFile) {
        guard let root = host?.gitStatus.repositoryRootPath else { return }
        func request(_ file: GitChangedFile) -> IDEDiffRequest {
            IDEDiffRequest.revisions(left: left, right: right, path: file.path, oldPath: file.oldPath, repositoryRoot: root)
        }
        let siblings = host?.gitStatus.comparison?.files.map(request) ?? []
        openDiff(request(file), siblings: siblings)
    }

    /// The active file against HEAD, a branch or a tag.
    func openWorkingTreeDiff(against revision: GitRevision, title: String) {
        guard let url = activeFileForDiff, let relative = host?.gitStatus.repositoryRelativePath(for: url.path) else {
            host?.showGitNotice("No Diff", "The active file is not in a Git repository.")
            return
        }
        openDiff(.workingTree(path: url.path, relativePath: relative, against: revision, revisionTitle: title))
    }

    /// Compare with Clipboard: the clipboard on the left, the active file (or buffer) on the right.
    func compareActiveFileWithClipboard() {
        guard let clipboard = pasteboard.string(forType: .string) else {
            host?.showGitNotice("Clipboard Is Empty", "Copy some text to compare it with the file.")
            return
        }
        let pane = workbench.activePane
        guard let document = pane.selectedDocument, document.contentKind == .text else { return }
        let path = document.url?.standardizedFileURL.path
        let text = path == nil ? host?.activeEditor?.textView.text : nil
        openDiff(.clipboard(clipboard, path: path, text: text, name: document.displayName))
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
            return await self.host?.gitStatus.diffContent(source) ?? .failed("The window was closed.")
        }
        session.readOnlyReasonProvider = { [weak self] path in
            self?.unsavedEditorText(atPath: path) == nil ? nil : "Unsaved changes in the editor tab: save them to edit here"
        }
        session.indexBlobID = { [weak self] path in
            await self?.host?.gitStatus.indexBlobID(relativePath: path)
        }
        session.applyIndexPatch = { [weak self] request in
            await self?.host?.gitStatus.applyHunk(request) ?? "The window was closed."
        }
        session.confirmOverwrite = { [weak self] path in
            self?.host?.askToOverwriteChangedFile(named: (path as NSString).lastPathComponent) ?? false
        }
        session.onSaved = { [weak self] _ in
            // Clean editor tabs of the file pick up the new text; git sees the change.
            self?.host?.gitStatus.onWorkingTreeChanged?()
            self?.host?.gitStatus.refresh()
        }
        session.onRequestChanged = { [weak self, weak session] in
            guard let self, let session, let documentID else { return }
            self.workbench.allDocuments().first { $0.id == documentID }?.displayName = session.request.title
            self.host?.refreshTabPresentation()
        }
        return session
    }

    /// The live text of an open editor holding unsaved changes to `path`, else nil (the disk is current).
    private func unsavedEditorText(atPath path: String) -> String? {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard workbench.allDocuments().contains(where: {
            $0.contentKind == .text && $0.isDirty && $0.url?.standardizedFileURL.path == standardized
        }) else { return nil }
        return host?.openBufferText(for: URL(fileURLWithPath: standardized))
    }

    func closeDiffSession(_ documentID: UUID, in pane: EditorPane) {
        if let merge = sessions.removeMerge(for: documentID) {
            host?.detachMergeViewer(merge, in: pane.id)
            merge.cancel()
            return
        }
        guard let session = sessions.removeSession(for: documentID) else { return }
        host?.detachDiffViewer(session, in: pane.id)
        session.save()
        session.cancel()
    }

    func closeAllDiffSessions() {
        let removed = sessions.removeAll()
        for merge in removed.merges { merge.cancel() }
        for session in removed.diffs {
            session.save()
            session.cancel()
        }
    }

    /// Jump to Source: the file at a 0-based line.
    func openDiffSource(path: String, line: Int) {
        let url = URL(fileURLWithPath: path)
        let text = host?.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let lines = IDEDiffText(text)
        let location = lines.lines[min(max(line, 0), lines.lineCount - 1)].location
        Task { [weak self] in await self?.host?.openDiffTarget(url, selecting: NSRange(location: location, length: 0)) }
    }
}
