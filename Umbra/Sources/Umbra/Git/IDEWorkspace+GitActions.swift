import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import GitIntelligence

/// The window's git actions: blame, changed lines, history, revert, pull, push and fetch, and reloading
/// editors after git changed the files.
extension IDEWorkspace {

    /// Shows the Changes tab of the left sidebar (branch, commit and the changed files).
    func showSourceControl() {
        sidebar.showSidebarTab(.changes)
    }

    /// The file behind the active editor, when it is inside the open git repository.
    func activeFileInRepository() -> URL? {
        guard gitStatus.isRepository, let root = gitStatus.repositoryRootPath,
              let url = workbench.activePane.selectedDocument?.url?.standardizedFileURL,
              url.path.hasPrefix(root + "/") else { return nil }
        return url
    }

    func showGitNotice(_ title: String, _ detail: String) {
        var alert = IDEAlert.notice(title, detail: detail)
        _ = alertPresenter.runModal(&alert)
    }

    /// Lists the commits that touched the active file, in the bottom panel's History tab.
    func showFileHistory() {
        guard let url = activeFileInRepository() else {
            showGitNotice("No File History", "The active file is not in a Git repository.")
            return
        }
        gitStatus.showFileHistory(path: url.path)
        bottomTabs.showAndFocus(.sourceControl)
    }

    /// Whether the active file shows the blame column (drives the menu title).
    var isBlameShownForActiveFile: Bool {
        blame.isEnabled(for: workbench.activePane.selectedDocument?.url)
    }

    /// Shows or hides the blame column for the active file (Git ▸ Annotate with Git Blame).
    func toggleGitBlame() {
        // A revision snapshot lives in the cache, outside the repository folder, but blames fine.
        if let snapshot = workbench.activePane.selectedDocument?.url, IDEGitRevisionFiles.isSnapshot(snapshot) {
            blame.toggle(for: snapshot)
            refreshBlame(in: workbench.activePane, force: true)
            return
        }
        guard let url = activeFileInRepository() else {
            showGitNotice("No Git Blame", "The active file is not in a Git repository.")
            return
        }
        blame.toggle(for: url)
        refreshBlame(in: workbench.activePane, force: true)
    }

    /// Whether the change stripe is on (Git ▸ Hide Changed Lines). On unless the user turned it off.
    var showsChangedLines: Bool { changeMarkers.isEnabled }

    /// Shows or hides the change stripe in every editor (Git ▸ Highlight Changed Lines).
    func toggleChangedLines() {
        changeMarkers.toggle()
        refreshChangedLinesInOpenEditors(force: true, delay: .zero)
    }

    /// Re-diffs the editors that are showing, or hides the stripe when the feature or the file is out.
    func refreshChangedLinesInOpenEditors(force: Bool, delay: Duration) {
        for pane in workbench.panes {
            guard let host = editorHosts.peek(pane.id) else { continue }
            guard pane.selectedDocument?.contentKind == .text else {
                changeMarkers.hide(on: host.textView)
                continue
            }
            changeMarkers.refresh(
                textView: host.textView,
                url: pane.selectedDocument?.url,
                git: gitStatus,
                force: force,
                delay: delay
            )
        }
    }

    /// Re-blames the editor of `pane` after a save, or hides the column after a toggle off.
    func refreshBlame(in pane: EditorPane, force: Bool = false) {
        guard pane.selectedDocument?.contentKind == .text else {
            return
        }
        let url = pane.selectedDocument?.url
        blame.refresh(textView: host(for: pane.id).textView, url: url, git: gitStatus, force: force) { [weak self] in
            self?.showGitNotice(
                "No Git Blame",
                "\(url?.lastPathComponent ?? "This file") has no committed history yet, so there is nothing to annotate."
            )
        }
    }

    /// The repository changed (a commit, a pull, another tool): refresh the columns that are showing.
    func refreshBlameInOpenEditors() {
        guard !blame.enabledPaths.isEmpty else {
            return
        }
        for pane in workbench.panes where blame.isEnabled(for: pane.selectedDocument?.url) {
            refreshBlame(in: pane)
        }
    }

