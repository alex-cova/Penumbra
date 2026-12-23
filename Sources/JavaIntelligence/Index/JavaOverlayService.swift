import Foundation
import EditorIntelligence

/// Keeps ``JavaIndex``'s overlay in sync with open/edited Java documents -- the equivalent of
/// `EditorIntelligence`'s `IndexingService`, scoped to Java and to updating `JavaIndex` rather than
/// the generic `SymbolIndex`.
///
/// Each open document is re-parsed independently (`documentEdited`/`documentOpened`/
/// `documentChanged` are debounced per document, keyed by `DocumentID`, and skipped entirely if the
/// document's `version` hasn't advanced since the last rebuild). Each change is applied as a delta
/// (`JavaIndex.replaceOverlay`) covering just that document's classes, so one document's overlay
/// entries never get clobbered by another's rebuild and the classpath name table is never rebuilt.
public actor JavaOverlayService {
    private let index: JavaIndex
    private let parseCache: JavaDocumentParseCache?
    private let debounceNanoseconds: UInt64

    private var debounceTasks: [DocumentID: Task<Void, Never>] = [:]
    private var lastIndexedVersion: [DocumentID: Int] = [:]
    private var fileStubsByDocument: [DocumentID: JavaSourceFileStubs] = [:]
    /// One URL per open document, so closing it can drop its parse-cache entry immediately
    /// instead of waiting for LRU pressure. `documentClosed` carries only the ID.
    private var documentURLs: [DocumentID: URL] = [:]
    private var workspaceEventTask: Task<Void, Never>?
    /// Called after a document's overlay stubs are rebuilt. Host apps (Umbra) use this to refresh
    /// auxiliary indexes such as JUnit test discovery.
    public var onDocumentIndexed: (@Sendable (_ document: Document, _ url: URL, _ text: String) async -> Void)?

    public init(index: JavaIndex, parseCache: JavaDocumentParseCache? = nil, debounceMilliseconds: UInt64 = 300) {
        self.index = index
        self.parseCache = parseCache
        self.debounceNanoseconds = debounceMilliseconds * 1_000_000
    }

    deinit {
        workspaceEventTask?.cancel()
        for task in debounceTasks.values { task.cancel() }
    }

    /// Stops following the workspace and drops the rebuilds still waiting.
    public func disconnect() {
        workspaceEventTask?.cancel()
        workspaceEventTask = nil
        for task in debounceTasks.values { task.cancel() }
        debounceTasks.removeAll()
    }

    /// Subscribes to workspace events and keeps the overlay updated in the background. Cancels any
    /// previous subscription first, so calling this again re-targets a new `Workspace`.
    @discardableResult
    public func connect(to workspace: Workspace) -> Task<Void, Never> {
        workspaceEventTask?.cancel()
        let events = workspace.eventBus.events
        let task = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
        workspaceEventTask = task
        return task
    }

    /// The package/import list the overlay parsed for a document, for the semantics layer to
    /// resolve `.unresolved` type references against. `nil` until the document has been indexed at
    /// least once (or if it was never a Java document).
    public func fileStubs(for documentID: DocumentID) -> JavaSourceFileStubs? {
        fileStubsByDocument[documentID]
    }

    /// Called when a file's last open document closes. The host cancels the work it had queued for the file.
    private var onFileClosed: (@Sendable (URL) async -> Void)?

    public func setOnFileClosed(_ handler: (@Sendable (URL) async -> Void)?) {
        onFileClosed = handler
    }

    public func setOnDocumentIndexed(_ handler: (@Sendable (Document, URL, String) async -> Void)?) {
        onDocumentIndexed = handler
    }

    // MARK: - Event handling

    private func handle(_ event: WorkspaceEvent) async {
        switch event {
        case .documentOpened(let document), .documentChanged(let document):
            guard isJava(document) else { return }
            scheduleRebuild(for: document, debounced: false)
        case .documentEdited(let document, let edits):
            guard isJava(document) else { return }
            scheduleRebuild(for: document, debounced: true, edits: edits)
        case .documentClosed(let documentID):
            await removeDocument(documentID)
        default:
            break
        }
    }

    private func isJava(_ document: Document) -> Bool {
        document.languageIdentifier == "java"
    }

    private func scheduleRebuild(for document: Document, debounced: Bool, edits: [TextEdit]? = nil) {
        let documentID = document.id
        if let url = document.url {
            documentURLs[documentID] = url
        }
        debounceTasks[documentID]?.cancel()
        let delay = debounced ? debounceNanoseconds : 0
        debounceTasks[documentID] = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await self.rebuild(document, edits: edits)
        }
    }

    private func rebuild(_ document: Document, edits: [TextEdit]? = nil) async {
        guard lastIndexedVersion[document.id] != document.version else { return }
        // Every file-backed buffer arrives elided (Umbra's bridge). Skipping those left the overlay
        // empty for every file opened from disk, so a declaration typed into one tab reached the
        // other tabs only after a save re-indexed the disk.
        let document = JavaNavigationText.materialized(document)
        let url = document.url ?? URL(fileURLWithPath: "/unsaved/\(document.id).java")
        let tree: JavaSyntaxTree?
        if let parseCache {
            tree = await parseCache.tree(for: document, edits: edits)
        } else {
            tree = JavaSyntaxParser().parse(document.text)
        }
        // Closed or changed again while it was parsed: a newer rebuild, or none, takes over.
        guard let tree, !Task.isCancelled else { return }
        let fileStubs = JavaSourceStubBuilder.build(
            tree: tree, url: url, inferringReturns: true, packageDefaults: JavaPackageNullness.defaults(forFileAt: url))
        let previousNames = Set(fileStubsByDocument[document.id]?.classes.map(\.qualifiedName) ?? [])
        fileStubsByDocument[document.id] = fileStubs
        lastIndexedVersion[document.id] = document.version
        await applyDelta(previousNames: previousNames, for: document.id)
        if let onDocumentIndexed {
            await onDocumentIndexed(document, url, document.text)
        }
    }

    private func removeDocument(_ documentID: DocumentID) async {
        debounceTasks[documentID]?.cancel()
        debounceTasks[documentID] = nil
        if let url = documentURLs.removeValue(forKey: documentID) {
            if !documentURLs.values.contains(url) { await onFileClosed?(url) }
            await parseCache?.invalidate(url)
        }
        guard let removed = fileStubsByDocument.removeValue(forKey: documentID) else { return }
        lastIndexedVersion[documentID] = nil
        await applyDelta(previousNames: Set(removed.classes.map(\.qualifiedName)), for: documentID)
    }

    /// Pushes one document's change into the index. A name the document no longer defines is only
    /// removed if no other open document still defines it; in that case the other document's stub
    /// is put back, so duplicate definitions resolve deterministically instead of by dictionary
    /// order.
    private func applyDelta(previousNames: Set<String>, for documentID: DocumentID) async {
        let current = fileStubsByDocument[documentID]?.classes ?? []
        let currentNames = Set(current.map(\.qualifiedName))
        var adding = current
        var removing = Set<String>()
        for name in previousNames.subtracting(currentNames) {
            if let survivor = otherDefinition(of: name, excluding: documentID) {
                adding.append(survivor)
            } else {
                removing.insert(name)
            }
        }
        await index.replaceOverlay(removing: removing, adding: adding)
    }

    private func otherDefinition(of qualifiedName: String, excluding documentID: DocumentID) -> JavaClassStub? {
        for (id, fileStubs) in fileStubsByDocument where id != documentID {
            if let stub = fileStubs.classes.first(where: { $0.qualifiedName == qualifiedName }) {
                return stub
            }
        }
        return nil
    }
}
