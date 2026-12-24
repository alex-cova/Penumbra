import AppKit
import Penumbra

/// Open text buffers and their files on disk: the reload primitive every reload goes through, the
/// banner's actions, and the check before a save writes over a newer file. Changes arrive from the
/// window's one watcher (`IDEProjectWatcher`) through ``IDEOpenDocumentDiskSync``.
extension IDEWorkspace {
    /// What the save-conflict alert answered.
    enum SaveConflictChoice {
        case cancel
        case overwrite
        case compare
    }

    func configureDiskSync() {
        diskSync.policy = { [weak self] in self?.preferences.externalChangePolicy ?? .always }
        diskSync.isDirty = { [weak self] path in self?.openTextDocument(atPath: path)?.isDirty }
        diskSync.reload = { [weak self] path in
            guard let self, let document = self.openTextDocument(atPath: path) else { return }
            do {
                try await self.reloadDocumentFromDisk(document, discardingEdits: false)
            } catch {
                // Unreadable now, or no longer text: the tab is behind its file, so it says so.
                guard FileManager.default.fileExists(atPath: path) else {
                    return
                }
                self.diskSync.noteConflict(path: path)
            }
        }
        diskSync.notify = { [weak self] path, deleted in
            let name = (path as NSString).lastPathComponent
            self?.notifications.post(
                deleted ? "\(name) was deleted on disk" : "\(name) changed on disk",
                detail: deleted
                    ? "The tab keeps its text. Saving recreates the file."
                    : "Umbra did not reload it (Settings ▸ Editor ▸ External Changes). Right-click its tab and choose Reload from Disk to see the new text.",
                category: .general,
                severity: .warning,
                action: .openFile(path)
            )
        }
    }

    /// The open text document for a standardized path.
    func openTextDocument(atPath path: String) -> WorkbenchDocument? {
        workbench.allDocuments().first {
            $0.contentKind == .text && $0.url?.standardizedFileURL.path == path
        }
    }

    /// Tells the watcher and the sync which files are open. Called whenever the tabs change.
    func syncOpenFileRegistrations(openPaths: Set<String>) {
        projectWatcher.setOpenFiles(openPaths)
        let textPaths = Set(workbench.allDocuments().compactMap { document -> String? in
            guard document.contentKind == .text else { return nil }
            return document.url?.standardizedFileURL.path
        })
        diskSync.setOpenFiles(textPaths)
    }

    /// Replaces a text document's buffer with its file, in every pane showing it, keeping each
    /// pane's caret and scroll position. Every reload goes through here: an external change, git,
    /// Reload from Disk and Reopen with Encoding. Returns whether the buffer was replaced.
    ///
    /// `discardingEdits: false` is for a reload nobody asked for. The file takes a moment to read, and
    /// what was typed meanwhile must not go with the old buffer: the banner asks instead. A file that
    /// is no longer text throws and leaves the buffer alone, since an emptied tab saved over it
    /// would destroy it.
    @discardableResult
    func reloadDocumentFromDisk(
        _ document: WorkbenchDocument,
        encoding: TextFileEncoding? = nil,
        discardingEdits: Bool = true
    ) async throws -> Bool {
        guard document.contentKind == .text, let url = document.url else {
            return false
        }
        func showing() -> [EditorPane] { workbench.panes.filter { $0.selectedDocument === document } }
        // A file-backed buffer's state is consumed by the pane that applies it, so each showing
        // pane gets its own load. Everything is read before anything is replaced: nothing can be
        // typed between the check below and the last pane's new buffer.
        var copies: [WorkbenchDocument] = []
        while copies.count < max(1, showing().count) {
            let loaded = try await loadDocument(from: url, encoding: encoding, preferring: document.encoding)
            guard loaded.contentKind == .text else { throw DocumentLoadError.invalidEncoding }
            copies.append(loaded)
        }
        guard isOpen(document), document.url == url else {
            return false
        }
        if !discardingEdits, document.isDirty {
            let path = url.standardizedFileURL.path
            if await diskSync.diskChangedSinceLoad(path: path) { diskSync.noteConflict(path: path) }
            return false
        }
        document.contentGeneration &+= 1
        let panes = showing()
        for (index, loaded) in copies.enumerated() {
            installReloaded(loaded, onto: document)
            guard index < panes.count else { break }
            showDocument(in: panes[index], host: host(for: panes[index].id))
        }
        if workbench.activePane.selectedDocument === document { statusEncoding = document.encoding }
        diskSync.noteReloaded(path: url.standardizedFileURL.path)
        refreshPresentation()
        return true
    }

    private func isOpen(_ document: WorkbenchDocument) -> Bool {
        workbench.panes.contains { $0.documents.contains { $0 === document } }
    }

    // MARK: Banner

    func externalChangeState(of document: WorkbenchDocument?) -> IDEExternalChangeState {
        guard let document, document.contentKind == .text else { return .none }
        return diskSync.state(for: document.url?.standardizedFileURL.path)
    }

