import AppKit
import EditorIntelligence
import Penumbra

/// What the Structure tab and the breadcrumb bar ask of the window.
@MainActor
protocol IDEStructureHost: IDEProjectRoot, IDEEditorAccess {
    /// Whether anyone is looking at the Structure tab.
    var isStructureShowing: Bool { get }
    /// How long after an edit the tree is rebuilt.
    var settleDelay: Duration { get }
    var statusLanguage: String { get }
    /// The language's own structure provider, or nil when it has none.
    var dedicatedStructureProvider: (any StructureProviding)? { get }
    /// The same, else the outline from the symbol index.
    var outlineProvider: any StructureProviding { get }
    /// The language services' document for the active editor.
    var editorDocument: EditorIntelligence.Document? { get }
    /// The build tools' source roots, under which folders read as packages.
    var sourceRootPaths: Set<String> { get }
    var projectTree: IDEFileNode? { get }
    func projectNode(atPath path: String) -> IDEFileNode?
    func openBreadcrumbFile(_ url: URL)
    func revealInSidebar(_ url: URL)
    func jumpToSymbol(_ range: EditorIntelligence.TextRange)
    func jumpToSymbol(_ range: NSRange)
}

/// The Structure tool window's member tree and the breadcrumb bar under the editor: what they show,
/// when the tree is rebuilt and what a click does.
@MainActor @Observable
final class IDEStructureController {
    weak var host: (any IDEStructureHost)?

    /// The Structure tool window's member tree for the type at the caret.
    let store = IDEStructureStore()
    /// The breadcrumb bar: the path to the active file, then the symbols around the caret.
    var headerContext = IDEHeaderContext()
    /// The editor and text generation the tree was last built from.
    @ObservationIgnored private(set) var builtFor: (view: ObjectIdentifier, generation: UInt64)?
    /// How many rebuilds have started (tests).
    @ObservationIgnored private(set) var refreshesStarted = 0

    @ObservationIgnored private let settle: DocumentSettleCoordinator

    init(settle: DocumentSettleCoordinator) {
        self.settle = settle
    }

    func attach(host: any IDEStructureHost) {
        self.host = host
    }

    // MARK: - Breadcrumbs

    /// Publishes the header for the active document; nil clears it.
    func showHeader(for document: WorkbenchDocument?) {
        guard let document else {
            if headerContext != IDEHeaderContext() {
                headerContext = IDEHeaderContext()
            }
            return
        }
        let symbolItems = headerContext.documentID == document.id ? headerContext.symbolItems : []
        let newContext = IDEHeaderContext(
            documentID: document.id,
            pathItems: pathBreadcrumbItems(for: document),
            symbolItems: symbolItems,
            isDirty: document.isDirty
        )
        if headerContext != newContext {
            headerContext = newContext
        }
    }

    /// Updates the header's dirty dot; true when it changed.
    func publishDirtyMark(of document: WorkbenchDocument) -> Bool {
        guard headerContext.documentID == document.id, headerContext.isDirty != document.isDirty else { return false }
        headerContext = IDEHeaderContext(
            documentID: headerContext.documentID,
            pathItems: headerContext.pathItems,
            symbolItems: headerContext.symbolItems,
            isDirty: document.isDirty
        )
        return true
    }

    func applySymbolBreadcrumbs(_ segments: [BreadcrumbSegment]) {
        let items = segments.map { segment in
            IDEBreadcrumbItem(
                id: "symbol:\(segment.range.start.utf16Offset)-\(segment.range.end.utf16Offset):\(segment.title)",
                title: segment.title,
                target: .symbol(segment.range)
            )
        }
        guard headerContext.symbolItems != items else { return }
        headerContext.symbolItems = items
    }

