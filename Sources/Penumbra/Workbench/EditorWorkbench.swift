import Foundation

/// Coordinates split editor layout and per-pane tab groups.
public final class EditorWorkbench: Identifiable, @unchecked Sendable {
    public let id: UUID
    public var layout: EditorLayout
    public var activePaneID: UUID
    /// Cross-document back/forward cursor history (⌘[ / ⌘]). Assign this instance to every
    /// pane's `TextView.navigationHistory` (see `PenumbraWorkbenchEditorAdapter`) so ⌘[ can
    /// step back into a previously visited document.
    public let navigationHistory = NavigationHistory()

    public var panes: [EditorPane] {
        layout.flattenedPanes()
    }

    public var activePane: EditorPane {
        layout.findPane(id: activePaneID) ?? panes[0]
    }

    public init(id: UUID = UUID()) {
        let pane = EditorPane()
        self.id = id
        self.layout = .horizontal(EditorSplitData(axis: .horizontal, children: [.pane(pane)]))
        self.activePaneID = pane.id
    }

    public func activatePane(_ paneID: UUID) {
        guard layout.findPane(id: paneID) != nil else { return }
        activePaneID = paneID
    }

    public func openDocument(
        _ document: WorkbenchDocument,
        in pane: EditorPane? = nil,
        asTemporary: Bool = false
    ) {
        let target = pane ?? activePane
        target.openDocument(document, asTemporary: asTemporary)
    }

    public func allDocuments() -> [WorkbenchDocument] {
        var seen = Set<UUID>()
        var documents: [WorkbenchDocument] = []
        for pane in panes {
            for document in pane.documents where !seen.contains(document.id) {
                seen.insert(document.id)
                documents.append(document)
            }
        }
        return documents
    }

    /// Open documents in most-recently-used order, for a ⌘E "recent files" palette. Ordering
    /// comes from the active pane's tab history (`EditorTabHistory`); documents never selected
    /// yet trail in tab order.
    public func recentDocuments(limit: Int = 20) -> [WorkbenchDocument] {
        let byID = Dictionary(uniqueKeysWithValues: allDocuments().map { ($0.id, $0) })
        var ordered: [WorkbenchDocument] = []
        var seen = Set<UUID>()
        for id in activePane.tabHistory.snapshotEntries() where !seen.contains(id) {
            if let document = byID[id] {
                seen.insert(id)
                ordered.append(document)
            }
        }
        for document in allDocuments() where !seen.contains(document.id) {
            seen.insert(document.id)
            ordered.append(document)
        }
        return Array(ordered.prefix(limit))
    }

    @discardableResult
    public func splitActivePane(
        edge: EditorSplitEdge,
        newPane: EditorPane? = nil
    ) -> EditorPane {
        let pane = newPane ?? EditorPane()
        layout.splitPane(activePaneID, edge: edge, newPane: pane)
        activePaneID = pane.id
        return pane
    }

    public func closePane(_ paneID: UUID) {
        if activePaneID == paneID {
            if let replacement = layout.findSomePane(except: paneID) {
                activePaneID = replacement.id
            }
        }
        layout.closePane(paneID)
        layout.flatten()
        if panes.isEmpty {
            initCleanLayout()
        } else if layout.findPane(id: activePaneID) == nil {
            activePaneID = panes[0].id
        }
    }

    public func makeRestorationState() -> EditorRestorationState {
        EditorRestorationState(activePaneID: activePaneID, layout: EditorLayoutSnapshot(layout: layout))
    }

    /// Synchronous layout restore. File-backed documents have empty `text` until
    /// ``reloadFileBackedDocuments()``.
    public func restore(
        from state: EditorRestorationState,
        languageResolver: (WorkbenchDocumentSnapshot) -> TreeSitterLanguage? = { _ in nil }
    ) {
        layout = state.layout.makeLayout(languageResolver: languageResolver)
        layout.flatten()
        if layout.flattenedPanes().isEmpty {
            initCleanLayout()
            return
        }
        if let restoredActive = layout.findPane(id: state.activePaneID) {
            activePaneID = restoredActive.id
        } else if let fallback = layout.findSomePane() {
            activePaneID = fallback.id
        } else {
            initCleanLayout()
        }
    }

