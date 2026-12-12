import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// The Explorer's file operations (create, rename, duplicate, trash) and revealing files and packages in it.
extension IDEWorkspace {

    /// Reveals a folder or file in the left Explorer, expanding ancestors as needed.
    func revealInExplorer(_ url: URL) {
        guard project.rootURL != nil else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        sidebar.showExplorer()
        revealForExplorer(url: url, centered: false)
    }

    /// `revealAndSelect` with the Explorer's current flattening (the same source roots the
    /// sidebar flattens with), so an opened file expands the rows the tree actually shows:
    /// with Flatten Packages, sibling packages stay closed.
    private func revealForExplorer(url: URL, centered: Bool) {
        project.revealAndSelect(
            url: url, centered: centered,
            flattenPackages: preferences.flattenJavaPackages,
            sourceRootPaths: gradle.sourceRootPaths
        )
    }

    /// `reveal` with the Explorer's current flattening (see `revealForExplorer`).
    private func expandForExplorer(url: URL) {
        project.reveal(
            url: url,
            flattenPackages: preferences.flattenJavaPackages,
            sourceRootPaths: gradle.sourceRootPaths
        )
    }

    var fileOperations: IDEFileOperations? {
        project.rootURL.map(IDEFileOperations.init(rootURL:))
    }

    /// Where Explorer create commands should land: the selected folder, the parent of a selected
    /// file, or the project root when nothing is selected.
    func explorerCreationDirectory() -> URL? {
        guard let rootURL = project.rootURL else {
            return nil
        }
        if let selected = project.selectedPath, let node = project.node(at: selected) {
            return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
        }
        return rootURL
    }

    /// Creates a new file in the Explorer and starts inline rename. Shows the sidebar when hidden.
    func createExplorerFile(in directory: URL? = nil) {
        guard let directory = directory ?? explorerCreationDirectory() else {
            return
        }
        sidebar.showExplorer()
        createExplorerItem(in: directory, isDirectory: false)
    }

    /// Creates a new folder in the Explorer and starts inline rename. Shows the sidebar when hidden.
    func createExplorerFolder(in directory: URL? = nil) {
        guard let directory = directory ?? explorerCreationDirectory() else {
            return
        }
        sidebar.showExplorer()
        createExplorerItem(in: directory, isDirectory: true)
    }

    /// Creates an empty file or folder named `untitled…` in `directory` and opens the inline rename
    /// field on its row. Cancelling that rename removes the placeholder again.
    func createExplorerItem(in directory: URL, isDirectory: Bool) {
        guard let operations = fileOperations else {
            return
        }
        cancelExplorerRename()
        do {
            let name = operations.uniqueName(base: isDirectory ? "untitled folder" : "untitled", in: directory)
            let url = isDirectory
                ? try operations.createDirectory(in: directory, name: name)
                : try operations.createFile(in: directory, name: name)
            expandForExplorer(url: directory)
            Task {
                await project.refresh(directories: [directory.path])
                project.pendingCreationPath = url.path
                project.renamingPath = url.path
                revealForExplorer(url: url, centered: false)
                gitStatus.refresh()
            }
        } catch {
            presentError(error)
        }
    }

    func beginExplorerRename(_ url: URL) {
        guard let root = project.rootURL, url.standardizedFileURL.path != root.standardizedFileURL.path else {
            return
        }
        cancelExplorerRename()
        project.selectedPath = url.path
        project.renamingPath = url.path
    }