    /// What a click on a breadcrumb segment opens: the folder's contents, the file's siblings, or
    /// the Java type around a symbol. `nil` means there is nothing to list, so the segment acts
    /// directly (`selectBreadcrumb`).
    func breadcrumbMenu(for item: IDEBreadcrumbItem) async -> NSMenu? {
        let open: (URL) -> Void = { [weak self] url in self?.host?.openBreadcrumbFile(url) }
        let reveal: (URL) -> Void = { [weak self] url in self?.host?.revealInSidebar(url) }
        switch item.target {
        case .folder(let url):
            return IDEBreadcrumbMenu.directoryMenu(
                url, current: host?.activeEditor?.url, onOpen: open
            ) { reveal(url) }
        case .file(let url):
            return IDEBreadcrumbMenu.directoryMenu(
                url.deletingLastPathComponent(), current: url, onOpen: open
            ) { reveal(url) }
        case .package(let url):
            return IDEBreadcrumbMenu.packageMenu(
                url, current: host?.activeEditor?.url, node: host?.projectNode(atPath: url.path), onOpen: open
            ) { reveal($0) }
        case .symbol(let range):
            return await symbolMenu(for: range)
        }
    }

    func selectBreadcrumb(_ item: IDEBreadcrumbItem) {
        switch item.target {
        case .folder(let url), .file(let url), .package(let url):
            host?.revealInSidebar(url)
        case .symbol(let range):
            host?.jumpToSymbol(range)
        }
    }

    /// The type a breadcrumb symbol names (or the type enclosing it) with all its members, the symbol
    /// checked. A language without a structure provider has no member outline here and returns `nil`.
    private func symbolMenu(for range: EditorIntelligence.TextRange) async -> NSMenu? {
        guard let host, let text = host.activeEditor?.textView.text else { return nil }
        guard let roots = await host.outlineProvider.allStructure(forSource: text, document: host.editorDocument) else {
            return nil
        }
        let utf16Offset = min(max(range.start.utf16Offset, 0), text.utf16.count)
        // The path from a root to the segment's declaration, found by its name's start.
        guard let chain = StructureNode.path(toNameAt: utf16Offset, in: roots), let target = chain.last else {
            return nil
        }
        let container = target.kind == .type ? target : (chain.dropLast().last ?? target)
        return IDEBreadcrumbMenu.structureMenu(container, selectedID: target.id) { [weak self] node in
            self?.selectNode(node)
        }
    }

    /// File Structure (⌘F12) rows for the focused file: every type and member in source order,
    /// `nil` for a language without a structure provider, so the symbol index answers.
    func fileStructureEntries() async -> [FileStructureEntry]? {
        guard let host, let provider = host.dedicatedStructureProvider,
              let text = host.activeEditor?.textView.text,
              let roots = await provider.allStructure(forSource: text, document: host.editorDocument)
        else { return nil }
        var entries: [FileStructureEntry] = []
        func visit(_ node: StructureNode) {
            let range = NSRange(location: node.nameRange.lowerBound, length: node.nameRange.count)
            entries.append(FileStructureEntry(
                id: node.id,
                title: node.title,
                subtitle: String(describing: node.kind)
            ) { [weak self] in self?.host?.jumpToSymbol(range) })
            for child in node.children { visit(child) }
        }
        for root in roots { visit(root) }
        return entries
    }

    func selectNode(_ node: StructureNode) {
        host?.jumpToSymbol(NSRange(location: node.nameRange.lowerBound, length: node.nameRange.count))
    }

    // MARK: - The tree

    /// Rebuilds the Structure tree from the active editor. Only does anything while the Structure tab
    /// is showing: the tree has no other reader, and a parse per edit or caret move for a hidden
    /// panel is pure cost. Showing the tab (`onShow`, the panel's `onAppear`) calls this again,
    /// immediately; an edit waits for the settle.
    func refresh() {
        scheduleRebuild(after: .zero)
    }

    /// An edit: rebuild the tree once typing pauses, if anyone is looking at it.
    func noteEdited() {
        scheduleRebuild(after: host?.settleDelay ?? .zero)
    }

