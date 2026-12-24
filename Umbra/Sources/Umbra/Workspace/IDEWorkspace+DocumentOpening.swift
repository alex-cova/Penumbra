import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import PenumbraLanguages
import PenumbraMarkdownLanguage

/// Loading documents into tabs: new and untitled files, opening, reloading, renaming and the syntax of a tab.
extension IDEWorkspace {

    public func newFile() {
        openUntitled(displayName: "Untitled", text: "")
    }

    /// Always Open with Empty File: a window with nothing open gets an Untitled tab in place of the
    /// Welcome screen.
    func openEmptyFileIfNeeded() {
        guard preferences.opensWithEmptyFile, preferences.startupMode == .ide, !hasOpenDocuments else {
            return
        }
        newFile()
        emptyFileDocumentID = workbench.activePane.selectedDocument?.id
    }

    func discardUntouchedEmptyFile(keeping keptID: UUID) {
        defer { emptyFileDocumentID = nil }
        guard let emptyFileDocumentID, emptyFileDocumentID != keptID else {
            return
        }
        let documents = workbench.allDocuments()
        guard let scratch = documents.first(where: { $0.id == emptyFileDocumentID }),
              !scratch.isDirty, scratch.url == nil,
              let pane = workbench.panes.first(where: { $0.documents.contains { $0.id == emptyFileDocumentID } })
        else { return }
        closeDocument(emptyFileDocumentID, in: pane)
    }

    /// An unsaved editor tab with this text. `languageIdentifier` highlights it from the start
    /// (e.g. the GraphQL schema preview); `nil` keeps the plain-text default of `newFile()`.
    func openUntitled(displayName: String, text: String, inRightSplit: Bool = false, languageIdentifier: String? = nil) {
        openUntitled(displayName: displayName, text: text, inRightSplit: inRightSplit, newSplitEdge: nil,
                     languageIdentifier: languageIdentifier)
    }

    /// An unsaved editor tab in a new split along `edge`, alone there (Vim's `:new` and `:e`,
    /// `:sp` or `:vs` with a file that doesn't exist yet). Returns the document.
    @discardableResult
    func openUntitled(displayName: String, text: String, inNewSplit edge: EditorSplitEdge?) -> WorkbenchDocument? {
        openUntitled(displayName: displayName, text: text, inRightSplit: false, newSplitEdge: edge, languageIdentifier: nil)
        return workbench.activePane.selectedDocument
    }

    private func openUntitled(
        displayName: String,
        text: String,
        inRightSplit: Bool,
        newSplitEdge: EditorSplitEdge?,
        languageIdentifier: String?
    ) {
        if inRightSplit {
            activatePaneToTheRight()
        } else if let newSplitEdge {
            activateNewSplit(edge: newSplitEdge)
        }
        let document = WorkbenchDocument(
            displayName: displayName,
            text: text,
            language: nil,
            languageIdentifier: nil
        )
        agent.dismissPage()
        mode.leaveTerminalModeForEditor()
        mode.leaveGitModeForEditor()
        workbench.openDocument(document)
        showsWelcome = false
        // Layout is unchanged — only the active pane's selected document is. Reloading every
        // pane here used to bump a file-backed document's `contentGeneration` and then rebuild
        // sibling split panes from empty `document.text`, blanking both editors.
        let pane = workbench.activePane
        showDocument(in: pane, host: host(for: pane.id))
        if let languageIdentifier {
            setLanguage(identifier: languageIdentifier, in: pane)
        }
        activatePane(workbench.activePaneID)
        editorHosts.bumpLayoutEpoch()
        refreshPresentation()
        Task { await workspaceBridge.syncWorkbench(workbench) }
    }

