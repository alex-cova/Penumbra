import AppKit
import JavaIntelligence
import Penumbra

/// Why a document is being saved. The reason decides what the save may do: only a user's own
/// save may ask a question, and a save made on the way out must be quick and leave the text alone.
enum IDESaveReason: Equatable {
    /// ⌘S (or Save from a menu): the user asked for this one document.
    case explicit
    /// Save All.
    case saveAll
    /// The agent's command runner saving a buffer it just edited around.
    case agent
    /// Typing paused for the idle time (Settings ▸ Saving).
    case autosaveIdle
    /// Umbra stopped being the active app, or the terminal took focus.
    case autosaveFocusLoss
    /// Ahead of a run, build, test or debug launch, so the program sees what is on screen.
    case beforeRun
    /// Ahead of a git operation that reads or rewrites the working tree.
    case beforeGit
    /// A tab is closing.
    case closingTab
    /// A window or folder is closing.
    case closingWindow
    /// The app is quitting.
    case quitting

    /// May ask a question: the overwrite conflict prompt.
    var isInteractive: Bool {
        switch self {
        case .explicit, .saveAll: true
        case .agent, .autosaveIdle, .autosaveFocusLoss, .beforeRun, .beforeGit, .closingTab, .closingWindow, .quitting: false
        }
    }

    /// May show a save panel for an untitled buffer. Save All lists them instead of opening a
    /// panel per buffer.
    var showsSavePanel: Bool { self == .explicit }

    /// Runs the actions on save (optimize imports, …). The agent's own edits are left as written,
    /// and a save on the way out must be quick and leave the text alone.
    var runsSaveActions: Bool {
        switch self {
        case .explicit, .saveAll, .autosaveIdle, .autosaveFocusLoss, .beforeRun, .beforeGit, .closingTab: true
        case .agent, .closingWindow, .quitting: false
        }
    }

    /// A save the user asked for by name, as opposed to one made on their behalf.
    var isUserSave: Bool { self == .explicit || self == .saveAll }
}

enum IDESaveOutcome: Equatable {
    case saved
    /// There was nothing to write.
    case clean
    /// An untitled buffer, which only an explicit save can name.
    case skippedUntitled
    /// The file changed on disk and the save was not allowed to ask; the banner is up.
    case conflict
    case failed(String)
}

/// What a Save All did, by display name.
struct IDESaveAllReport: Equatable {
    var saved = 0
    var untitled: [String] = []
    var conflicts: [String] = []
    var failures: [String] = []
    /// Written, but edited again meanwhile, so still unsaved. Not a failure: the next save has it.
    var changedDuringSave: [String] = []

    /// Everything that is still unsaved.
    var remaining: [String] { untitled + conflicts + failures + changedDuringSave }
    var isComplete: Bool { remaining.isEmpty }
}

extension IDEWorkspace {
    /// The pane showing `document` in a loaded editor, active pane first. A document that only sits
    /// in a background tab has no live editor: its text is `pendingState`.
    func livePane(for document: WorkbenchDocument) -> (pane: EditorPane, host: IDEEditorPaneHost)? {
        let panes = workbench.panes
        let ordered = panes.filter { $0.id == workbench.activePaneID } + panes.filter { $0.id != workbench.activePaneID }
        for pane in ordered {
            if let host = editorHosts.peek(pane.id), host.loadedDocumentID == document.id {
                return (pane, host)
            }
        }
        return nil
    }

