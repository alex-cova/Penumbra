import EditorIntelligence
import Foundation
import SwiftIntelligence

/// Swift indexing and providers for one window. A project or file change starts a task and
/// returns; a keystroke never waits on the index and never walks the project.
@MainActor
final class IDESwiftSupport {
    let index: SwiftIndex
    let completion: SwiftCompletionProvider
    let hover: SwiftHoverProvider
    let navigation: SwiftNavigationProvider
    let codeVision: SwiftCodeVisionProvider
    let diagnostics: SwiftDiagnosticProvider
    let refactoring: SwiftRefactoringProvider
    let inspections: SwiftInspectionService
    /// The window's active Swift inspection profile as the editor's analysis reads it (off the main actor).
    let inspectionResolver = IDESwiftInspectionResolver()
    let rename: SwiftRenameProvider
    let signatureHelp: SwiftSignatureHelpProvider
    /// The built-in formatter; Reformat goes through ``externalFormatting``, which may use swift-format.
    let formatting = SwiftFormattingProvider()
    /// SwiftLint's findings, refreshed with the index inspections (a save or an open).
    let lint: IDESwiftLintService
    let lineMarkers: SwiftLineMarkerProvider
    let typeHierarchy: SwiftTypeHierarchyProvider
    let callHierarchy: SwiftCallHierarchyProvider
    let codeGeneration: SwiftCodeGenerationProvider
    let structure = SwiftStructureProvider()
    let semanticTokens = SwiftSemanticTokenProvider()
    private var rebuild: Task<Void, Never>?
    private var moduleUpdate: Task<Void, Never>?
    private let activity: IDEIndexActivity
    /// One index-inspection pass per file in flight; a newer trigger cancels the older one.
    private var indexTasks: [URL: Task<Void, Never>] = [:]
    /// Bumped on every trigger so an older trigger's buffered run cannot publish over a newer one.
    private var indexGeneration = 0
    /// Called with each finished index pass's diagnostics for one file (empty when it is clean).
    /// Source files the last index walk skipped for being over the size limit.
    @ObservationIgnored var onOversizedFiles: (@MainActor ([URL]) -> Void)?
    @ObservationIgnored var onInspectionDiagnostics: (@MainActor (URL, [Diagnostic]) -> Void)?
    /// The window's open Swift documents, read when a save asks for a fresh project-wide pass.
    /// The closure does not retain the window.
    var openSwiftDocuments: (@MainActor () -> [EditorIntelligence.Document])?

    /// True while SourceKit-LSP offers code actions, so the native "Extract method" ⌥↩ entry stays
    /// hidden and the two never show twice. The host injects a closure reading its connection box.
    private let sourceKitOffersCodeActions: @Sendable () -> Bool
    private let toolTrust: IDESwiftToolTrust

    init(activity: IDEIndexActivity = IDEIndexActivity(), sourceKitOffersCodeActions: @escaping @Sendable () -> Bool = { false }) {
        self.sourceKitOffersCodeActions = sourceKitOffersCodeActions
        self.activity = activity
        let index = SwiftIndex()
        self.index = index
        let trust = IDESwiftToolTrust()
        toolTrust = trust
        lint = IDESwiftLintService(trustedRoot: { await trust.trustedRoot(for: $0) })
        completion = SwiftCompletionProvider(index: index) { IDEPreferences.currentSwiftPostfixEnabled() }
        hover = SwiftHoverProvider(index: index)
        navigation = SwiftNavigationProvider(index: index)
        codeVision = SwiftCodeVisionProvider(index: index) { IDEPreferences.currentSwiftCodeVisionOptions() }
        diagnostics = SwiftDiagnosticProvider()
        // The options are asked for on every analysis, per file, so a profile change needs no plumbing into the service.
        let resolver = inspectionResolver
        inspections = SwiftInspectionService(optionsForFile: { resolver.options(for: $0) })
        rename = SwiftRenameProvider(index: index)
        refactoring = SwiftRefactoringProvider(index: index)
        signatureHelp = SwiftSignatureHelpProvider(index: index)
        lineMarkers = SwiftLineMarkerProvider(index: index)
        typeHierarchy = SwiftTypeHierarchyProvider(index: index)
        callHierarchy = SwiftCallHierarchyProvider(index: index)
        codeGeneration = SwiftCodeGenerationProvider(index: index)
        inspections.setIndexLookup(index)
        inspections.setIndexResultHandler { [weak self] url, diagnostics in
            Task { @MainActor [weak self] in self?.onInspectionDiagnostics?(url, diagnostics) }
        }
    }

