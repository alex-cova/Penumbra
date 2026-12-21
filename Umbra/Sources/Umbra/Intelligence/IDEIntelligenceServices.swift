import EditorIntelligence
import EditorIntelligenceLSP
import JavaIntelligence
import Penumbra
import SpringIntelligence

@MainActor
final class IDEIntelligenceServices {
    let symbolIndex = SymbolIndex()
    /// The one tree-sitter parser per language, shared by the indexer and the structure fallback
    /// (F-16): whoever parses a snapshot first warms the per-snapshot cache for the other.
    let workbenchParser = IDEWorkbenchLanguageParser()
    let indexingService: IndexingService
    let completionEngine: CompletionEngine
    let hoverEngine: HoverEngine
    let diagnosticEngine: DiagnosticEngine
    let navigationEngine: NavigationEngine
    /// Java-specific indexing (JDK + project sources), completion and parameter info, independent
    /// of the generic `symbolIndex`/`indexingService` above. `JavaCompletionProvider` claims
    /// `.java` documents as the primary provider, so the engine only falls back to the generic
    /// Symbol/Word results when it has nothing (in comments and strings) and never after a `.`.
    let javaSupport: IDEJavaSupport
    /// Syntactic TypeScript indexing and providers. Retained here: the language service holds it weakly.
    let typescriptSupport: IDETypeScriptSupport
    /// Syntactic Swift indexing and providers, the same way. Retained here for the same reason.
    let swiftSupport: IDESwiftSupport
    /// The window's background status line ("Indexing JDK 24…", "Resolving Gradle project…"), written
    /// by the project systems and Java's indexing.
    let projectStatus = IDEProjectStatus()
    /// Which indexes are building, for the agent's name search (the toast above cannot say).
    let indexActivity = IDEIndexActivity()
    /// Gradle as a project system: syncs the model Java indexes, runs tasks, keeps the console.
    let gradle: IDEGradleProjectSystem
    /// Maven, registered after Gradle. A folder with both keeps Gradle; reading a POM does not run Maven.
    let maven: IDEMavenProjectSystem
    /// npm, registered after Maven. A folder with Gradle or Maven keeps those first.
    let npm: IDENpmProjectSystem
    /// SwiftPM, registered after npm: a folder with a `gradlew` or a package.json keeps those first.
    let swiftPM: IDESwiftPMProjectSystem
    /// Xcode projects, registered last: a package or a Gradle build in the same folder keeps the sidebar.
    let xcode: IDEXcodeProjectSystem
    /// The window's project systems, in the order they claim a folder.
    let projectSystems: IDEProjectSystems
    /// `@file` references in Markdown. The window sets its file source (`setSource`).
    let markdownFileMentions = MarkdownFileMentionCompletionProvider()
    /// Temporary `Inject language…` highlights. The workspace reads and writes the same instance
    /// (per-document providers, mode construction, tab-close clearing); the code-action provider
    /// below only reads it to hide the action over an already-injected range.
    let manualInjectionStore = IDEManualInjectionStore()
    /// `{{ }}`, methods, headers, and `# @` flags in `.http` files. The window sets the global store.
    let httpCompletion = HTTPCompletionProvider()
    /// Keywords, tables and columns of MySQL/PostgreSQL consoles. The window pushes one snapshot
    /// per console; `sql` files without a console keep ordinary completion.
    let sqlCompletion = SQLCompletionProvider()
    /// Hover on a `###@scheme:` line: whether its schema is loaded. Configured with `httpCompletion`.
    let httpSchemaHover = HTTPSchemaHoverProvider()
    /// Unknown GraphQL fields, missing required arguments, and wrong variable types.
    let httpGraphQLDiagnostics = HTTPGraphQLDiagnosticProvider()

    /// Every language's intelligence, routed by the document's language: Java, TypeScript, Swift, the app's
    /// Run actions for Java files, `@file` mentions in Markdown, `.http` completion and JSON
    /// formatting. The order is the order each engine asks its providers, and the order services that
    /// share a language are combined in (Java's code actions come before the Run ones).
    let languages: LanguageServiceRegistry
    lazy var jdkConfigurationHints = IDEJDKConfigurationCodeVision(native: languages.codeVision, jdk: javaSupport.jdk)
    /// Semantic-tier connections. The host fills them when a trusted folder's server is running.
    let sourceKitConnection = LSPConnectionBox()
    let typeScriptServerConnection = LSPConnectionBox()
    let pythonServerConnection = LSPConnectionBox()
    /// One box per catalog server (`IDELanguageServerCatalog`), made once from the table.
    let catalogConnections: [String: LSPConnectionBox] = Dictionary(
        uniqueKeysWithValues: IDELanguageServerCatalog.all.map { ($0.id, LSPConnectionBox()) }
    )
    var languageServerConnections: [String: LSPConnectionBox] {
        [
            IDESourceKitServer.id: sourceKitConnection, IDETypeScriptServer.id: typeScriptServerConnection,
            IDEPythonServer.id: pythonServerConnection
        ].merging(catalogConnections) { first, _ in first }
    }