    /// Puts the active file back to its last commit (⌥⌘Z in the IntelliJ keymap), after asking.
    /// Staged and unstaged changes and unsaved edits are all discarded; nothing can bring them back.
    func revertActiveFile() {
        guard let url = activeFileInRepository() else {
            showGitNotice("Nothing to Discard", "The active file is not in a Git repository.")
            return
        }
        let name = url.lastPathComponent
        let isDirty = workbench.activePane.selectedDocument?.isDirty == true
        let status = gitStatus.status(for: url, isDirectory: false)
        if status == nil, !isDirty {
            showGitNotice("Nothing to Discard", "\(name) has no changes since the last commit.")
            return
        }
        if status == .untracked {
            showGitNotice("Nothing to Discard", "\(name) is not under version control yet, so there is no earlier version to go back to.")
            return
        }
        let prompt = IDEGitDiscardPrompt.activeFile(name: name)
        var alert = IDEAlert.confirm(prompt.title, detail: prompt.detail, confirm: prompt.confirm, isDestructive: true)
        guard alertPresenter.confirms(&alert) else {
            return
        }
        gitStatus.revert(
            path: url.path,
            then: { [weak self] in self?.reloadOpenEditorsAfterGitChange(discardingEditsIn: [url.path]) },
            onFailure: { [weak self] message in self?.showGitNotice("Could Not Discard", message) }
        )
    }

    /// Reverts several changed files (the Source Control panel's selection or "Revert All…") after
    /// one confirmation that names them. Files with no committed version are listed as skipped and
    /// left alone; unsaved edits in open editors are discarded with the rest.
    /// - Parameter paths: absolute paths of rows in `gitStatus.changes`.
    func revertChanges(_ paths: [String]) {
        let byPath = Dictionary(gitStatus.changes.map { ($0.path, $0) }) { first, _ in first }
        var seen = Set<String>()
        var revertable: [IDEGitChange] = []
        var skipped: [IDEGitChange] = []
        for path in paths where seen.insert(path).inserted {
            guard let change = byPath[path] else { continue }
            if change.unstaged == .untracked || change.staged == .added {
                skipped.append(change)
            } else {
                revertable.append(change)
            }
        }
        guard !revertable.isEmpty else {
            let notice = IDEGitDiscardPrompt.nothingToDiscard(skipped: !skipped.isEmpty)
            showGitNotice(notice.title, notice.detail)
            return
        }
        let revertablePaths = Set(revertable.map(\.path))
        var seenDocuments = Set<ObjectIdentifier>()
        let unsaved = workbench.panes.flatMap(\.documents).filter { document in
            guard document.isDirty, let path = document.url?.standardizedFileURL.path, revertablePaths.contains(path) else {
                return false
            }
            return seenDocuments.insert(ObjectIdentifier(document)).inserted
        }.count
        let prompt = IDEGitDiscardPrompt.changes(
            revertable: revertable.map(\.relativePath),
            skipped: skipped.map(\.relativePath),
            unsavedEditors: unsaved,
            keptAsUntracked: revertable.filter { $0.indexCode == "R" || $0.indexCode == "C" }.map(\.relativePath)
        )
        var alert = IDEAlert.confirm(prompt.title, detail: prompt.detail, confirm: prompt.confirm, isDestructive: true)
        guard alertPresenter.confirms(&alert) else {
            return
        }
        gitStatus.revert(
            paths: revertable.map(\.path),
            then: { [weak self] reverted in self?.reloadOpenEditorsAfterGitChange(discardingEditsIn: reverted) },
            onFailure: { [weak self] message in self?.showGitNotice("Could Not Discard", message) }
        )
    }

    /// Update Project (⌘T in the IntelliJ keymap): fetches and merges or rebases the current branch
    /// from its upstream, after asking how unless the user chose not to be asked. The outcome shows
    /// in the sidebar's Changes tab.
    func pullProject() {
        guard gitStatus.isRepository else {
            return
        }
        gitStatus.requestUpdate()
        showSourceControl()
    }

    /// Opens the push dialog for the current branch (⇧⌘K in the IntelliJ keymap).
    func pushProject() {
        guard gitStatus.isRepository else {
            return
        }
        gitStatus.requestPush()
    }

    /// Fetches every remote (Git ▸ Fetch). Progress and the outcome show in the Changes tab.
    func fetchProject() {
        guard gitStatus.isRepository else {
            return
        }
        gitStatus.fetch()
        showSourceControl()
    }