    private var externalFormatting: IDESwiftExternalFormattingProvider {
        IDESwiftExternalFormattingProvider(
            builtIn: formatting,
            trustedRoot: { [toolTrust] in await toolTrust.trustedRoot(for: $0) },
            onFailure: { [weak self] message in await self?.reportToolFailure(message) })
    }

    /// Why an external tool was not used; set by the window.
    @ObservationIgnored var onToolFailure: (@MainActor (String) -> Void)?

    private func reportToolFailure(_ message: String) {
        onToolFailure?(message)
    }

    var languageService: IDESwiftLanguageService {
        IDESwiftLanguageService(
            support: self,
            providers: LanguageProviders(
                completion: [completion],
                hover: [hover],
                diagnostics: [
                    diagnostics,
                    // Silent while SourceKit-LSP is connected: the compiler's own errors are better.
                    SwiftTypeCheckDiagnosticProvider(index: index, isSuppressed: sourceKitOffersCodeActions),
                    IDESwiftDeduplicatedInspectionProvider(
                        base: SwiftInspectionDiagnosticProvider(service: inspections), lint: lint),
                    lint
                ],
                navigation: [navigation],
                formatting: externalFormatting,
                signatureHelp: signatureHelp,
                codeActions: IDESwiftLintCodeActionProvider(
                    base: SwiftCodeActionProvider(
                        index: index, inspections: inspections, sourceKitOffersCodeActions: sourceKitOffersCodeActions),
                    lint: lint),
                rename: rename,
                refactoring: refactoring,
                codeGeneration: codeGeneration,
                breadcrumbs: structure,
                codeVision: codeVision,
                semanticTokens: semanticTokens,
                lineMarkers: lineMarkers,
                structure: structure,
                typeHierarchy: typeHierarchy,
                callHierarchy: callHierarchy
            )
        )
    }

    /// The root of the last walk, to walk again when the excluded folders change.
    private var indexedRoot: URL?

    func excludedFoldersDidChange() {
        projectDidChange(root: indexedRoot)
    }

    func projectDidChange(root: URL?) {
        indexedRoot = root
        toolTrust.root = root
        rebuild?.cancel()
        // Marked before the task starts: until the walk's first line runs the index looks empty, not unbuilt.
        let token = activity.begin(.swift)
        let index = index
        rebuild = Task { @MainActor [activity, weak self] in
            defer { activity.end(token) }
            await index.setRoot(root)
            // Source files over the index size limit are left out; say so (F25).
            let oversized = await index.oversizedFiles
            if !Task.isCancelled, !oversized.isEmpty { self?.onOversizedFiles?(oversized) }
        }
    }

    func filesDidChange(_ urls: [URL]) {
        let sources = urls.filter { SwiftPaths.isSourceFile($0) }
        guard !sources.isEmpty else { return }
        Task { await index.applyFileChanges(sources) }
    }

    /// Tells the index which module each file belongs to. Updates run in the order they were
    /// made, so a slow earlier one cannot land after a later one.
    func setModuleResolver(_ resolver: (@Sendable (URL) -> String?)?) {
        let previous = moduleUpdate
        let index = index
        moduleUpdate = Task {
            _ = await previous?.value
            await index.setModuleResolver(resolver)
        }
    }

    /// Returns once the index has read the project (or at once when it is not reading). The project-wide inspections
    /// ask it for names, and an index still being built would make everything look unused.
    func waitForIndex() async {
        await rebuild?.value
    }