    /// `debounceTimer` is the machine's clock; a test passes a manual one (see ``DebounceTimer``).
    init(debounceTimer: DebounceTimer = .system) {
    // swiftlint:disable:previous function_body_length
        let jdk = IDEJDKSelection()
        let gradle = IDEGradleProjectSystem(jdk: jdk, status: projectStatus)
        self.gradle = gradle
        let maven = IDEMavenProjectSystem(jdk: jdk, status: projectStatus)
        self.maven = maven
        javaSupport = IDEJavaSupport(jdk: jdk, gradle: gradle, maven: maven, status: projectStatus, activity: indexActivity)
        typescriptSupport = IDETypeScriptSupport(activity: indexActivity)
        let sourceKitBox = sourceKitConnection
        swiftSupport = IDESwiftSupport(activity: indexActivity) {
            Self.sourceKitCodeActionsOffered(box: sourceKitBox)
        }
        let npm = IDENpmProjectSystem(status: projectStatus)
        self.npm = npm
        let swiftPM = IDESwiftPMProjectSystem(status: projectStatus)
        self.swiftPM = swiftPM
        let xcode = IDEXcodeProjectSystem(status: projectStatus)
        self.xcode = xcode
        projectSystems = IDEProjectSystems([gradle, maven, npm, swiftPM, xcode])
        indexingService = IndexingService(parser: workbenchParser, index: symbolIndex)
        let sourceKit = LSPLanguageService(
            configuration: IDESourceKitServer.definition().configuration, connections: sourceKitConnection
        )
        let typeScriptServer = LSPLanguageService(
            configuration: IDETypeScriptServer.definition().configuration, connections: typeScriptServerConnection
        )
        let pythonServer = LSPLanguageService(
            configuration: IDEPythonServer.definition().configuration, connections: pythonServerConnection
        )
        let catalogServices = Self.makeCatalogServices(connections: catalogConnections)
        let languages = LanguageServiceRegistry(services: [
            // Before Java's, so Go to Definition on an injected name asks Spring first.
            SpringLanguageService.make(indexer: javaSupport.springIndexer),
            SpringConfigLanguageService.make(indexer: javaSupport.springIndexer),
            SpringHTTPLanguageService.make(indexer: javaSupport.springIndexer),
            javaSupport.languageService,
            typescriptSupport.languageService,
            swiftSupport.languageService,
            sourceKit,
            typeScriptServer,
            pythonServer
        ] + catalogServices + [
            BasicLanguageService(
                name: "umbra.run", languageIdentifiers: ["java"],
                providers: LanguageProviders(codeActions: IDERunCodeActionProvider())
            ),
            BasicLanguageService(
                name: "umbra.markdown-mentions", languageIdentifiers: ["markdown"],
                providers: LanguageProviders(completion: [markdownFileMentions])
            ),
            BasicLanguageService(
                name: "umbra.sql", languageIdentifiers: ["sql"],
                providers: LanguageProviders(
                    completion: [sqlCompletion],
                    hover: [SQLHoverProvider(store: sqlCompletion.store)],
                    diagnostics: [SQLDiagnosticProvider(store: sqlCompletion.store)],
                    navigation: [SQLNavigationProvider(store: sqlCompletion.store)],
                    formatting: SQLFormattingProvider(store: sqlCompletion.store) { await IDEPreferences.currentIndentUnit() },
                    signatureHelp: SQLSignatureHelpProvider(store: sqlCompletion.store),
                    codeActions: SQLCodeActionProvider(store: sqlCompletion.store)
                )
            ),
            BasicLanguageService(
                name: "umbra.kotlin", languageIdentifiers: ["kotlin"],
                providers: LanguageProviders(semanticTokens: KotlinSemanticTokenProvider())
            ),
            BasicLanguageService(
                name: "umbra.http", languageIdentifiers: ["http"],
                providers: LanguageProviders(
                    completion: [httpCompletion],
                    hover: [httpSchemaHover],
                    diagnostics: [httpGraphQLDiagnostics],
                    semanticTokens: HTTPSemanticTokenProvider()
                ),
                policy: LanguagePolicy(disabling: [.snippets, .duplicateSymbolDiagnostics])
            ),
            BasicLanguageService(
                name: "umbra.json", languageIdentifiers: ["json"],
                providers: LanguageProviders(formatting: IDEJSONFormattingProvider { await IDEPreferences.currentIndentUnit() })
            ),
            BasicLanguageService(
                name: "umbra.language-injection",
                languageIdentifiers: Set(LanguageDefinitionRegistry.shared.selectableDefinitions.map(\.id)),
                providers: LanguageProviders(codeActions: IDEManualInjectionCodeActionProvider(store: manualInjectionStore))
            )
        ])
        self.languages = languages
        // The generic, name-based providers come first for completion and diagnostics and last for
        // hover and navigation; each skips the languages whose service opted out of it.
        completionEngine = CompletionEngine(providers: [
            SymbolCompletionProvider(index: symbolIndex),
            WordCompletionProvider(index: symbolIndex),
            SnippetCompletionProvider(excludedLanguageIdentifiers: languages.identifiers(disabling: .snippets))
        ] + languages.completionProviders, timer: debounceTimer)
        hoverEngine = HoverEngine(providers: languages.hoverProviders + [
            SymbolHoverProvider(index: symbolIndex, skippingLanguages: Array(languages.identifiers(disabling: .symbolHover)))
        ])
        diagnosticEngine = DiagnosticEngine(providers: ([
            DuplicateSymbolDiagnosticProvider(
                index: symbolIndex, skippingLanguages: Array(languages.identifiers(disabling: .duplicateSymbolDiagnostics))
            )
        ] + languages.diagnosticProviders).map { IDEDependencyDiagnosticsFilter(base: $0) })
        let symbolNavigationSkips = Array(languages.identifiers(disabling: .symbolNavigation))
        navigationEngine = NavigationEngine(providers: languages.navigationProviders + [
            GoToDefinitionProvider(index: symbolIndex, skippingLanguages: symbolNavigationSkips),
            FindReferencesProvider(index: symbolIndex, skippingLanguages: symbolNavigationSkips)
        ])
    }