    private func scheduleRebuild(after delay: Duration) {
        guard let host, let textView = host.activeEditor?.textView else { return }
        guard host.isStructureShowing else {
            settle.cancel("structure", for: textView)
            return
        }
        // A language with no dedicated provider falls back to the workspace symbol index (F-16):
        // the same symbols completion reads, so the tab shows an outline with no new parse. When
        // the index has not landed yet the provider reads through the shared workbench parser the
        // indexer uses, so the snapshot is still parsed once. "No outline" now means the file
        // holds no declarations, not that the language is unsupported.
        let provider = host.outlineProvider
        // A provider that asks a language server needs the document, not just its text (F26).
        let document = host.editorDocument
        settle.schedule(textView: textView, id: "structure", phase: .visible, after: delay) { [weak self] textView, snapshot in
            guard let self, self.host?.isStructureShowing == true else { return }
            self.refreshesStarted += 1
            let caret = snapshot.caretUTF16
            let root = await runDetached(priority: .userInitiated) { () -> StructureNode? in
                guard !Task.isCancelled else {
                    return nil
                }
                return await provider.structure(forSource: snapshot.text, document: document, atUTF16Offset: caret)
            }
            guard !Task.isCancelled, textView.contentGeneration == snapshot.generation else {
                return
            }
            self.builtFor = (ObjectIdentifier(textView), snapshot.generation)
            guard let root else {
                self.store.show(message: "No type at the caret")
                return
            }
            self.store.show(root: root, selectedID: root.deepestNode(containing: caret).id)
        }
    }

    /// A caret move. The tree of the text the caret is in already says which node holds it, so the
    /// selection follows without a parse. A tree for other text (another pane, a file switched
    /// to) is rebuilt; one for older text of this buffer is left to the edit's pending rebuild.
    func noteCaretMoved(in textView: TextView) {
        guard host?.isStructureShowing == true else {
            return
        }
        guard let built = builtFor, built.view == ObjectIdentifier(textView) else {
            // No tree for this editor yet (the first build is still running, or another pane was
            // shown): ask once typing pauses. Rebuilding on every selection change restarted a
            // build that a keystroke later cancelled again, which on a large file never finished.
            noteEdited()
            return
        }
        guard built.generation == textView.contentGeneration, let root = store.root else {
            return
        }
        store.select(root.deepestNode(containing: textView.selectedRange.location).id)
    }

    // MARK: - Path crumbs

    /// Folder crumbs leading to the active file, then the file itself. Under a Java or Kotlin
    /// source root the directories below that root collapse into dotted package crumbs.
    /// Project-relative when a folder is open; otherwise the last few parent directories.
    private func pathBreadcrumbItems(for document: WorkbenchDocument) -> [IDEBreadcrumbItem] {
        guard let url = document.url?.standardizedFileURL else {
            return []
        }
        let directory = url.deletingLastPathComponent()
        if let rootURL = host?.projectRootURL {
            let root = rootURL.standardizedFileURL
            let directoryPath = directory.path
            let rootPath = root.path
            if directoryPath == rootPath || directoryPath.hasPrefix(rootPath + "/") {
                return IDEJavaPackages.pathItems(
                    file: url,
                    projectRoot: root,
                    knownSourceRoots: host?.sourceRootPaths ?? [],
                    tree: host?.projectTree
                )
            }
        }
        let fileItem = IDEBreadcrumbItem(id: "file:\(url.path)", title: url.lastPathComponent, target: .file(url))
        return ancestorFolderItems(from: directory) + [fileItem]
    }

    private func ancestorFolderItems(from directory: URL, limit: Int = 3) -> [IDEBreadcrumbItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var folders: [URL] = []
        var current = directory.standardizedFileURL
        while folders.count < limit {
            let path = current.path
            if path == "/" || path == home || path.isEmpty { break }
            folders.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == path { break }
            current = parent
        }
        return folders.reversed().map(folderItem)
    }

    private func folderItem(_ url: URL) -> IDEBreadcrumbItem {
        IDEBreadcrumbItem(id: "folder:\(url.path)", title: url.lastPathComponent, target: .folder(url))
    }
}