    /// No tab shows the file any more: the pass still running for it has no reader, and nothing will
    /// ask for its syntax tree.
    func fileDidClose(_ url: URL) {
        indexTasks.removeValue(forKey: url.standardizedFileURL)?.cancel()
        Task { await SwiftAnalysis.forget(url) }
    }

    func cancelIndexing() {
        rebuild?.cancel()
        rebuild = nil
        indexGeneration += 1
        for task in indexTasks.values { task.cancel() }
        indexTasks.removeAll()
    }

    /// Runs the index-backed inspections for `documents` (a save, an open or a profile change —
    /// never a keystroke). One pass per document is in flight, and a newer call cancels the older
    /// one. Every open buffer lands in the index before any pass asks it who mentions a name, so a
    /// call added in another file clears the finding when that file is saved.
    func runIndexInspections(_ documents: [EditorIntelligence.Document]) {
        var items: [(key: URL, url: URL, text: String)] = []
        for document in documents {
            guard document.languageIdentifier == SwiftAnalysis.languageIdentifier,
                  !document.isDependencySource,
                  let url = document.url else { continue }
            // File-backed documents are elided (their text stays in the editor); read through
            // the ranged reader like Java's `fullText` does.
            items.append((url.standardizedFileURL, url, Self.fullText(of: document)))
        }
        guard !items.isEmpty else { return }
        indexGeneration += 1
        let generation = indexGeneration
        for item in items { indexTasks[item.key]?.cancel() }
        Task {
            for item in items {
                await index.noteOpenDocument(url: item.url, text: item.text)
                if Task.isCancelled { return }
            }
            guard generation == indexGeneration, !Task.isCancelled else { return }
            for item in items {
                indexTasks[item.key] = Task {
                    await inspections.runIndexInspections(for: item.url, text: item.text)
                    await runLint(url: item.url, text: item.text)
                }
            }
        }
    }

    /// The document's whole text: the snapshot's when materialized, else through its ranged
    /// reader (file-backed documents are elided by design).
    private static func fullText(of document: EditorIntelligence.Document) -> String {
        if let text = document.contentSnapshot.text { return text }
        let length = document.contentSnapshot.utf16Length
        guard length > 0 else { return "" }
        return document.substring(utf16Offset: 0, length: length)
    }

    /// Runs the pass for one file's text: the same, without a document (tests and single-file callers).
    func runIndexInspections(for url: URL, text: String) {
        let key = url.standardizedFileURL
        indexTasks[key]?.cancel()
        indexTasks[key] = Task {
            await index.noteOpenDocument(url: url, text: text)
            await inspections.runIndexInspections(for: url, text: text)
            await runLint(url: url, text: text)
        }
    }

    /// Lints one file's text and asks the panes showing it to re-read when the findings changed.
    private func runLint(url: URL, text: String) async {
        guard !Task.isCancelled, await lint.lint(url: url, text: text) else { return }
        onInspectionDiagnostics?(url, [])
    }

    /// The indentation unit the formatter lays code out with, from the editor's settings.
    func setIndentUnitProvider(_ provider: (@Sendable () async -> String)?) {
        Task { await formatting.setIndentUnitProvider(provider) }
    }
}

/// Which folder swift-format and SwiftLint may run in: the open project, once the user has
/// trusted it for SwiftPM, Xcode or SourceKit-LSP.
final class IDESwiftToolTrust: @unchecked Sendable {
    private let lock = NSLock()
    private var currentRoot: URL?

    var root: URL? {
        get { lock.withLock { currentRoot } }
        set { lock.withLock { currentRoot = newValue } }
    }

    func trustedRoot(for file: URL) async -> URL? {
        guard let root, file.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") else { return nil }
        let trusted = await MainActor.run {
            IDESharedServices.shared.swiftPMTrust.isTrusted(root)
                || IDESharedServices.shared.xcodeTrust.isTrusted(root)
                || IDELanguageServerTrust(
                    directory: IDELanguageServerHost.defaultTrustDirectory(),
                    fileName: IDESourceKitServer.definition().trustFile
                ).isTrusted(root)
        }
        return trusted ? root : nil
    }
}