    /// The box outlives the connection: unset while the server is down, and unknown
    /// capabilities count as offered, as `lspClient` treats them.
    nonisolated private static func sourceKitCodeActionsOffered(box: LSPConnectionBox) -> Bool {
        guard box.current != nil else {
            return false
        }
        guard let supported = box.supportedFeatures else {
            return true
        }
        return supported.contains(.codeActions)
    }

    private static func makeCatalogServices(connections: [String: LSPConnectionBox]) -> [any LanguageService] {
        IDELanguageServerCatalog.all.map { spec in
            LSPLanguageService(
                configuration: IDECatalogServer.definition(for: spec).configuration,
                connections: connections[spec.id] ?? LSPConnectionBox()
            )
        }
    }

    /// The languages with an inline-completion validator, registered in ``makeController``: the ones
    /// whose suggestions are checked before they are shown (Settings ▸ Editor ▸ Code Completion).
    static let inlineValidatedLanguages: Set<String> = ["java"]

    func makeController(
        textView: TextView,
        adapter: PenumbraWorkbenchEditorAdapter,
        workspace: Workspace
    ) -> EditorIntelligenceController {
        var services = EditorIntelligenceServices(
            languages: languages, symbolIndex: symbolIndex, workspace: workspace,
            inlineCompletionEngine: InlineCompletionEngine(
                model: IDEInlineCompletionService.shared,
                validators: ["java": javaSupport.completionProvider]
            )
        )
        services.codeVisionProvider = jdkConfigurationHints
        // Both are off until used: predictions wait for Settings ▸ Editor, inline assist for ⌃↩.
        services.editPredictionEngine = EditPredictionEngine(model: IDEEditorAIModel(purpose: .editPrediction))
        services.inlineAssistModel = IDEEditorAIModel(purpose: .inlineAssist)
        let controller = EditorIntelligenceController(
            textView: textView,
            adapter: adapter,
            completionEngine: completionEngine,
            hoverEngine: hoverEngine,
            diagnosticEngine: diagnosticEngine,
            navigationEngine: navigationEngine,
            services: services
        )
        controller.onOpenLocationInOtherDocument = { location in
            Self.openLocation(location, adapter: adapter)
        }
        controller.onPresentNavigationChoices = { _, locations in
            // Present first match when no picker is wired.
            if let first = locations.first {
                _ = Self.openLocation(first, adapter: adapter)
            }
        }
        controller.workspaceSearchTheme = IDEAppearance.paletteChromeTheme
        controller.popupTheme = IDEAppearance.paletteChromeTheme
        return controller
    }

    @MainActor
    static func openLocation(_ location: Location, adapter: PenumbraWorkbenchEditorAdapter) -> Bool {
        let documentID = location.documentID
        let workbench = adapter.workbench
        guard let pane = workbench.panes.first(where: { pane in
            pane.documents.contains { $0.documentID == documentID }
        }) else {
            return false
        }
        workbench.activatePane(pane.id)
        guard let document = pane.documents.first(where: { $0.documentID == documentID }) else {
            return false
        }
        pane.selectDocument(document.id)
        guard let textView = adapter.textView else {
            return false
        }
        adapter.bindNavigationHistory(to: textView, document: document)
        let range = TextEditApplicator.nsRange(for: location.range, in: textView)
        textView.selectedRanges = [range]
        textView.scrollRangeToVisible(range)
        _ = textView.focusTextInput()
        return true
    }
}