    /// Switch and pull rewrite files on disk. An unsaved editor in the repository would be saved
    /// over that result, or reloaded out from under the user, so those actions wait for a save.
    func hasUnsavedEditorsInRepository() -> Bool {
        !unsavedEditorsInRepository().isEmpty
    }

    private func unsavedEditorsInRepository() -> [WorkbenchDocument] {
        guard let root = gitStatus.repositoryRootPath else {
            return []
        }
        return workbench.allDocuments().filter { document in
            guard document.isDirty,
                  document.contentKind == .text || document.contentKind == .binary,
                  let path = document.url?.standardizedFileURL.path else { return false }
            return path == root || path.hasPrefix(root + "/")
        }
    }

    /// Writes the unsaved editors of the repository before a git operation reads or rewrites the
    /// working tree. Returns the names that could not be saved.
    func saveUnsavedEditorsInRepository() async -> [String] {
        var failed: [String] = []
        for document in unsavedEditorsInRepository() {
            switch await saveDocument(document, reason: .beforeGit) {
            case .saved, .clean:
                break
            case .skippedUntitled, .conflict, .failed:
                failed.append(document.displayName)
            }
        }
        return failed
    }

    /// Reloads clean text tabs from disk after a branch switch or fast-forward pull, and closes
    /// tabs whose files the new tree removed. Dirty buffers are left untouched.
    /// - Parameter discardingEditsIn: paths whose unsaved edits were thrown away on purpose (a
    ///   revert), so those tabs reload too instead of being left as dirty buffers.
    func reloadOpenEditorsAfterGitChange(discardingEditsIn forced: Set<String> = []) {
    // swiftlint:disable:previous cyclomatic_complexity
        guard let root = gitStatus.repositoryRootPath else {
            return
        }
        let open = workbench.panes.flatMap { pane in
            pane.documents.compactMap { document -> (EditorPane, WorkbenchDocument)? in
                guard let path = document.url?.standardizedFileURL.path else {
                    return nil
                }
                guard path == root || path.hasPrefix(root + "/") else {
                    return nil
                }
                return (pane, document)
            }
        }
        var seen = Set<ObjectIdentifier>()
        let documents = open.compactMap { pair -> WorkbenchDocument? in
            seen.insert(ObjectIdentifier(pair.1)).inserted ? pair.1 : nil
        }
        Task {
            var missing: [(EditorPane, WorkbenchDocument)] = []
            for document in documents {
                guard let url = document.url else { continue }
                guard workbench.panes.contains(where: { $0.documents.contains { $0 === document } }) else { continue }
                if !FileManager.default.fileExists(atPath: url.path) {
                    missing.append(contentsOf: open.filter { $0.1 === document })
                    continue
                }
                let discarded = forced.contains(url.standardizedFileURL.path)
                if document.contentKind == .binary {
                    guard !document.isDirty || discarded else { continue }
                    if let session = hexSessionStore.session(for: document.id), (try? session.refreshCleanKeepingViewport()) != nil {
                        session.publish(to: document)
                    } else {
                        await reloadHexFromDisk(document)
                    }
                    continue
                }
                guard document.contentKind == .text, !document.isDirty || discarded else { continue }
                _ = try? await reloadDocumentFromDisk(document, discardingEdits: discarded)
            }
            for (pane, document) in missing {
                guard workbench.panes.contains(where: { $0.id == pane.id }),
                      pane.documents.contains(where: { $0.id == document.id }) else { continue }
                closeDocument(document.id, in: pane)
            }
            refreshPresentation()
        }
    }

    func installReloaded(_ loaded: WorkbenchDocument, onto document: WorkbenchDocument) {
        document.pendingState = loaded.pendingState
        document.isFileBacked = loaded.isFileBacked
        document.rangeReader = loaded.rangeReader
        document.text = loaded.text
        document.encoding = loaded.encoding
        document.isContentUnavailable = false
        // A reload can cross a size tier either way (the file grew, or Enable Anyway).
        if loaded.largeFileNotice != document.largeFileNotice {
            document.largeFileNotice = loaded.largeFileNotice
            document.language = loaded.language
        }
        document.isDirty = false
    }

    func toggleSourceControl() {
        sidebar.toggleSidebarTab(.changes)
    }
}