    /// Reload: the disk wins, unsaved edits are dropped (the user chose it on the banner).
    func reloadFromBanner(_ document: WorkbenchDocument) {
        Task {
            do {
                try await reloadDocumentFromDisk(document)
                // The banner that had the keyboard is gone.
                if workbench.activePane.selectedDocument === document { focusActiveEditor() }
            } catch {
                presentError(error)
            }
        }
    }

    func keepMineFromBanner(_ document: WorkbenchDocument) {
        guard let path = document.url?.standardizedFileURL.path else { return }
        diskSync.keepMine(path: path)
    }

    /// Keep Editing a deleted file: the buffer becomes unsaved, so a save recreates the file.
    func keepEditingDeleted(_ document: WorkbenchDocument) {
        guard let path = document.url?.standardizedFileURL.path else { return }
        document.isDirty = true
        diskSync.dismissDeleted(path: path)
        refreshPresentation()
    }

    func closeDeleted(_ document: WorkbenchDocument) {
        for pane in workbench.panes where pane.documents.contains(where: { $0 === document }) {
            closeTab(document.id, in: pane.id)
        }
    }

    /// Marks every restored text tab whose file is already gone with the deleted-on-disk banner.
    /// Session restore recreates tabs without watcher events, and a missing file baselines as
    /// missing, so the sync's judge never fires for them. Runs after `refreshPresentation()` has
    /// registered the open paths. Clean and dirty tabs both qualify: a dirty file-backed tab's
    /// unsaved edits never reached the session snapshot, so its buffer is as empty as a clean one.
    func markRestoredMissingFiles() {
        for document in workbench.allDocuments() {
            guard document.contentKind == .text,
                  let path = document.url?.standardizedFileURL.path,
                  !FileManager.default.fileExists(atPath: path)
            else { continue }
            diskSync.noteRestoredMissing(path: path)
        }
    }

    /// The file on disk on the left, the buffer (with its unsaved edits) on the right.
    func compareWithDisk(_ document: WorkbenchDocument) {
        guard let url = document.url else { return }
        let path = url.standardizedFileURL.path
        let encoding = document.encoding
        Task {
            let disk = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return encoding.decode(data) ?? String(decoding: data, as: UTF8.self)
            }.value
            diffs.openDiff(IDEDiffRequest(
                left: IDEDiffSide(source: .text(disk ?? ""), title: "On Disk"),
                right: IDEDiffSide(source: .workingTree(path: path), title: "Yours"),
                filePath: path,
                title: "\(document.displayName) (Disk ↔ Yours)"
            ))
        }
    }

    // MARK: Save conflict

    enum OverwriteCheck {
        /// Go ahead, over what the disk held when this was answered (``IDESaveCommitCheck``).
        case allowed(IDESaveCommitCheck?)
        case refused
    }

    /// Whether a save of `document` to its own file may go ahead. When the file changed on disk
    /// since the buffer was loaded, asks: Overwrite, Cancel or Compare. `interactive: false` (the
    /// agent's saves) never asks: it refuses and raises the banner instead.
    func overwriteCheck(_ document: WorkbenchDocument, interactive: Bool) async -> OverwriteCheck {
        guard document.contentKind == .text, let url = document.url else {
            return .allowed(nil)
        }
        let path = url.standardizedFileURL.path
        let (changed, disk) = await diskSync.saveCheck(path: path)
        guard changed else {
            return .allowed(IDESaveCommitCheck(expected: disk))
        }
        guard interactive else {
            diskSync.noteConflict(path: path)
            return .refused
        }
        switch saveConflictResolver(document) {
        case .overwrite:
            return .allowed(IDESaveCommitCheck(expected: disk))
        case .cancel:
            return .refused
        case .compare:
            compareWithDisk(document)
            return .refused
        }
    }

    /// The diff viewer's version of the question: it already shows the file, so no Compare.
    static func askToOverwriteChangedFile(named name: String) -> Bool {
        var alert = IDEAlert.confirm(
            "\(name) changed on disk since the diff loaded it.",
            detail: "Saving replaces the version on disk with the text in the diff.",
            confirm: "Overwrite", isDestructive: true)
        return alert.confirms()
    }

    static func askAboutSaveConflict(_ document: WorkbenchDocument) -> SaveConflictChoice {
        // Cancel first, so it is the default answer to Return.
        var alert = IDEAlert.choice(
            "\(document.displayName) changed on disk since you opened it.",
            detail: "Saving replaces the version on disk with yours. Compare to see what changed.",
            buttons: [.init(title: "Cancel"), .init(title: "Overwrite", isDestructive: true), .init(title: "Compare")])
        switch alert.runModal() {
        case 1: return .overwrite
        case 2: return .compare
        default: return .cancel
        }
    }
}