    /// Applies the inline rename. For a fresh placeholder this names it (and opens files); an
    /// empty or unchanged name on a placeholder keeps its default name only when non-empty.
    func commitExplorerRename(of url: URL, to newName: String) {
        guard let operations = fileOperations else {
            return
        }
        let isPlaceholder = project.pendingCreationPath == url.path
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        project.renamingPath = nil
        project.pendingCreationPath = nil
        if trimmed.isEmpty {
            if isPlaceholder { discardPlaceholder(url) }
            return
        }
        var result = url
        if trimmed != url.lastPathComponent {
            do {
                result = try operations.rename(url, to: trimmed)
            } catch {
                presentError(error)
                if isPlaceholder { discardPlaceholder(url) }
                return
            }
            finishFileRename(from: url, to: result)
        }
        let parent = url.deletingLastPathComponent().path
        Task {
            await project.refresh(directories: [parent])
            revealForExplorer(url: result, centered: false)
            gitStatus.refresh()
            refreshPresentation()
            if isPlaceholder {
                let isDirectory = (try? result.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                if !isDirectory { await openDocument(from: result) }
            }
        }
    }

    /// Bookkeeping after a file moved on disk: open tabs, the tree's expansion state, recents.
    func finishFileRename(from url: URL, to result: URL) {
        retargetOpenDocuments(from: url, to: result)
        project.didMove(from: url.path, to: result.path)
        if let root = project.rootURL {
            let before = excludedFolderStore.folders(project: root)
            excludedFolderStore.didMove(from: url, to: result, project: root)
            if excludedFolderStore.folders(project: root) != before {
                refreshExcludedFolders(in: root)
            }
        }
        recentFiles = recentFiles.map { retargeted($0, from: url, to: result) }
        recentlyEditedFiles = recentlyEditedFiles.map { retargeted($0, from: url, to: result) }
    }

    func cancelExplorerRename() {
        guard let path = project.renamingPath else {
            return
        }
        let placeholder = project.pendingCreationPath == path
        project.renamingPath = nil
        project.pendingCreationPath = nil
        if placeholder { discardPlaceholder(URL(fileURLWithPath: path)) }
    }

    func duplicateExplorerItem(_ url: URL) {
        guard let operations = fileOperations else {
            return
        }
        do {
            let copy = try operations.duplicate(url)
            Task {
                await project.refresh(directories: [url.deletingLastPathComponent().path])
                revealForExplorer(url: copy, centered: false)
                gitStatus.refresh()
            }
        } catch {
            presentError(error)
        }
    }

    /// Always asks first. Open editors on the item (or inside a trashed folder) are closed.
    func trashExplorerItem(_ url: URL) {
        guard let operations = fileOperations else {
            return
        }
        let affected = openDocuments(at: url)
        var details = "You can restore it from the Trash in Finder."
        let dirty = affected.filter { $0.document.isDirty }.count
        if dirty > 0 {
            details += " \(dirty) open editor\(dirty == 1 ? " has" : "s have") unsaved changes that will be lost."
        }
        var alert = IDEAlert.confirm(
            "Move “\(url.lastPathComponent)” to the Trash?", detail: details, confirm: "Move to Trash")
        guard alertPresenter.confirms(&alert) else {
            return
        }
        do {
            try operations.trash(url)
        } catch {
            presentError(error)
            return
        }
        for (pane, document) in affected { closeDocument(document.id, in: pane) }
        if project.selectedPath == url.path { project.selectedPath = nil }
        project.removeExpanded(under: url.path)
        Task {
            await project.refresh(directories: [url.deletingLastPathComponent().path])
            gitStatus.refresh()
        }
    }

    private func discardPlaceholder(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        Task {
            await project.refresh(directories: [url.deletingLastPathComponent().path])
            gitStatus.refresh()
        }
    }

    func openDocuments(at url: URL) -> [(pane: EditorPane, document: WorkbenchDocument)] {
        let path = url.standardizedFileURL.path
        return workbench.panes.flatMap { pane in
            pane.documents.compactMap { document -> (EditorPane, WorkbenchDocument)? in
                guard let documentPath = document.url?.standardizedFileURL.path else {
                    return nil
                }
                return documentPath == path || documentPath.hasPrefix(path + "/") ? (pane, document) : nil
            }
        }
    }

    private func retargeted(_ url: URL, from old: URL, to new: URL) -> URL {
        let path = url.standardizedFileURL.path
        let oldPath = old.standardizedFileURL.path
        if path == oldPath {
            return new
        }
        if path.hasPrefix(oldPath + "/") {
            return URL(fileURLWithPath: new.standardizedFileURL.path + path.dropFirst(oldPath.count))
        }
        return url
    }

    /// Points open tabs at the renamed file (or at files inside a renamed folder). Buffers,
    /// including unsaved edits, are kept.
    private func retargetOpenDocuments(from old: URL, to new: URL) {
        for (_, document) in openDocuments(at: old) {
            guard let current = document.url else { continue }
            let updated = retargeted(current, from: old, to: new)
            document.url = updated
            if current.standardizedFileURL.path == old.standardizedFileURL.path {
                document.displayName = updated.lastPathComponent
            }
        }
        refreshPresentation()
        for pane in workbench.panes {
            Task { await workspaceBridge.syncPane(pane) }
        }
    }

    /// Explorer's "Reveal Active File": shows the sidebar, expands to the active tab's file, and
    /// scrolls it to the center.
    func revealActiveFileInExplorer() {
        guard let url = workbench.activePane.selectedDocument?.url else {
            return
        }
        guard project.rootURL != nil else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        sidebar.showExplorer()
        revealForExplorer(url: url, centered: true)
        sidebar.requestSidebarFocus()
    }

    func autoRevealActiveDocumentIfNeeded() {
        let document = workbench.activePane.selectedDocument
        guard document?.id != lastAutoRevealedDocumentID else {
            return
        }
        lastAutoRevealedDocumentID = document?.id
        guard IDEPreferences.shared.explorerAutoReveal, project.renamingPath == nil,
              let document, let url = document.url, project.rootURL != nil else { return }
        // Reselecting an already-open tab must not reopen its collapsed package unless asked.
        guard project.shouldAutoReveal(
            documentID: document.id, revealReselected: preferences.explorerRevealReselectedFiles
        ) else { return }
        revealForExplorer(url: url, centered: false)
    }

    /// Go to Package lands here: the Explorer selects the directory, including a flattened package row.
    func revealPackage(_ url: URL) {
        sidebar.showExplorer()
        revealForExplorer(url: url, centered: true)
    }

    func revealInSidebar(_ url: URL) {
        if project.rootURL != nil {
            sidebar.showExplorer()
            expandForExplorer(url: url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func jumpToSymbol(_ range: EditorIntelligence.TextRange) {
        jumpToSymbol(TextEditApplicator.nsRange(for: range, in: host(for: workbench.activePaneID).textView))
    }

    func jumpToSymbol(_ nsRange: NSRange) {
        let textView = host(for: workbench.activePaneID).textView
        textView.recordNavigationCheckpoint()
        textView.selectedRanges = [nsRange]
        textView.scrollRangeToCenter(nsRange)
        _ = textView.focusTextInput()
    }
}