    /// Applies syntax highlighting inferred from a file's extension after save (e.g. untitled →
    /// `name.md` switches to markdown). Matches ``loadDocument(from:)`` / ``setLanguage``.
    func applyLanguageInferredFromURL(
        _ url: URL,
        document: WorkbenchDocument,
        in pane: EditorPane
    ) {
        guard document.contentKind == .text else {
            return
        }
        guard let identifier = LanguageIdentifier.identifier(for: url) else {
            return
        }
        document.languageIdentifier = identifier
        document.language = IDELanguageSupport.language(forIdentifier: identifier, fileURL: url)

        let languageMode: LanguageMode
        if let language = document.language {
            languageMode = TreeSitterLanguageMode(language: language,
                                                  languageProvider: Self.languageProvider,
                                                  manualInjectionProvider: manualInjectionProvider(for: document))
        } else {
            languageMode = PlainTextLanguageMode()
        }
        let host = host(for: pane.id)
        host.textView.languageIdentifier = identifier
        preferences.applySmartKeys(to: host.textView)
        host.textView.setLanguageMode(languageMode)
        host.markdownPreviewController.documentBaseURL = url
        host.markdownPreviewController.closeIfNotMarkdown()
        host.closeJSONDiagramIfNotJSON()
        host.closeCSVTableIfNotCSV()

        if pane.id == workbench.activePaneID {
            statusLanguage = identifier
            previews.sync(with: host)
        }
        scheduleSemanticHighlighting(host: host, languageIdentifier: identifier, delay: .zero)
        Task { await workspaceBridge.syncPane(pane) }
    }

    /// Sets the syntax highlighting language for the given pane's selected document (the active
    /// pane by default), the way Sublime Text's "View > Syntax" / status bar syntax picker does.
    /// `identifier` is a ``LanguageIdentifier`` string, or `nil` for plain text — needed since
    /// `newFile()` opens documents with no language and today gives the user no way to pick one.
    public func setLanguage(identifier: String?, in pane: EditorPane? = nil) {
        let targetPane = pane ?? workbench.activePane
        guard let document = targetPane.selectedDocument else {
            return
        }
        guard !IDELanguageSupport.isLanguageLocked(for: document) else {
            return
        }
        document.languageIdentifier = identifier
        document.language = IDELanguageSupport.language(forIdentifier: identifier)

        let languageMode: LanguageMode
        if let language = document.language {
            languageMode = TreeSitterLanguageMode(language: language,
                                                  languageProvider: Self.languageProvider,
                                                  manualInjectionProvider: manualInjectionProvider(for: document))
        } else {
            languageMode = PlainTextLanguageMode()
        }
        let languageTextView = host(for: targetPane.id).textView
        languageTextView.languageIdentifier = identifier
        preferences.applySmartKeys(to: languageTextView)
        languageTextView.setLanguageMode(languageMode)
        host(for: targetPane.id).textView.reservedLineMarkerSlots = IDEEditorOverlayController.reservedLineMarkerSlots(
            languageIdentifier: identifier, hasMarkerProvider: languages.lineMarkers(for: identifier) != nil
        )

        if targetPane.id == workbench.activePaneID {
            statusLanguage = identifier ?? ""
        }
        Task { await workspaceBridge.syncPane(targetPane) }
    }

    /// Replaces the tab's content with what is on disk. A tab with unsaved edits asks first,
    /// since they cannot be recovered. Every pane showing the document is refreshed.
    ///
    /// With `encoding` the file is read again in that encoding instead of the one it was opened in.
    func reloadTabFromDisk(_ id: UUID, in paneID: UUID, encoding: TextFileEncoding? = nil) {
        guard let pane = workbench.layout.findPane(id: paneID),
              let document = pane.documents.first(where: { $0.id == id }),
              document.url != nil else { return }
        if document.contentKind == .binary {
            if document.isDirty {
                var alert = IDEAlert.confirm(
                    "Reload \(document.displayName) from disk?",
                    detail: "This discards your unsaved changes to \(document.displayName). It cannot be undone.",
                    confirm: "Reload", isDestructive: true)
                guard alertPresenter.confirms(&alert) else {
                    return
                }
            }
            Task { await reloadHexFromDisk(document) }
            return
        }
        guard document.contentKind == .text else {
            return
        }
        // Edits typed after the question was skipped or answered are not the ones it was about.
        let discardingEdits = document.isDirty
        if document.isDirty {
            var alert = IDEAlert.confirm(
                encoding.map { "Reopen \(document.displayName) as \($0.displayName)?" } ?? "Reload \(document.displayName) from disk?",
                detail: "This discards your unsaved changes to \(document.displayName). It cannot be undone.",
                confirm: encoding == nil ? "Reload" : "Reopen", isDestructive: true)
            guard alertPresenter.confirms(&alert) else {
                return
            }
        }
        Task {
            do {
                try await reloadDocumentFromDisk(document, encoding: encoding, discardingEdits: discardingEdits)
            } catch DocumentLoadError.invalidEncoding where encoding != nil {
                presentError(IDEEncodingError.cannotDecode(document.displayName, encoding?.displayName ?? ""))
            } catch {
                presentError(error)
            }
        }
    }