    /// For each text document with a `url` that is `isFileBacked` or not dirty, ``WorkbenchDocument/load(contentsOf:language:languageIdentifier:parsePolicy:io:)``
    /// and splice `id`, `documentID`, selection, scroll, and `isDirty` onto the loaded instance
    /// (loaded `pendingState` / `rangeReader` / `isFileBacked` win). Dirty mmap edits are discarded.
    ///
    /// A file that is there but cannot be read leaves its tab marked
    /// ``WorkbenchDocument/isContentUnavailable``, so the tab cannot be saved over the file. A tab
    /// edited, saved or renamed while the files load keeps what it has.
    ///
    /// `largeFilePolicy` is the host's for opening a file, so a very large one comes back as plain
    /// text as it was opened; the default applies none.
    ///
    /// `languageProvider` resolves the languages a grammar injects (JSON in an `.http` body,
    /// JavaScript in HTML, Markdown fences); without it those regions stay uncolored.
    public func reloadFileBackedDocuments(
    // swiftlint:disable:previous function_body_length
        languageResolver: (WorkbenchDocument) -> TreeSitterLanguage? = { _ in nil },
        languageProvider: TreeSitterLanguageProvider? = nil,
        largeFilePolicy: @MainActor @Sendable (URL) -> LargeFilePolicy = { _ in .disabled }
    ) async throws {
        struct Replacement: Sendable {
            var document: WorkbenchDocument
            var wasDirty: Bool
            var generation: UInt64
            var url: URL
        }
        var replacements: [UUID: Replacement] = [:]
        for document in allDocuments() {
            // A clean tab's stored text can only be older than the file, so disk wins. A dirty
            // tab that is not file-backed keeps its stored text: it is the only copy of the edits.
            guard document.contentKind == .text, let url = document.url,
                  document.isFileBacked || !document.isDirty else {
                continue
            }
            let wasDirty = document.isDirty
            let generation = document.contentGeneration
            // One missing or unreadable file must not leave every other tab on stale text.
            guard let loaded = try? await WorkbenchDocument.load(
                contentsOf: url,
                language: languageResolver(document) ?? document.language,
                languageIdentifier: document.languageIdentifier,
                languageProvider: languageProvider,
                largeFilePolicy: await largeFilePolicy(url)
            ) else {
                document.isContentUnavailable = FileManager.default.fileExists(atPath: url.path)
                continue
            }
            let spliced = WorkbenchDocument(
                id: document.id,
                documentID: document.documentID,
                url: loaded.url,
                displayName: loaded.displayName,
                text: loaded.text,
                language: loaded.language ?? document.language,
                languageIdentifier: loaded.languageIdentifier ?? document.languageIdentifier,
                isDirty: document.isDirty,
                selectedRange: document.selectedRange,
                scrollOffset: document.scrollOffset
            )
            spliced.pendingState = loaded.pendingState
            spliced.isFileBacked = loaded.isFileBacked
            spliced.rangeReader = loaded.rangeReader
            spliced.contentKind = document.contentKind
            spliced.encoding = loaded.encoding
            spliced.largeFileNotice = loaded.largeFileNotice
            replacements[document.id] = Replacement(document: spliced, wasDirty: wasDirty, generation: generation, url: url)
        }
        guard !replacements.isEmpty else {
            return
        }
        let loaded = replacements
        // Where editing happens: nothing can be typed between a tab's check and its replacement.
        await MainActor.run {
            for pane in panes {
                pane.documents = pane.documents.map { document in
                    guard let replacement = loaded[document.id] else {
                        return document
                    }
                    guard document.isDirty == replacement.wasDirty, document.contentGeneration == replacement.generation,
                          document.url == replacement.url
                    else {
                        // A file-backed tab's text never came from the file it names.
                        document.isContentUnavailable = document.isFileBacked && document.url == replacement.url
                        return document
                    }
                    return replacement.document
                }
            }
        }
    }

    /// ``restore(from:languageResolver:)`` then, if `reloadingFileBacked`, ``reloadFileBackedDocuments()``.
    public func restore(
        from state: EditorRestorationState,
        reloadingFileBacked: Bool,
        languageResolver: (WorkbenchDocumentSnapshot) -> TreeSitterLanguage? = { _ in nil },
        languageProvider: TreeSitterLanguageProvider? = nil
    ) async throws {
        restore(from: state, languageResolver: languageResolver)
        if reloadingFileBacked {
            try await reloadFileBackedDocuments(languageResolver: { $0.language }, languageProvider: languageProvider)
        }
    }

    public func initCleanLayout() {
        let pane = EditorPane()
        layout = .horizontal(EditorSplitData(axis: .horizontal, children: [.pane(pane)]))
        activePaneID = pane.id
    }
}