    /// Saves one document. Every save goes through here: ⌘S, Save All, the agent's buffers.
    ///
    /// A document in a background tab is written from its captured state, without the actions on
    /// save, which need a live editor.
    @discardableResult
    func saveDocument(
        _ document: WorkbenchDocument,
        reason: IDESaveReason,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async -> IDESaveOutcome {
        switch document.contentKind {
        case .diff:
            guard reason.isUserSave, let session = diffs.sessions.session(for: document.id), session.isRightDirty else { return .clean }
            session.save()
            return .saved
        case .binary:
            guard document.isDirty || reason == .explicit else { return .clean }
            return await saveHex(document, interactive: reason.isInteractive)
        case .multiBuffer:
            return await saveMultiBuffer(document, reason: reason)
        case .text:
            break
        case .image, .diagram, .profile, .heapDump:
            return .clean
        }
        // A decompiled class is Java text over a `.class` file: saving it would replace the bytecode.
        if let url = document.url, JavaClassFileDecompiler.isClassFile(url) { return .clean }
        // An explicit save writes a clean buffer too (it records history and runs the actions);
        // the others only have something to do for a buffer with changes.
        guard document.isDirty || reason == .explicit else { return .clean }

        var destination = document.url
        // `:e newfile` named a file that did not exist. If something has created it since, the
        // buffer has no claim to it: the panel asks before replacing it.
        var createsFile = false
        if destination == nil, let proposed = document.proposedURL, !FileManager.default.fileExists(atPath: proposed.path) {
            destination = proposed
            createsFile = true
        }
        if destination == nil {
            guard reason.showsSavePanel else { return .skippedUntitled }
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.directoryURL = document.proposedURL?.deletingLastPathComponent()
            panel.nameFieldStringValue = document.displayName
            guard panel.runModal() == .OK, let url = panel.url else { return .clean }
            destination = url
        }
        guard let destination else { return .clean }
        return await write(document, to: destination, reason: reason, createsFile: createsFile, progress: progress)
    }

    /// Writes `document` to `destination`: its own file, or a new one for Save As.
    ///
    /// A save to the document's own file replaces only what the conflict check saw. When the file is
    /// written, deleted or renamed after the check, nothing is written and the save starts over: it
    /// follows a rename, and asks (or raises the banner) about new contents.
    ///
    /// `createsFile` is for a name nobody was asked about, because there was no file there: one that
    /// has appeared since is not replaced. A name from the save panel is, as the panel asked.
    func write(
    // swiftlint:disable:previous cyclomatic_complexity function_body_length
        _ document: WorkbenchDocument,
        to destination: URL,
        reason: IDESaveReason,
        createsFile: Bool = false,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async -> IDESaveOutcome {
        var destination = destination
        let isOwnFile = destination == document.url
        // `document.save` rewrites the language from the file name; an unattended save must not
        // undo a syntax the user picked by hand.
        let languageBefore = document.languageIdentifier
        for _ in 0 ..< Self.maximumSaveAttempts {
            var commitCheck: IDESaveCommitCheck?
            if isOwnFile {
                // Renamed since the last look (in the Explorer, or by the agent).
                guard let url = document.url else {
                    return .clean
                }
                destination = url
                switch await overwriteCheck(document, interactive: reason.isInteractive) {
                case .refused:
                    return reason.isInteractive ? .clean : .conflict
                case .allowed(let check):
                    commitCheck = check
                }
            } else if createsFile {
                commitCheck = IDESaveCommitCheck(expected: nil)
            }
            let live = livePane(for: document)
            if reason.runsSaveActions, let live, document.contentKind == .text {
                await runActionsOnSave(for: document, at: destination, host: live.host)
            }
            do {
                do {
                    _ = try await document.save(
                        from: live?.host.textView, to: isOwnFile ? nil : destination,
                        beforeCommit: commitCheck?.check, progress: progress
                    )
                } catch DocumentWriteError.readOnlyFile where reason.isInteractive {
                    guard readOnlyOverwriteResolver(document) else {
                        return .clean
                    }
                    let options = DocumentWriteOptions(overwritesReadOnlyFile: true)
                    _ = try await document.save(
                        from: live?.host.textView, to: isOwnFile ? nil : destination, options: options,
                        beforeCommit: commitCheck?.check, progress: progress
                    )
                }
            } catch is IDEDiskChangedDuringSave {
                if isOwnFile { continue }
                // Something created the file `:e newfile` was to write: ask for a name.
                return await saveDocument(document, reason: reason, progress: progress)
            } catch {
                if reason.isInteractive { presentError(error) }
                return .failed(error.localizedDescription)
            }
            if isOwnFile, let url = document.url, url != destination {
                guard !document.isDirty else {
                    // Renamed while the bytes were landing: still unsaved under its new name.
                    refreshPresentation()
                    return .saved
                }
                destination = url
            }
            if !reason.isUserSave, isOwnFile, document.languageIdentifier != languageBefore {
                document.languageIdentifier = languageBefore
            }
            finishSave(
                of: document, at: destination, live: live,
                languageIsStable: !reason.isUserSave && isOwnFile, wrote: commitCheck?.written
            )
            if reason.isUserSave { scheduleBuildAfterSave() }
            return .saved
        }
        // Something keeps rewriting the file. The banner says so, and the text stays unsaved.
        if let path = document.url?.standardizedFileURL.path { diskSync.noteConflict(path: path) }
        return .conflict
    }

    /// How often a save starts over because the file changed while it was being made.
    static let maximumSaveAttempts = 3

    /// What follows every write: history, recents, git, blame, the language services.
    private func finishSave(
        of document: WorkbenchDocument,
        at url: URL,
        live: (pane: EditorPane, host: IDEEditorPaneHost)?,
        languageIsStable: Bool,
        wrote: DiskSnapshot?
    ) {
        localHistory.recordSaved(url)
        if let live {
            if !languageIsStable {
                applyLanguageInferredFromURL(url, document: document, in: live.pane)
            }
            refreshBlame(in: live.pane, force: true)
        }
        recents.recordFile(url)
        gitStatus.refresh()
        refreshPresentation()
        noteDocumentSaved(url, wrote: wrote)
    }

    /// Saves every document with unsaved changes, once each even when several panes show it.
    func saveAll(reason: IDESaveReason = .saveAll) async -> IDESaveAllReport {
        var report = IDESaveAllReport()
        for document in workbench.allDocuments() where document.isDirty {
            // The document may have been closed or saved while an earlier one was being written.
            guard document.isDirty else { continue }
            switch await saveDocument(document, reason: reason) {
            case .saved where document.isDirty:
                report.changedDuringSave.append(document.displayName)
            case .saved: report.saved += 1
            case .clean: break
            case .skippedUntitled: report.untitled.append(document.displayName)
            case .conflict: report.conflicts.append(document.displayName)
            case .failed: report.failures.append(document.displayName)
            }
        }
        return report
    }

    /// File ▸ Save All. Says what it could not save, since a silent partial save looks like success.
    ///
    /// `namingActive` is for a keymap that puts Save on ⌘S as Save All (IntelliJ's): the active
    /// buffer, when untitled, gets the save panel first, so ⌘S still names a new file.
    func saveAllDocuments(namingActive: Bool = false) async {
        if IDEGitSaveIntercept.shouldStage(
            changesListFocused: isChangesListFocused,
            command: .saveAll,
            preset: IDEPreferences.shared.keymapPreset
        ) {
            stageSelectedChanges()
            return
        }
        if namingActive, let document = workbench.activePane.selectedDocument, document.url == nil {
            await saveDocument(document, reason: .explicit)
        }
        let report = await saveAll(reason: .saveAll)
        guard !report.isComplete else { return }
        var lines: [String] = []
        if !report.untitled.isEmpty { lines.append("Not named yet: \(report.untitled.joined(separator: ", "))") }
        if !report.conflicts.isEmpty { lines.append("Changed on disk: \(report.conflicts.joined(separator: ", "))") }
        if !report.failures.isEmpty { lines.append("Could not be written: \(report.failures.joined(separator: ", "))") }
        if !report.changedDuringSave.isEmpty {
            lines.append("Edited during the save: \(report.changedDuringSave.joined(separator: ", "))")
        }
        let saved = report.saved == 0 ? "Nothing was saved" : "Saved \(report.saved) file\(report.saved == 1 ? "" : "s")"
        notifications.post(saved, detail: lines.joined(separator: "\n"), severity: .warning)
    }

    static func askToOverwriteReadOnlyFile(_ document: WorkbenchDocument) -> Bool {
        var alert = IDEAlert.confirm(
            "\(document.displayName) is read-only.",
            detail: "Saving replaces the file with your version and keeps it read-only.",
            confirm: "Overwrite", isDestructive: true)
        return alert.confirms()
    }

    // MARK: Autosave

    /// Whether a save made on its own may go ahead now: not while an input method holds
    /// uncommitted text, a snippet is being filled in, or a sheet or alert is in front.
    var canAutosaveNow: Bool {
        if let window {
            if window.attachedSheet != nil { return false }
            if NSApp.modalWindow != nil { return false }
        }
        for pane in workbench.panes {
            guard let host = editorHosts.peek(pane.id) else { continue }
            if host.textView.isComposingText || host.textView.hasActiveSnippetSession { return false }
        }
        return true
    }

    /// Saves every unsaved file for the idle and focus-loss triggers. It never asks: a file that
    /// changed on disk raises its banner, an untitled buffer waits for a name, and a write that
    /// fails is reported once until it succeeds.
    func autosaveAll(reason: IDESaveReason) async {
        guard hasUnsavedDocuments else { return }
        let report = await saveAll(reason: reason)
        let fresh = report.failures.filter { !autosaveReportedFailures.contains($0) }
        autosaveReportedFailures = Set(report.failures)
        guard !fresh.isEmpty else { return }
        notifications.post(
            "Couldn't save \(fresh.joined(separator: ", "))",
            detail: "Autosave could not write the file. Use Save to see why.",
            severity: .warning
        )
    }

    /// Umbra lost the focus, or the terminal took it.
    func autosaveBecauseFocusMoved() {
        guard preferences.saveOnFocusLoss, hasUnsavedDocuments else { return }
        Task { @MainActor [self] in
            await autosaveAll(reason: .autosaveFocusLoss)
        }
    }

    // MARK: Before something reads the files

    /// Whether any open buffer has unsaved changes.
    var hasUnsavedDocuments: Bool {
        workbench.allDocuments().contains(where: \.isDirty)
    }

    /// Saves every unsaved buffer ahead of a run, build, test or debug launch, so the program sees
    /// what is on screen. It never stops the launch: a file that cannot be written (changed on disk,
    /// read-only) is named in a notification and the launch goes on with what is on disk.
    func saveAllBeforeRun() async {
        guard hasUnsavedDocuments else { return }
        let report = await saveAll(reason: .beforeRun)
        let unsaved = report.conflicts + report.failures + report.changedDuringSave
        guard !unsaved.isEmpty else {
            return
        }
        notifications.post(
            "Ran without saving some files",
            detail: unsaved.joined(separator: ", "),
            severity: .warning
        )
    }

    /// Runs `action` once the unsaved buffers are on disk: at once when there is nothing to save,
    /// so a launch with no edits keeps its timing.
    func afterSavingUnsaved(_ action: @escaping @MainActor () -> Void) {
        guard hasUnsavedDocuments else {
            action()
            return
        }
        Task { @MainActor in
            await saveAllBeforeRun()
            action()
        }
    }

    // MARK: Unsaved markers

    /// Brings the Explorer's dots and the window's edited state in step with the open buffers.
    /// Runs when a document's dirty flag flips and on every presentation refresh, never per
    /// keystroke.
    func updateUnsavedMarkers() {
        let dirty = workbench.allDocuments().filter(\.isDirty)
        // A buffer saved, reverted or closed: its recovery copy goes at the next pass.
        recoveryJournal.noteEdit()
        let paths = Set(dirty.compactMap { $0.url?.standardizedFileURL.path })
        if paths != unsavedPaths { unsavedPaths = paths }
        let edited = !dirty.isEmpty && preferences.markModifiedTabs
        if let window, window.isDocumentEdited != edited { window.isDocumentEdited = edited }
    }

    // MARK: Reload

    /// File ▸ Reload from Disk: the active tab, asking first when it has unsaved edits.
    func reloadActiveFromDisk() {
        let pane = workbench.activePane
        guard let document = pane.selectedDocument else { return }
        reloadTabFromDisk(document.id, in: pane.id)
    }

    /// File ▸ Reload All from Disk: every open file that differs from what its buffer was loaded
    /// from. A clean tab reloads whatever the External Changes policy is; one with unsaved edits
    /// gets the banner instead, since reloading would drop them.
    func reloadAllFromDisk() async {
        var reloaded = 0
        for document in workbench.allDocuments() where document.contentKind == .text {
            guard let url = document.url else { continue }
            let path = url.standardizedFileURL.path
            // A deleted file is the banner's business (Close Tab · Keep Editing).
            guard FileManager.default.fileExists(atPath: path) else { continue }
            guard await diskSync.diskChangedSinceLoad(path: path, honoringKeepMine: document.isDirty) else { continue }
            if document.isDirty {
                diskSync.noteConflict(path: path)
            } else if (try? await reloadDocumentFromDisk(document, discardingEdits: false)) == true {
                reloaded += 1
            }
        }
        if reloaded > 0 {
            notifications.post("Reloaded \(reloaded) file\(reloaded == 1 ? "" : "s") from disk", severity: .info)
        }
    }

    /// Returns whether the document was written (false when there was nothing to save, the save
    /// panel was cancelled, or the write failed).
    @discardableResult
    public func saveActiveDocument() async -> Bool {
        if IDEGitSaveIntercept.shouldStage(
            changesListFocused: isChangesListFocused,
            command: .save,
            preset: IDEPreferences.shared.keymapPreset
        ) {
            stageSelectedChanges()
            return false
        }
        return await writeActiveDocument()
    }

    /// Writes the active document. Callers that are not the ⌘S Save command use this directly.
    @discardableResult
    func writeActiveDocument() async -> Bool {
        guard let document = workbench.activePane.selectedDocument else {
            return false
        }
        return await saveDocument(document, reason: .explicit) == .saved
    }

    /// Converts the active document to `encoding` and saves it, asking for a file name first when
    /// it has none. The document keeps its old encoding if the save does not happen, for example
    /// when a character has no equivalent in `encoding`.
    public func saveActiveDocument(with encoding: TextFileEncoding) async {
        guard let document = workbench.activePane.selectedDocument, document.contentKind == .text else {
            return
        }
        let previous = document.encoding
        document.encoding = encoding
        if await writeActiveDocument() {
            statusEncoding = encoding
        } else {
            document.encoding = previous
            statusEncoding = previous
        }
    }

    /// Saves an open, unsaved text buffer to its own file, wherever it is shown, for the agent: its
    /// edits must be on disk before a command or build runs. Skips the import-optimizing on-save
    /// step, since that would rewrite what the agent wrote. Returns whether the file was saved.
    func saveBuffer(at url: URL) async -> Bool {
        guard let (_, document) = paneAndDocument(matching: url), document.isDirty, document.contentKind == .text,
              case .live = await editTarget(for: url)
        else { return false }
        return await saveDocument(document, reason: .agent) == .saved
    }

    public func saveActiveDocumentAs() async {
        guard let document = workbench.activePane.selectedDocument, document.contentKind == .text else {
            return
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = document.displayName
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        _ = await write(document, to: url, reason: .explicit)
    }

    /// A save drops that file's build-output problems (the in-editor check takes over) and tells
    /// every language service. Java recompiles the open Java files from ``documentsDidSave``.
    func noteDocumentSaved(_ url: URL?, wrote: DiskSnapshot? = nil) {
        if let url {
            problems.clearBuildDiagnostics(for: url)
            Task { await javaSupport.buildDiagnostics.clear(url: url) }
            diskSync.noteSaved(path: url.standardizedFileURL.path, wrote: wrote)
        }
        languages.documentsDidSave(url.map { [$0] } ?? [])
        swiftUIPreview.noteDocumentSaved(url)
    }
}
