import EditorIntelligence
import Foundation
import TypeScriptIntelligence

/// TypeScript indexing and providers for one window. A project or file change starts a task and
/// returns; a keystroke never waits on the index and never walks the project.
@MainActor
final class IDETypeScriptSupport {
    let index: TypeScriptIndex
    let completion: TypeScriptCompletionProvider
    let hover: TypeScriptHoverProvider
    let navigation: TypeScriptNavigationProvider
    let diagnostics: TypeScriptDiagnosticProvider
    let rename: TypeScriptRenameProvider
    let structure = TypeScriptStructureProvider()
    let semanticTokens = TypeScriptSemanticTokenProvider()
    /// Source files the last index walk skipped for being over the size limit.
    @ObservationIgnored var onOversizedFiles: (@MainActor ([URL]) -> Void)?
    private let forgetParse: @Sendable (URL) async -> Void
    private var rebuild: Task<Void, Never>?
    private let activity: IDEIndexActivity

    init(activity: IDEIndexActivity = IDEIndexActivity()) {
        self.activity = activity
        let index = TypeScriptIndex()
        let cache = TypeScriptAnalysis.makeCache()
        self.index = index
        forgetParse = { await TypeScriptAnalysis.forget($0, cache: cache) }
        completion = TypeScriptCompletionProvider(cache: cache, index: index)
        hover = TypeScriptHoverProvider(cache: cache, index: index)
        navigation = TypeScriptNavigationProvider(cache: cache, index: index)
        diagnostics = TypeScriptDiagnosticProvider(cache: cache)
        rename = TypeScriptRenameProvider(cache: cache, index: index)
    }

    var languageService: IDETypeScriptLanguageService {
        IDETypeScriptLanguageService(
            support: self,
            providers: LanguageProviders(
                completion: [completion],
                hover: [hover],
                diagnostics: [diagnostics],
                navigation: [navigation],
                rename: rename,
                breadcrumbs: structure,
                semanticTokens: semanticTokens,
                structure: structure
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
        rebuild?.cancel()
        // Marked before the task starts: until the walk's first line runs the index looks empty, not unbuilt.
        let token = activity.begin(.typeScript)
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
        let sources = urls.filter { TypeScriptPaths.isSourceFile($0) }
        guard !sources.isEmpty else { return }
        Task { await index.applyFileChanges(sources) }
    }

    /// No tab shows the file any more, so nothing will ask for its syntax tree.
    func fileDidClose(_ url: URL) {
        Task { [forgetParse] in await forgetParse(url) }
    }

    func cancelIndexing() {
        rebuild?.cancel()
        rebuild = nil
    }
}