    /// Reads the active file again in `encoding` ("Reopen with Encoding").
    func reopenActiveDocument(with encoding: TextFileEncoding) {
        let pane = workbench.activePane
        guard let document = pane.selectedDocument else {
            return
        }
        reloadTabFromDisk(document.id, in: pane.id, encoding: encoding)
    }

    /// Renames the tab's underlying file on disk (or, for an unsaved document, just its
    /// in-memory display name) via a simple name-prompt alert.
    func renameTab(_ id: UUID, in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID),
              let document = pane.documents.first(where: { $0.id == id }) else { return }

        guard let newName = alertPresenter.promptForText(
            "Rename File", initial: document.displayName, confirm: "Rename", width: 260) else { return }
        guard !newName.isEmpty, newName != document.displayName else {
            return
        }

        if let currentURL = document.url {
            // As in the Explorer: a name with a slash is refused instead of moving the file, a change of
            // case works, and every other tab, the tree and the recent lists follow the file.
            let directory = currentURL.deletingLastPathComponent()
            do {
                let result = try IDEFileOperations(rootURL: directory).rename(currentURL, to: newName)
                finishFileRename(from: currentURL, to: result)
            } catch {
                presentError(error)
                return
            }
            Task {
                await project.refresh(directories: [directory.path])
                gitStatus.refresh()
            }
            return
        }
        document.displayName = newName
        refreshPresentation()
    }

    /// Loads `url` as an image, a hex document, or a text document, not yet attached to any pane.
    ///
    /// - Parameters:
    ///   - encoding: Read the file in exactly this encoding; bytes that do not fit are an error.
    ///   - preferredEncoding: The encoding the file was last read in. It is tried first, and a file
    ///     that no longer fits it (changed on disk) is detected afresh.
    ///   - openAsHex: Skip classification and open the bytes.
    ///   - openAsText: Skip classification and open as text, falling back to Latin-1.
    func loadDocument(
    // swiftlint:disable:previous cyclomatic_complexity
        from url: URL,
        encoding: TextFileEncoding? = nil,
        preferring preferredEncoding: TextFileEncoding? = nil,
        openAsHex: Bool = false,
        openAsText: Bool = false
    ) async throws -> WorkbenchDocument {
        let settings = IDEHexSettings.shared
        // A class file opens as source. Without the user's agreement to decompile, or when the
        // bytes will not decompile, it falls through to the hex view.
        if !openAsHex, !openAsText, Self.isDecompilableClass(url) {
            if let decompiled = await loadDecompiledClass(from: url) {
                return decompiled
            }
            return WorkbenchDocument.loadBinary(from: url)
        }
        let classification = BinaryContentDetector.classify(url)
        let needsHead = !openAsHex && !openAsText
            && !ImageContentDetector.isImageFile(url)
            && classification == .unknown
            && settings.sniffUnknownFiles
        let head: Data? = needsHead ? IDEHexRouting.readHead(url) : nil
        switch IDEHexRouting.route(
            url: url, head: head, settings: settings, openAsHex: openAsHex, openAsText: openAsText
        ) {
        case .image:
            return WorkbenchDocument.loadImage(from: url)
        case .hex(let sniffed):
            if sniffed { largeFileState.markSniffed(url.path) }
            return WorkbenchDocument.loadBinary(from: url)
        case .text:
            do {
                return try await loadTextDocument(from: url, encoding: encoding, preferring: preferredEncoding)
            } catch DocumentLoadError.invalidEncoding {
                if encoding != nil { throw DocumentLoadError.invalidEncoding }
                if openAsText {
                    guard let latin1 = TextFileEncoding.named("latin1") else { throw DocumentLoadError.invalidEncoding }
                    return try await loadTextDocument(from: url, encoding: latin1, preferring: nil)
                }
                let ext = url.pathExtension.lowercased()
                if !ext.isEmpty, settings.forceTextExtensions.contains(ext) {
                    throw DocumentLoadError.invalidEncoding
                }
                if classification == .binary, !settings.openBinaryAsHex {
                    throw DocumentLoadError.invalidEncoding
                }
                if classification == .unknown, !settings.sniffUnknownFiles {
                    throw DocumentLoadError.invalidEncoding
                }
                if classification == .unknown {
                    // The head looked like text (a BOM or low-control bytes) but the text loader
                    // still refused it. Keep the tab text, via Latin-1, which accepts every byte.
                    if let head, !BinaryContentDetector.looksBinary(head),
                       let latin1 = TextFileEncoding.named("latin1") {
                        return try await loadTextDocument(from: url, encoding: latin1, preferring: nil)
                    }
                    largeFileState.markSniffed(url.path)
                }
                // A known text type that cannot be decoded opens as hex. No sniff banner: the
                // name already said text, and the bytes are what failed.
                return WorkbenchDocument.loadBinary(from: url)
            }
        }
    }

    /// Makes the pane to the right of the active one active, splitting the active pane first when
    /// it is the last (or only) pane — "Open In Right Split".
    /// Splits the active pane along `edge` and makes the new, empty pane active, for a document
    /// that opens there alone (Vim's `:sp file` and `:vs file`), unlike a split from the menu,
    /// which shows the current document in both panes.
    private func activateNewSplit(edge: EditorSplitEdge) {
        let sourcePane = workbench.activePane
        if let document = sourcePane.selectedDocument {
            syncTextViewToDocument(host(for: sourcePane.id).textView, document: document, from: host(for: sourcePane.id))
        }
        _ = workbench.splitActivePane(edge: edge)
    }

    private func activatePaneToTheRight() {
        let panes = workbench.layout.flattenedPanes()
        if let current = panes.firstIndex(where: { $0.id == workbench.activePaneID }), current + 1 < panes.count {
            workbench.activatePane(panes[current + 1].id)
            return
        }
        // Flush the pane we're leaving so it keeps its caret and scroll position after the rebuild.
        let sourcePane = workbench.activePane
        if let document = sourcePane.selectedDocument {
            syncTextViewToDocument(host(for: sourcePane.id).textView, document: document, from: host(for: sourcePane.id))
        }
        _ = workbench.splitActivePane(edge: .trailing)
    }

    func openDocument(from url: URL, selecting range: NSRange? = nil, inRightSplit: Bool = false, asHex: Bool = false) async {
        await openDocument(from: url, selecting: range, inRightSplit: inRightSplit, newSplitEdge: nil, asHex: asHex)
    }

    /// Opens the file alone in a new split along `edge` (Vim's `:sp file` and `:vs file`).
    func openDocument(from url: URL, inNewSplit edge: EditorSplitEdge) async {
        await openDocument(from: url, selecting: nil, inRightSplit: false, newSplitEdge: edge, asHex: false)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func openDocument(
        from url: URL,
        selecting range: NSRange?,
        inRightSplit: Bool,
        newSplitEdge: EditorSplitEdge?,
        asHex: Bool
    ) async {
        // The start of "time to first hint" and its like; read with Instruments or `log stream --signpost`.
        Self.signposter.emitEvent("openDocument")
        // Files that open in a viewer of their own rather than as a tab of bytes or text.
        if !asHex, interceptOpen(url) {
            return
        }
        // Already open and loaded: show the live buffer (keeping unsaved edits) instead of
        // reloading from disk. Reload paths (Reopen with Encoding, Reload from Disk, external
        // changes) use their own entry points and are unaffected.
        if !asHex, await showOpenBuffer(of: url, selecting: range, inRightSplit: inRightSplit, newSplitEdge: newSplitEdge) {
            return
        }
        do {
            let document = try await loadDocument(from: url, openAsHex: asHex)
            // The window may have closed while the file was read: opening it now would build
            // editors, a layout and index work for a window that is gone (F12).
            guard !isTornDown else {
                return
            }
            // The same file asked for twice: the other open finished while this one was reading.
            if !asHex, await showOpenBuffer(of: url, selecting: range, inRightSplit: inRightSplit, newSplitEdge: newSplitEdge) {
                return
            }
            if inRightSplit {
                activatePaneToTheRight()
            } else if let newSplitEdge {
                activateNewSplit(edge: newSplitEdge)
            }
            workbench.openDocument(document)
            for step in Self.documentOpenedSteps {
                step(self, document, url)
            }
            if let range, document.contentKind == .text, let selected = workbench.activePane.selectedDocument {
                selected.selectedRange = range
            }
            showsWelcome = false
            rebuildLayoutHosts()
            activatePane(workbench.activePaneID)
            if let range, document.contentKind == .text, let selectedID = workbench.activePane.selectedDocumentID {
                reveal(range, of: selectedID, in: host(for: workbench.activePaneID))
            }
            if document.contentKind == .text {
                await workspaceBridge.syncWorkbench(workbench)
                guard !isTornDown else {
                    return
                }
            }
            refreshPresentation()
            for step in Self.documentSettledSteps {
                step(self, document, url)
            }
        } catch {
            guard !isTornDown else {
                return
            }
            presentError(error)
        }
    }

    /// Shows the text buffer that already holds `url`, in its own tab or, for a split, in the new pane
    /// too. One file has one buffer: a second one, loaded from disk beside the first, would not have
    /// its unsaved edits, and saving the two in turn would drop one's text without a word. False when
    /// the file has no loaded buffer (a restored tab still waiting for its text, a hex or image tab
    /// asked for in a split) and has to be read.
    private func showOpenBuffer(
        of url: URL,
        selecting range: NSRange?,
        inRightSplit: Bool,
        newSplitEdge: EditorSplitEdge?
    ) async -> Bool {
        guard let (_, document) = paneAndDocument(matching: url), holdsItsText(document) else {
            return false
        }
        if document.isContentUnavailable, !document.isDirty {
            // It could not be read when the session was restored. Opening it again is the retry.
            guard (try? await reloadDocumentFromDisk(document, discardingEdits: false)) != nil, !isTornDown else {
                return false
            }
        }
        guard inRightSplit || newSplitEdge != nil else {
            return focusOpenDocument(url.standardizedFileURL, selecting: range)
        }
        guard document.contentKind == .text else {
            return false
        }
        // The new pane starts from the live text, as Split Right does.
        if let live = livePane(for: document) {
            syncTextViewToDocument(live.host.textView, document: document, from: live.host)
        }
        if inRightSplit {
            activatePaneToTheRight()
        } else if let newSplitEdge {
            activateNewSplit(edge: newSplitEdge)
        }
        workbench.openDocument(document)
        agent.dismissPage()
        mode.leaveTerminalModeForEditor()
        mode.leaveGitModeForEditor()
        if let range { document.selectedRange = range }
        showsWelcome = false
        rebuildLayoutHosts()
        activatePane(workbench.activePaneID)
        if let range { reveal(range, of: document.id, in: host(for: workbench.activePaneID)) }
        refreshPresentation()
        syncWorkbenchToServices()
        return true
    }

    /// Whether a tab's buffer is loaded, as opposed to a restored tab whose file is still to be read.
    /// A file saved from an untitled tab, or brought back by recovery, is not file-backed but is just
    /// as loaded.
    private func holdsItsText(_ document: WorkbenchDocument) -> Bool {
        if document.isFileBacked || document.isDirty {
            return true
        }
        guard !isRestoringFileBackedDocuments else {
            return false
        }
        return !document.text.isEmpty || livePane(for: document) != nil
    }

    /// Opens a class's file with its name selected. The index reports the name as UTF-8 byte
    /// offsets; the editor selects in UTF-16, so convert against the file's own text.
    /// The documents of open `.java` files: their members come from the project index, so the
    /// Symbols tab leaves their tree-sitter symbols out.
    func openJavaDocumentIDs() -> Set<DocumentID> {
        Set(workbench.allDocuments().compactMap { $0.url?.pathExtension == "java" ? $0.documentID : nil })
    }
}
