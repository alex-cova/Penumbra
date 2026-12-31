import EditorIntelligence
import Foundation
import JavaIntelligence
import Observation
import SpringIntelligence

/// Why open files get live `javac` errors right now, or nothing when they do not.
enum JavaCompilerState: Sendable {
    /// The compiler service is pointed at the project and checks open files.
    case ready
    /// The user turned compiler diagnostics off in Settings.
    case disabled
    /// A Gradle or Maven project with no model yet: the first sync has not finished.
    case waitingForModel
    /// No installed JDK ships a `javac`.
    case noJDK
}

/// Owns Java code intelligence for the workspace: the shared `JavaIndex` (JDK + open project's
/// source tree + Gradle-resolved dependencies), the `JavaOverlayService` keeping it in sync with
/// open/edited documents, and the background indexing that populates it.
/// `IDEIntelligenceServices` holds one instance and feeds its index into `JavaCompletionProvider`;
/// `IDEWorkspace` drives it (connect on bootstrap, retarget through the language registry's
/// `projectDidChange`).
///
/// The Java build model is not here: `IDEGradleProjectSystem` or `IDEMavenProjectSystem` produces it
/// and hands every model to this class (`IDEJavaModelConsumer`), which indexes it. Gradle wins when
/// both markers are present. The JDK choice is `IDEJDKSelection`, shared with both.
///
/// Indexing runs in three independent, recombined pieces so opening/closing a project folder never
/// has to touch the (potentially large, slow-to-rebuild) JDK shard: the JDK is indexed once at
/// bootstrap (and re-indexed only if a Gradle sync reveals a language level that needs a different
/// installation) and its reader kept for the app's lifetime; a project's whole `.java` tree is
/// indexed whenever the project root changes (the fallback -- works for any folder, Gradle or not,
/// and stays in place while the very first Gradle sync is still running); and, for a trusted Gradle
/// project, a Gradle sync replaces the whole-tree source reader with one per module's real source
/// dirs and populates JAR readers from resolved dependencies.
@MainActor
@Observable
final class IDEJavaSupport {
    let javaIndex = JavaIndex()
    let overlayService: JavaOverlayService
    let completionProvider: JavaCompletionProvider
    let navigationProvider: JavaGoToDefinitionProvider
    /// Semantic Find Usages (`.references`); candidates come from ``nameIndex``.
    let findUsagesProvider: JavaFindUsagesProvider
    /// Quick fixes (import a class, remove unused imports) behind Show Context Actions and Optimize Imports.
    let codeActionProvider: JavaCodeActionProvider
    /// Signature and Javadoc on hover and for Quick Documentation.
    let hoverProvider: JavaHoverProvider
    /// Supertype and subtype trees for the Type Hierarchy tab.
    let hierarchyProvider: JavaTypeHierarchyProvider
    /// Callers and callees for the Call Hierarchy tab.
    let callHierarchyProvider: JavaCallHierarchyProvider
    /// The same hierarchy, answering a decompiled `.class` tab from the bytecode of its jar or class
    /// folder and everything else through ``callHierarchyProvider``. This is what the window registers.
    let bytecodeCallHierarchyProvider: JavaBytecodeCallHierarchyProvider
    /// Static inspections (unused imports, missing @Override, unresolved types).
    let inspectionService: JavaInspectionService
    /// Spring's bean model for this window's project. Inert (no files read) unless the build model
    /// shows Spring on a module's classpath.
    let springIndexer = SpringWorkspaceIndexer()
    /// The modules the indexer found, mirrored here (an actor cannot be read synchronously) so the tool window's availability and
    /// badge follow it. Empty without Spring.
    private(set) var springModules: [SpringModuleInfo] = []
    var hasSpring: Bool { springModules.contains { $0.isSpring } }
    /// Classifies Java identifiers for semantic highlighting.
    let semanticTokenProvider: JavaSemanticTokenProvider
    /// Parameter-name hints at call sites (the Parameter Name Hints preference).
    let inlayHintProvider: JavaInlayHintProvider
    let codeVisionProvider: JavaCodeVisionProvider
    /// Override, implementation and recursion icons in the gutter (the Gutter Icons preferences).
    let lineMarkerProvider: JavaLineMarkerProvider
    /// Rename for classes, interfaces, enums, records, annotations, locals and parameters.
    let renameProvider: JavaRenameProvider
    /// Selection-based refactorings (extract variable, …).
    let refactoringProvider: JavaRefactoringProvider
    /// Discovered JUnit tests in test source roots.
    let testIndex = JavaTestIndex()
    /// Reformats Java files (⌥⌘L) with the built-in formatter.
    let formattingProvider = JavaFormattingProvider()
    /// Breadcrumbs like `Outer › Inner<T> › put(String, int)` for Java files.
    let breadcrumbProvider = JavaBreadcrumbProvider()
    /// Structure tool window: the type at the caret and its members.
    let structureProvider = JavaStructureProvider()
    /// `javac`-backed diagnostics for open Java files. Idle until ``refreshCompilerDiagnostics()``
    /// finds a project state it may check: a plain folder, or a Gradle project that has synced.
    let compilerDiagnostics = JavaCompilerDiagnosticsService()
    /// Last-build diagnostics for open Java files. A finished Gradle or Maven run publishes here
    /// (the same rows it lists in Problems), so a compile also paints squiggles and the error
    /// stripe instead of leaving the editor clean.
    let buildDiagnostics = JavaBuildDiagnosticsService()
    /// Why open files get live `javac` errors right now, or nothing when they do not. The
    /// inspection widget reads this instead of showing a clean check mark for a file `javac`
    /// never checked.
    var compilerState: JavaCompilerState = .waitingForModel

    /// Which JDK the project uses (its own choice, the default, or Automatic) and the list to choose
    /// from. Everything that needs a JDK asks it.
    let jdk: IDEJDKSelection
    /// The Gradle project whose model this indexes. When it is active, it wins over Maven.
    let gradle: IDEGradleProjectSystem
    /// The Maven project whose model this indexes when the folder is not a Gradle project.
    let maven: IDEMavenProjectSystem

    /// The Java build that owns the open folder: Gradle when it is one, otherwise Maven.
    var buildSystem: (any IDEProjectSystem)? {
        if gradle.isActive { return gradle }
        if maven.isActive { return maven }
        return nil
    }

    /// The model indexing, completion and `javac` read. Gradle's own model when Gradle is active,
    /// otherwise Maven's projection of the same shape.
    var projectModel: JavaGradleProjectModel? {
        if gradle.isActive { return gradle.model }
        if maven.isActive { return maven.model?.javaProjectModel }
        return nil
    }

    var isJavaBuildActive: Bool { gradle.isActive || maven.isActive }

    /// A model is about to replace the whole-tree index, so that index can wait.
    var isLoadingJavaModel: Bool { gradle.isLoadingCachedModel || maven.isLoadingModel }

    /// A synced Gradle or Maven model has already replaced the whole-tree readers.
    var hasSyncedJavaModel: Bool {
        if case .synced = gradle.syncState { return true }
        if case .synced = maven.syncState { return true }
        return false
    }

    private let status: IDEProjectStatus
    /// Which indexes are building, for the agent. The toast above is not an index signal.
    let activity: IDEIndexActivity
    private let paths = JavaIndexPaths.default()
    /// Once per launch, however many windows: an index format change leaves the previous version's folder behind.
    private static let removedObsoleteIndexVersions: Void = {
        Task.detached(priority: .background) { JavaIndexPaths.default().removeObsoleteVersions() }
    }()
    /// Where extracted sources and library resources are copied so the editor can open them.
    var indexCacheRoot: URL { paths.root }
    private let scheduler = JavaIndexScheduler()
    /// One indexing run and one parsed shard per JDK for the whole app; see `JavaSharedShardHub`.
    private let shardHub: JavaSharedShardHub
    /// Identifier index (`refs.idx`) of the project's source roots; the candidate source for
    /// semantic Find Usages and rename.
    let nameIndex = JavaNameIndex()
    /// The import policy last handed to the Java providers. ``bufferDidSettle`` reads it.
    var importPolicy = JavaImportPolicy()
    /// Role overlay for the same roots: which identifiers each file uses in which syntactic
    /// role, so Find Usages only parses files that can bind the target.
    let roleIndex = JavaRoleIndex()
    /// What each project file's identifiers resolve to, stored per source root so a search reads answers instead of
    /// resolving files again (`Sources/JavaIntelligence/References/JavaReferenceGraph.swift`). Searches fall back to
    /// resolving a file whenever its stored answer is not trusted, so this changes speed and never results;
    /// `UMBRA_JAVA_REFERENCE_GRAPH=0` turns it off.
    let referenceGraph = JavaReferenceGraph()
    @ObservationIgnored private var referenceGraphTask: Task<Void, Never>?
    /// What the index's non-project inputs were when the graph last synced: the JDK, the platforms, the dependency
    /// jars and whether the classpath is complete. A change means every stored answer may differ.
    @ObservationIgnored private var classpathFingerprint: Int?
    private static let referenceGraphEnabled = ProcessInfo.processInfo.environment["UMBRA_JAVA_REFERENCE_GRAPH"] != "0"
    @ObservationIgnored private var jdkReader: JavaIndexShardReader?
    /// The installation `jdkReader` was read from; its feature version is the default platform's
    /// release (`JavaPlatformScope`).
    @ObservationIgnored private var indexedJDK: JDKInstallation?
    /// The API releases the project's modules compile against besides the JDK's own (`--release 8`
    /// on JDK 21), read from that JDK's `ct.sym` on demand and published as their own platforms.
    /// Only the releases the current model names are kept; all come from `platformJDKKey`.
    @ObservationIgnored private var platformReaders: [Int: JavaIndexShardReader] = [:]
    @ObservationIgnored private var platformJDKKey: String?
    @ObservationIgnored private var platformTask: Task<Void, Never>?
    @ObservationIgnored private var platformRun = 0
    @ObservationIgnored private var runningPlatformRun: Int?
    private var isIndexingPlatforms: Bool { runningPlatformRun != nil }
    /// Releases the indexed JDK has no signatures for. Their modules stay pending (no missing-class
    /// report) rather than being judged against another release's API.
    @ObservationIgnored private(set) var unavailablePlatformReleases: Set<Int> = []
    /// Project and jar shards carry `shardPath` so a Gradle source-set scope can hide the ones that
    /// are not on the file's compile classpath. The JDK shard does not: it is always visible.
    @ObservationIgnored private var projectSources: [JavaIndex.Source] = []
    @ObservationIgnored private var jarSources: [JavaIndex.Source] = []
    @ObservationIgnored private var jdkIndexingTask: Task<Void, Never>?
    @ObservationIgnored private var projectIndexingTask: Task<Void, Never>?
    @ObservationIgnored private var nameIndexTask: Task<Void, Never>?
    /// Source roots whose stub shard must be rebuilt after `.java` files changed on disk, and the
    /// task draining them (one refresh at a time).
    @ObservationIgnored private var nameIndexRoots: [URL] = []
    @ObservationIgnored private var pendingStubRefresh: Set<URL> = []
    @ObservationIgnored private var stubRefreshTask: Task<Void, Never>?
    /// Waits for a build to stop writing before the generated roots are looked at again.
    @ObservationIgnored private var generatedRefreshTask: Task<Void, Never>?
    /// Bumped on every `projectDidChange` so an in-flight index for the previous folder cannot
    /// publish over the new one. Distinct from `Task.isCancelled`: a reload of the *same* root
    /// cancels the previous task without changing the generation.
    @ObservationIgnored private var projectGeneration = 0
    /// Home of the JDK currently being indexed, if a select has already happened and the shard
    /// write hasn't finished. Compared so a repeat sync doesn't cancel an in-flight index of the
    /// same installation.
    @ObservationIgnored private var pendingJDKHomePath: String?
    /// Home of the JDK whose reader is installed.
    @ObservationIgnored private var indexedJDKHomePath: String?
    @ObservationIgnored private var projectRootURL: URL?
    /// The `projectGeneration` whose own source classes are in `projectSources` (the whole-tree
    /// shard, or a model's per-source-set shards). Until it matches, the project's classes are not
    /// indexed yet and the index cannot say a class is missing; see `isClasspathComplete`.
    @ObservationIgnored private var projectSourcesGeneration = -1

    /// Whether the sources about to be published hold every class the open project can see, the
    /// host's half of `JavaIndex.canProveAbsence` (the index checks the JDK itself). Not while the
    /// project's own sources are still being indexed, and not while a Gradle or Maven project has
    /// no model (its dependency jars are unknown; a declined or failed sync stays here, as `javac`
    /// does). Unresolved-type findings wait for it instead of flagging every dependency class.
    private var isClasspathComplete: Bool {
        guard projectRootURL != nil else { return true }
        if isJavaBuildActive && projectModel == nil { return false }
        return projectSourcesGeneration == projectGeneration
    }

    /// Called with each finished compile's diagnostics for one file (empty when it is clean) and
    /// whether `javac` attributed the file.
    @ObservationIgnored var onCompilerDiagnostics: (@MainActor (URL, [Diagnostic], Bool) -> Void)?
    @ObservationIgnored var onInspectionDiagnostics: (@MainActor (URL, [Diagnostic]) -> Void)?
    /// Called once the compiler is (re)configured, so the host can check the files already open.
    @ObservationIgnored var onCompilerConfigured: (@MainActor () -> Void)?
    /// Called after the index's sources change (project indexed, sync finished, files re-indexed
    /// after changing on disk), so results that depend on other files can be refreshed.
    @ObservationIgnored var onIndexSourcesPublished: (@MainActor () -> Void)?
    /// Called once the inspection service has taken a changed rule set or severity, so the open
    /// files can be analysed again without waiting for an edit.
    @ObservationIgnored var onInspectionConfigurationChanged: (@MainActor () -> Void)?
    private var appliedInspectionConfiguration: InspectionConfiguration?
    /// The Java language level of a file: its Gradle module's, else the selected JDK's. Handed to
    /// the inspection service and to batch runs so the rules that suggest newer syntax know what
    /// the project may use.
    @ObservationIgnored private(set) var inspectionLanguageLevel: @Sendable (URL) -> Int? = { _ in nil }
    @ObservationIgnored private var languageLevelKey = ""

    private struct InspectionConfiguration: Equatable {
        let profile: JavaInspectionProfile
        let projectRoot: URL?
        let testRoots: [URL]
    }
    @ObservationIgnored private var compilerConfigurationTask: Task<Void, Never>?
    /// The classpath and source inputs the compiler's cached results were computed against.
    @ObservationIgnored private var compilerDependencyFingerprint: Int?

    /// The JDK shard hub is the app's shared one by default, so every window indexes the JDK once.
    init(
        jdk: IDEJDKSelection,
        gradle: IDEGradleProjectSystem,
        maven: IDEMavenProjectSystem,
        status: IDEProjectStatus,
        activity: IDEIndexActivity = IDEIndexActivity(),
        shardHub: JavaSharedShardHub = IDESharedServices.shared.shards
    ) {
        self.activity = activity
        self.shardHub = shardHub
        self.jdk = jdk
        self.gradle = gradle
        self.maven = maven
        self.status = status
        let sharedParseCache = JavaDocumentParseCache()
        overlayService = JavaOverlayService(index: javaIndex, parseCache: sharedParseCache)
        let completionProvider = JavaCompletionProvider(index: javaIndex)
        self.completionProvider = completionProvider
        let initialPostfix = IDEPreferences.shared.javaPostfix
        Task { await completionProvider.setPostfixConfiguration(initialPostfix) }
        // What the project uses ranks up (class names and the implementation offered after `new`):
        // the name index already knows how many files mention each identifier.
        Task { [nameIndex] in await completionProvider.setUsageStatistics(nameIndex) }
        navigationProvider = JavaGoToDefinitionProvider(index: javaIndex, indexPaths: paths)
        findUsagesProvider = JavaFindUsagesProvider(index: javaIndex, indexPaths: paths, nameIndex: nameIndex, roleIndex: roleIndex)
        codeActionProvider = JavaCodeActionProvider(index: javaIndex)
        Task { [formattingProvider, javaIndex] in await formattingProvider.setImportIndex(javaIndex) }
        let intentionsCache = sharedParseCache
        Task { [codeActionProvider] in
            await codeActionProvider.setParseCache(intentionsCache)
            await codeActionProvider.setIntentionOptionsSource { IDEPreferences.currentJavaIntentionOptions() }
        }
        hoverProvider = JavaHoverProvider(index: javaIndex, indexPaths: paths)
        hierarchyProvider = JavaTypeHierarchyProvider(index: javaIndex, indexPaths: paths)
        callHierarchyProvider = JavaCallHierarchyProvider(
            index: javaIndex, indexPaths: paths, findUsages: findUsagesProvider,
            nameIndex: nameIndex, roleIndex: roleIndex
        )
        bytecodeCallHierarchyProvider = JavaBytecodeCallHierarchyProvider(fallback: callHierarchyProvider, cacheRoot: paths.root)
        inspectionService = JavaInspectionService(index: javaIndex, parseCache: sharedParseCache, usageProvider: findUsagesProvider)
        semanticTokenProvider = JavaSemanticTokenProvider(index: javaIndex)
        let inlayHintProvider = JavaInlayHintProvider(index: javaIndex, indexPaths: paths, documentParseCache: sharedParseCache)
        self.inlayHintProvider = inlayHintProvider
        Task { await inlayHintProvider.setOptionsSource { IDEPreferences.currentJavaInlayHintOptions() } }
        let codeVisionProvider = JavaCodeVisionProvider(index: javaIndex, indexPaths: paths, findUsages: findUsagesProvider)
        self.codeVisionProvider = codeVisionProvider
        Task { await codeVisionProvider.setOptionsSource { IDEPreferences.currentJavaCodeVisionOptions() } }
        lineMarkerProvider = JavaLineMarkerProvider(index: javaIndex, indexPaths: paths)
        let renameCandidates = JavaIndexedOrScanningCandidates(nameIndex: nameIndex, roleIndex: roleIndex, scan: JavaTextScanCandidateSource())
        renameProvider = JavaRenameProvider(index: javaIndex, indexPaths: paths, candidates: renameCandidates)
        refactoringProvider = JavaRefactoringProvider(index: javaIndex, indexPaths: paths, candidates: renameCandidates)
        if Self.referenceGraphEnabled {
            Task { [referenceGraph, findUsagesProvider, callHierarchyProvider, renameProvider, refactoringProvider] in
                await findUsagesProvider.setReferenceGraph(referenceGraph)
                await callHierarchyProvider.setReferenceGraph(referenceGraph)
                await renameProvider.setReferenceGraph(referenceGraph)
                await refactoringProvider.setReferenceGraph(referenceGraph)
            }
        }
        _ = Self.removedObsoleteIndexVersions
        gradle.consumer = self
        maven.consumer = self
        maven.onNeedsWholeTreeIndex = { [weak self] in
            guard let self, let root = self.projectRootURL else { return }
            self.indexWholeTree(at: root, generation: self.projectGeneration)
        }
        jdk.languageLevel = { [weak self] in self?.projectModel?.maxLanguageLevel }
        jdk.onSelectionChanged = { [weak self] in self?.jdkSelectionChanged() }
        Task { [weak self] in await self?.installCompilerResultHandler() }
        Task { [weak self] in await self?.installInspectionResultHandler() }
        Task { [overlayService, testIndex, javaIndex, weak self] in
            await overlayService.setOnFileClosed { [weak self] url in
                await self?.inspectionService.fileClosed(url)
            }
            let declarations = OverlayDeclarationWatch()
            await overlayService.setOnDocumentIndexed { [weak self] _, url, text in
                await testIndex.scheduleRescan(file: url, source: text)
                // An open buffer changed what it declares (a type added, removed or reshaped, not
                // a body edit): the other open files' "cannot resolve" results depended on it.
                // The service skips every file whose result is still current.
                let version = await javaIndex.overlayDeclarationsVersion
                guard await declarations.moved(to: version) else { return }
                await self?.recheckOpenJavaDocuments()
            }
        }
    }

    /// Java as one language service for the router (`LanguageServiceRegistry`): these providers, in
    /// the order each engine asks them, and Java's opt-outs from the generic name-based features. It
    /// also receives the window's project and file changes (`IDEJavaLanguageService`).
    var languageService: IDEJavaLanguageService {
        IDEJavaLanguageService(
            base: JavaLanguageService(
                completion: completionProvider,
                hover: hoverProvider,
                compilerDiagnostics: compilerDiagnostics,
                inspections: inspectionService,
                buildDiagnostics: buildDiagnostics,
                navigation: navigationProvider,
                findUsages: findUsagesProvider,
                formatting: formattingProvider,
                codeActions: codeActionProvider,
                rename: renameProvider,
                refactoring: refactoringProvider,
                breadcrumbs: breadcrumbProvider,
                inlayHints: inlayHintProvider,
                codeVision: codeVisionProvider,
                semanticTokens: semanticTokenProvider,
                lineMarkers: lineMarkerProvider,
                structure: structureProvider,
                typeHierarchy: hierarchyProvider,
                callHierarchy: bytecodeCallHierarchyProvider,
                symbolReference: JavaSymbolReferenceProvider(index: javaIndex)
            ),
            support: self
        )
    }

    func tests(for file: URL) async -> JavaTestClass? {
        await testIndex.testClass(for: file)
    }

    func kotlinTests(for file: URL, source: String) async -> JavaTestClass? {
        await testIndex.rescan(file: file, source: source)
        return await testIndex.testClass(for: file)
    }

    func allTestClasses() async -> [JavaTestClass] {
        await testIndex.allTestClasses()
    }

    func isTestSource(file: URL) async -> Bool {
        await testIndex.isTestSource(file: file)
    }

    private func reindexTests(model: JavaGradleProjectModel) {
        Task {
            await testIndex.setGradleModel(model)
            await testIndex.reindexAll(in: model.existingTestSourceDirectories)
        }
    }

    private func clearTestIndex() {
        Task { await testIndex.setGradleModel(nil) }
    }

    private func installCompilerResultHandler() async {
        await compilerDiagnostics.setReportHandler { [weak self] url, report in
            Task { @MainActor in
                self?.onCompilerDiagnostics?(url, report.diagnostics, report.analyzed)
            }
        }
    }

    private func installInspectionResultHandler() async {
        await inspectionService.setResultHandler { [weak self] url, diagnostics in
            Task { @MainActor in self?.onInspectionDiagnostics?(url, diagnostics) }
        }
    }

    /// Scratch space for `javac` buffer copies, under the app's Caches directory.
    static var compilerWorkDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("javac", isDirectory: true)
    }

    /// Applies the code-insight settings the Java services own: which inspection profile applies
    /// (with the project root and test source directories its per-scope exceptions are judged
    /// against), the `javac` idle wait, and what a Suppress quick fix writes. Inspections
    /// run on every refreshed document with no extra wait: the adapter's content debounce
    /// (`autoreparseDelay`, applied to `contentRefreshDebounce` by the workspace) is the only
    /// Autoreparse Delay. The cold CLI `javac` keeps `autoreparseDelay` as its wait because a
    /// cold compile costs seconds.
    func applyCodeInsightPreferences(
        autoreparseDelay: Duration,
        suppressionStyle: JavaSuppressionStyle,
        inspectionProfile: JavaInspectionProfile,
        projectRoot: URL?,
        testRoots: [URL],
        importPolicy: JavaImportPolicy,
        postfix: JavaPostfixConfiguration
    ) {
        self.importPolicy = importPolicy
        let configuration = InspectionConfiguration(profile: inspectionProfile, projectRoot: projectRoot, testRoots: testRoots)
        let previous = appliedInspectionConfiguration
        appliedInspectionConfiguration = configuration
        let changed = previous != configuration
        Task { [inspectionService, compilerDiagnostics, codeActionProvider, completionProvider] in
            await inspectionService.setIdleDelay(.zero)
            await compilerDiagnostics.setIdleDelay(autoreparseDelay)
            await codeActionProvider.setSuppressionStyle(suppressionStyle)
            await codeActionProvider.setImportPolicy(importPolicy)
            await completionProvider.setImportPolicy(importPolicy)
            await completionProvider.setPostfixConfiguration(postfix)
            await codeActionProvider.setQuietFindingsSource { url in await inspectionService.quietFindings(for: url) }
            guard changed else { return }
            await inspectionService.setProfile(inspectionProfile, projectRoot: projectRoot, testRoots: testRoots)
            // The first application only installs the saved settings; there is nothing to refresh.
            if previous != nil { onInspectionConfigurationChanged?() }
        }
    }

    /// Import edits for unresolved types in `source`. `caretUTF16` skips the name the caret is still in.
    func importEdits(in source: String, caretUTF16: Int?, file: URL?, policy: JavaImportPolicy) async -> [TextEdit] {
        await withImportScope(for: file) {
            await JavaAutoImport.edits(in: source, index: self.javaIndex, policy: policy, caretUTF16: caretUTF16)
        }
    }

    /// Import edits for unresolved types that occur in `pasted`, and only those.
    func importEdits(forPastedText pasted: String, in source: String, file: URL?, policy: JavaImportPolicy) async -> [TextEdit] {
        await withImportScope(for: file) {
            await JavaAutoImport.edits(forPastedText: pasted, in: source, index: self.javaIndex, policy: policy)
        }
    }

    private func withImportScope<T: Sendable>(for file: URL?, _ body: () async -> T) async -> T {
        guard let file, let model = projectModel else { return await body() }
        let scope = model.visibleShardPaths(forFile: file, paths: paths)
        return await JavaIndex.$queryScope.withValue(scope) {
            await body()
        }
    }

    /// Reads the project's language levels and the JDK's feature version again (a sync finished or
    /// the JDK changed) and tells the inspections; open files are analysed again when it changed.
    func refreshInspectionLanguageLevel() {
        let model = projectModel
        Task { [weak self] in
            guard let self else { return }
            let fallback = await self.jdk.resolve(minimumFeatureVersion: nil)?.installation.featureVersion
            let levels = (model?.subprojects ?? []).map { "\($0.path)=\($0.languageLevel ?? 0)" }.joined(separator: ",")
            let key = "\(fallback ?? 0)|\(levels)"
            let resolver: @Sendable (URL) -> Int? = { url in model?.languageLevel(forFile: url) ?? fallback }
            self.inspectionLanguageLevel = resolver
            // Same levels, same resolver: the service keeps its results (this runs after every sync
            // and every compiler refresh, and used to drop every open file's result each time).
            await self.inspectionService.setLanguageLevelResolver(resolver, identity: key)
            guard key != self.languageLevelKey else { return }
            let isFirst = self.languageLevelKey.isEmpty
            self.languageLevelKey = key
            if !isFirst { self.onInspectionConfigurationChanged?() }
        }
    }

    /// A batch runner (Inspect Code, Run Inspection by Name, the commit check) over this window's
    /// index, with each file seeing the shards of its Gradle source set.
    func makeBatchInspector() -> JavaBatchInspector {
        let model = projectModel
        let paths = paths
        // The same per-file module context the live inspections use (visible and required
        // shards, JPMS visibility), so Inspect Code and the editor agree, and one failed jar keeps
        // only the modules that see it pending.
        return JavaBatchInspector(
            index: javaIndex, usageProvider: findUsagesProvider,
            resolutionScopes: JavaFileResolutionScopes(model: model, paths: paths),
            languageLevel: inspectionLanguageLevel
        )
    }

    func configureCodeVisionReadiness() {
        Task { [weak self, codeVisionProvider] in
            await codeVisionProvider.setIndexReadiness { [weak self] url in
                await self?.isCodeVisionIndexReady(for: url) == true
            }
        }
    }

    private func isCodeVisionIndexReady(for url: URL?) async -> Bool {
        guard !activity.isActive(.javaSources), !activity.isActive(.javaDependencies),
              !gradle.syncState.isSyncing, !maven.syncState.isSyncing,
              !isJavaBuildActive || projectModel != nil, let url else { return false }
        return await resolutionStatus(for: url) == .complete
    }

    /// Whether `url`'s missing-class checks ran, are waiting for indexing, or cannot run (the
    /// Problems panel's note). Shard paths are named by the jar or folder they index.
    func resolutionStatus(for url: URL) async -> IDEResolutionStatus {
        let standardized = await inspectionService.resolutionReadiness(for: url.standardizedFileURL)
        let readiness = standardized != nil ? standardized : await inspectionService.resolutionReadiness(for: url)
        var activity = IDEResolutionStatus.Activity()
        activity.isIndexingJDK = (jdkIndexingTask != nil && pendingJDKHomePath != nil) || isIndexingPlatforms
        activity.isIndexingSources = self.activity.isActive(.javaSources)
        activity.isIndexingDependencies = self.activity.isActive(.javaDependencies)
        activity.isSyncing = gradle.syncState.isSyncing || maven.syncState.isSyncing
        activity.awaitsProjectModel = isJavaBuildActive && projectModel == nil
        var names: [String: String] = [:]
        for release in (projectModel?.platformReleases ?? []) {
            let token = JavaPlatformScope.token(release: release)
            names[token] = unavailablePlatformReleases.contains(release)
                ? "Java \(release) API (not in \(indexedJDK?.displayName ?? "the JDK"))"
                : "Java \(release) API"
        }
        if let model = projectModel {
            for jar in model.classpathJars { names[paths.jarShard(jar).path] = jar.lastPathComponent }
            for target in model.sourceIndexTargets(paths: paths) {
                names[target.shardURL.path] = (target.root as? SourceRoot)?.directory.lastPathComponent
            }
        }
        return IDEResolutionStatus.make(readiness: readiness, activity: activity) { names[$0] }
    }

    /// Re-checks the window's open Java files whose inspection result is no longer current.
    func recheckOpenJavaDocuments() {
        guard let documents = openJavaDocuments?() else { return }
        reanalyzeInspectionsAfterIndexChange(documents)
    }

    /// The index's sources changed: re-run the inspections of `documents` whose result was judged
    /// against the previous sources (an "unresolved type" may now resolve, or now be provable).
    /// The service skips a file whose result is already current, and the project-wide rules are
    /// left to the next save.
    func reanalyzeInspectionsAfterIndexChange(_ documents: [EditorIntelligence.Document]) {
        Task { [inspectionService] in
            await inspectionService.refreshAfterIndexChange(documents)
        }
    }

    /// Analyses `documents` again with the current inspection settings.
    func reanalyzeInspections(_ documents: [EditorIntelligence.Document]) {
        Task { [inspectionService] in
            for document in documents {
                await inspectionService.analyzeNow(document, force: true)
                await inspectionService.runProjectInspections(for: document)
            }
        }
    }

    /// Points the compiler at the current project, or turns it off. Nothing is checked in a Gradle
    /// project until its sync has produced a model (which needs the trust prompt), nor when the
    /// user has turned the preference off, nor when no installed JDK ships a `javac`.
    func refreshCompilerDiagnostics() {
        refreshInspectionLanguageLevel()
        refreshSpring()
        compilerConfigurationTask?.cancel()
        let generation = projectGeneration
        let root = projectRootURL
        let model = projectModel
        let waitingOnGradle = isJavaBuildActive && model == nil
        let enabled = IDEPreferences.shared.javaCompilerDiagnostics
        compilerConfigurationTask = Task { [compilerDiagnostics, self] in
            // Every open Java buffer shadows the disk in a server check; the checked file itself
            // is never duplicated into the overlays. Same file in two panes is one overlay.
            // The provider outlives this task, so it holds the window weakly.
            await compilerDiagnostics.setOpenBufferProvider { [weak self] in
                await MainActor.run {
                    guard let documents = self?.openJavaDocuments?() else { return [:] }
                    return Dictionary(documents.compactMap { document in
                        guard let url = document.url, document.languageIdentifier == "java" else { return nil }
                        return (url, document.text)
                    }, uniquingKeysWith: { first, _ in first })
                }
            }
            guard enabled else {
                await compilerDiagnostics.configure(nil)
                await compilerDiagnostics.setServerBackend(nil)
                guard isCurrent(generation), !Task.isCancelled else { return }
                compilerState = .disabled
                onCompilerConfigured?()
                return
            }
            guard !waitingOnGradle else {
                await compilerDiagnostics.configure(nil)
                await compilerDiagnostics.setServerBackend(nil)
                guard isCurrent(generation), !Task.isCancelled else { return }
                compilerState = .waitingForModel
                onCompilerConfigured?()
                return
            }
            let jdk = await self.jdk.resolve(minimumFeatureVersion: model?.maxLanguageLevel)?.installation
            guard isCurrent(generation), !Task.isCancelled else { return }
            guard let jdk, jdk.javac != nil else {
                await compilerDiagnostics.configure(nil)
                await compilerDiagnostics.setServerBackend(nil)
                compilerState = .noJDK
                return
            }
            await compilerDiagnostics.configure(.init(
                kind: model.map { .gradle($0) } ?? .plainFolder,
                jdk: jdk,
                projectRoot: root ?? FileManager.default.temporaryDirectory,
                workDirectory: Self.compilerWorkDirectory
            ))
            // The warm path, when the project JDK can run the server (class version 61): one
            // server per JDK home, shared across windows. Older JDKs stay on the cold CLI.
            if jdk.featureVersion >= 17, let jar = Self.analysisServerJarURL() {
                let client = await JavaAnalysisServerHub.shared.client(jarURL: jar, javaHome: jdk.home)
                await compilerDiagnostics.setServerBackend(.init(client: client))
            } else {
                await compilerDiagnostics.setServerBackend(nil)
            }
            guard isCurrent(generation), !Task.isCancelled else { return }
            compilerState = .ready
            onCompilerConfigured?()
        }
    }

    /// The bundled `java-analysis-server.jar`, falling back to the repo-built one in development.
    static func analysisServerJarURL() -> URL? {
        let bundled = Bundle.main.url(forResource: "java-analysis-server", withExtension: "jar")
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        let dev = IDEDevelopmentPaths.sourceRoot.appendingPathComponent("Tools/JavaAnalysisServer/build/java-analysis-server.jar")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    /// The window's open Java documents, read when a save asks for a fresh compile. The closure
    /// does not retain the window.
    var openJavaDocuments: (@MainActor () -> [EditorIntelligence.Document])?

    /// Checks `documents` now instead of waiting for the editor to go idle -- after a save, or once
    /// the compiler is configured. `force` rechecks files whose own text did not change.
    func compileNow(_ documents: [EditorIntelligence.Document], force: Bool = false) {
        Task { [compilerDiagnostics, inspectionService] in
            for document in documents {
                await compilerDiagnostics.compileNow(document, force: force)
                await inspectionService.analyzeNow(document, force: force)
                await inspectionService.runProjectInspections(for: document)
            }
        }
    }

    /// Connects the overlay service to the shared workspace (mirrors
    /// `IndexingService.connect(to:)`) and kicks off JDK indexing in the background, unless a
    /// Gradle sync has already selected one. Call once, from `IDEWorkspace.bootstrap()`.
    @discardableResult
    func connect(to workspace: Workspace) async -> Task<Void, Never> {
        let task = await overlayService.connect(to: workspace)
        Task {
            await jdk.refreshDetected()
            await jdk.refreshCurrent()
        }
        if jdkIndexingTask == nil && indexedJDKHomePath == nil {
            indexJDK(minimumFeatureVersion: nil)
        }
        return task
    }

    /// Re-targets project-source indexing at a new folder (or clears it when `url` is `nil`, e.g.
    /// the user closes the folder). Safe to call repeatedly; a new call cancels any indexing still
    /// in flight for the previous root. Runs after the project systems have seen the folder: in a
    /// Gradle project the whole-tree index below is only the stand-in until its sync has produced
    /// per-module sources (and is skipped when a cached model is applied straight away).
    func projectDidChange(root url: URL?) {
        projectGeneration += 1
        let generation = projectGeneration
        jdk.setProjectRoot(url)
        Task {
            await jdk.refreshCurrent()
            guard isCurrent(generation) else { return }
            await adoptResolvedJDKIfNeeded(minimumFeatureVersion: nil, generation: generation)
        }
        projectIndexingTask?.cancel()
        stubRefreshTask?.cancel()
        stubRefreshTask = nil
        generatedRefreshTask?.cancel()
        generatedRefreshTask = nil
        pendingStubRefresh = []
        projectRootURL = url
        clearTestIndex()
        jarSources = []
        clearSourceSetClasspath()
        refreshPlatformReleases()

        guard let url else {
            buildNameIndex(roots: [], generation: generation)
            projectSources = []
            Task { await publishSources() }
            refreshCompilerDiagnostics()
            return
        }

        // The new folder's sources are not indexed yet: say so now, so nothing judged against the
        // previous folder's sources (or none) reads as authoritative meanwhile.
        Task { await publishSources() }

        guard isJavaBuildActive else {
            indexWholeTree(at: url, generation: generation)
            refreshCompilerDiagnostics()
            return
        }

        // Off until a sync produces a model: a failed or declined sync must not flood files with
        // false "cannot find symbol" errors. Maven's read is free and arrives within moments, so
        // the whole tree waits for it; a read that never produces a model indexes the tree then.
        refreshCompilerDiagnostics()
        if gradle.isActive {
            if !gradle.isLoadingCachedModel {
                indexWholeTree(at: url, generation: generation)
            }
        } else if !maven.isLoadingModel && maven.model == nil {
            indexWholeTree(at: url, generation: generation)
        }
    }

    /// The window is closing: stop everything this project started, so a closed project leaves no
    /// indexing or `javac` configuration behind. Work still in flight sees a newer generation and
    /// does not publish. The shared stores and the shared JDK shard stay: other windows use them.
    func teardown() {
        projectGeneration += 1
        Task { [overlayService] in await overlayService.disconnect() }
        jdkIndexingTask?.cancel()
        jdkIndexingTask = nil
        platformTask?.cancel()
        platformTask = nil
        runningPlatformRun = nil
        projectIndexingTask?.cancel()
        projectIndexingTask = nil
        nameIndexTask?.cancel()
        nameIndexTask = nil
        referenceGraphTask?.cancel()
        referenceGraphTask = nil
        stubRefreshTask?.cancel()
        stubRefreshTask = nil
        generatedRefreshTask?.cancel()
        generatedRefreshTask = nil
        projectRootURL = nil
        // Turns `javac` off for this window and drops its configuration.
        refreshCompilerDiagnostics()
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == projectGeneration && !Task.isCancelled
    }

    /// Builds the identifier index for `roots` beside the stub pass. Replaces the previous set of
    /// roots; only files whose stamp changed are re-tokenized. The role index builds on the same
    /// triggers with the same incremental shape; a missing role shard falls back to the name
    /// index, so roles can only narrow, never lose candidates.
    private func buildNameIndex(roots: [URL], generation: Int) {
        nameIndexTask?.cancel()
        nameIndexRoots = roots.map(\.standardizedFileURL)
        let searchRoots = nameIndexRoots
        Task { [findUsagesProvider, callHierarchyProvider] in
            await findUsagesProvider.setProjectRoots(searchRoots)
            await callHierarchyProvider.setProjectRoots(searchRoots)
        }
        let renameRoots = nameIndexRoots
        Task { [renameProvider, refactoringProvider] in
            await renameProvider.setRoots(renameRoots)
            await refactoringProvider.setRoots(renameRoots)
        }
        let token = activity.begin(.javaUsages)
        nameIndexTask = Task { [nameIndex, roleIndex, activity] in
            defer { activity.end(token) }
            for await _ in await nameIndex.build(roots: roots) {
                guard isCurrent(generation) else { return }
            }
            for await _ in await roleIndex.build(roots: roots) {
                guard isCurrent(generation) else { return }
            }
            scheduleReferenceGraphSync()
        }
    }

    /// Applies a root delta to the name index: unchanged roots keep their loaded shards.
    private func updateNameIndex(plan: JavaGradleProjectModel.ApplyPlan, generation: Int) {
        nameIndexTask?.cancel()
        nameIndexRoots = plan.nameRoots.map(\.standardizedFileURL)
        let searchRoots = nameIndexRoots
        Task { [findUsagesProvider, callHierarchyProvider] in
            await findUsagesProvider.setProjectRoots(searchRoots)
            await callHierarchyProvider.setProjectRoots(searchRoots)
        }
        let renameRoots = nameIndexRoots
        Task { [renameProvider, refactoringProvider] in
            await renameProvider.setRoots(renameRoots)
            await refactoringProvider.setRoots(renameRoots)
        }
        let adding = plan.addedNameRoots
        let removing = plan.removedNameRoots
        let token = activity.begin(.javaUsages)
        nameIndexTask = Task { [nameIndex, roleIndex, activity] in
            defer { activity.end(token) }
            for await _ in await nameIndex.updateRoots(adding: adding, removing: removing) {
                guard isCurrent(generation) else { return }
            }
            for await _ in await roleIndex.updateRoots(adding: adding, removing: removing) {
                guard isCurrent(generation) else { return }
            }
            scheduleReferenceGraphSync()
        }
    }

    /// `.java` files changed on disk (from `IDEProjectWatcher`): update the identifier index for
    /// them and rebuild the stub shard of every source root that changed, bypassing the
    /// directory-mtime stamp (which does not move when a file is merely edited).
    /// Points the Spring model at the current build model (a no-op for a project without Spring).
    func refreshSpring() {
        let model = projectModel
        let hasBuild = isJavaBuildActive
        Task { [springIndexer, weak self] in
            if model == nil && !hasBuild { await springIndexer.reset() } else { await springIndexer.configure(model: model) }
            await self?.mirrorSpringModules()
        }
    }

    /// Copies the indexer's detected modules into the observable mirror the tool window's availability reads.
    func mirrorSpringModules() async {
        let modules = await springIndexer.modules
        if springModules != modules { springModules = modules }
    }

    /// Reads the project's sources again, so classes from a folder that was just excluded leave the
    /// indexes and ones from a folder that is back return.
    func excludedFoldersDidChange() {
        guard projectRootURL != nil, !nameIndexRoots.isEmpty else { return }
        let generation = projectGeneration
        // Stored usage answers were resolved against the old set of classes.
        noteModelChanged()
        buildNameIndex(roots: nameIndexRoots, generation: generation)
        pendingStubRefresh.formUnion(nameIndexRoots)
        refreshStubs(generation: generation)
        if let projectModel { reindexTests(model: projectModel) }
        Task { [springIndexer] in await springIndexer.rescan() }
        onInspectionConfigurationChanged?()
    }

    func filesDidChange(_ changed: [URL]) {
        // Spring re-reads Java sources and `application*` files whose size or date changed; inert without Spring.
        if changed.contains(where: { ["java", "properties", "yml", "yaml"].contains($0.pathExtension.lowercased()) }) {
            Task { [springIndexer] in await springIndexer.rescan() }
        }
        // Annotation-processor output is not a name-index root, so the per-root path below never
        // sees it. A build that did not go through Umbra (a terminal, another tool, `clean`)
        // rewrites or removes it all the same.
        if projectRootURL != nil, projectModel?.affectsGeneratedSources(changed) == true {
            scheduleGeneratedSourcesRefresh()
        }
        guard projectRootURL != nil, !nameIndexRoots.isEmpty else { return }
        // Extension-less paths may be directories that were added, removed or renamed.
        let urls = changed.filter { $0.pathExtension == "java" || $0.pathExtension.isEmpty }
        guard !urls.isEmpty else { return }
        let generation = projectGeneration
        Task { [nameIndex, roleIndex, referenceGraph] in
            let affected = await nameIndex.filesChanged(urls)
            let roleAffected = await roleIndex.filesChanged(urls)
            // Before anything is re-resolved: the changed files and the files that mention what they changed are no
            // longer trusted, so a search in the gap resolves them instead of reading answers that are out of date.
            if Self.referenceGraphEnabled {
                await referenceGraph.filesChanged(urls) { names, roots in
                    var files = Set<URL>()
                    for name in names { files.formUnion(await nameIndex.candidateFiles(containing: name, in: roots)) }
                    return Array(files)
                }
            }
            guard isCurrent(generation), !(affected.isEmpty && roleAffected.isEmpty) else { return }
            pendingStubRefresh.formUnion(affected)
            refreshStubs(generation: generation)
            scheduleReferenceGraphSync()
        }
    }

    private func refreshStubs(generation: Int) {
        guard stubRefreshTask == nil else { return }
        stubRefreshTask = Task { [paths, scheduler] in
            while isCurrent(generation), !pendingStubRefresh.isEmpty {
                let directories = pendingStubRefresh
                pendingStubRefresh = []
                let model = projectModel
                let targets: [(root: any JavaIndexableRoot, shardURL: URL)] = directories.map {
                    let excludes = model?.sourceExcludes(forDirectory: $0) ?? []
                    return (SourceRoot(directory: $0, excludes: excludes), paths.projectSourcesShard(for: $0))
                }
                for await _ in await scheduler.index(targets, force: true) {}
                guard isCurrent(generation) else { break }
                let refreshed = Set(targets.map(\.shardURL.path))
                let wholeTreeShard = projectRootURL.map { paths.projectSourcesShard(for: $0).path }
                let isSynced = hasSyncedJavaModel
                // Re-opening a refreshed shard decodes its whole string table, so the readers are
                // opened off the main actor and swapped in afterwards.
                let reopenPaths = Set(projectSources.compactMap { source -> String? in
                    let shardPath = source.shardPath.isEmpty && !isSynced ? wholeTreeShard : source.shardPath
                    guard let shardPath, refreshed.contains(shardPath) else { return nil }
                    return shardPath
                })
                let reopened = await Task.detached(priority: .userInitiated) {
                    var readers: [String: JavaIndexShardReader] = [:]
                    for path in reopenPaths {
                        readers[path] = try? JavaIndexShardReader(url: URL(fileURLWithPath: path))
                    }
                    return readers
                }.value
                guard isCurrent(generation) else { break }
                projectSources = projectSources.map { source in
                    let shardPath = source.shardPath.isEmpty && !isSynced ? wholeTreeShard : source.shardPath
                    guard let shardPath, let reader = reopened[shardPath] else { return source }
                    return JavaIndex.Source(precedence: source.precedence, reader: reader, shardPath: source.shardPath)
                }
                await publishSources()
            }
            stubRefreshTask = nil
        }
    }

    private static let indexingSourcesMessage = "Indexing project sources…"

    private func indexWholeTree(at url: URL, generation: Int) {
        buildNameIndex(roots: [url], generation: generation)
        let token = activity.begin(.javaSources)
        projectIndexingTask = Task { [paths, scheduler, activity] in
            defer { activity.end(token) }
            let root = SourceRoot(directory: url)
            let shardURL = paths.projectSourcesShard(for: url)
            if isCurrent(generation), status.message == nil {
                status.set(Self.indexingSourcesMessage)
            }
            for await _ in await scheduler.index([(root: root, shardURL: shardURL)]) {}
            guard isCurrent(generation) else { return }
            // A finished Gradle sync has already replaced these readers with per-module sources.
            if hasSyncedJavaModel {
                status.clear(Self.indexingSourcesMessage)
                return
            }
            // Opening a shard decodes its whole string table and name table, which takes long on a
            // large project, so it is opened off the main actor.
            let opened = await Task.detached(priority: .userInitiated) {
                try? JavaIndexShardReader(url: shardURL)
            }.value
            guard isCurrent(generation) else { return }
            if hasSyncedJavaModel {
                status.clear(Self.indexingSourcesMessage)
                return
            }
            if let reader = opened {
                // No shard path: this whole-tree fallback is only published while completion is
                // unscoped. A finished sync replaces it with per-source-set readers.
                projectSources = [.init(precedence: 1, reader: reader)]
                projectSourcesGeneration = generation
            }
            status.clear(Self.indexingSourcesMessage)
            await publishSources()
        }
    }

    // MARK: - The Gradle model

    private func applyGradleModel(
        _ model: JavaGradleProjectModel,
        previousModel: JavaGradleProjectModel?,
        generation: Int,
        logToConsole: Bool
    ) async {
        noteModelChanged()
        // The inspections take the new module scopes before any suspension, while `projectModel`
        // already names the new model: a pass that runs during the apply then reads as pending (its
        // required shards are missing) instead of judging the file against the old/unscoped
        // platform, which would report valid release-8 classes such as JAXB as missing.
        await inspectionService.setSourceSetClasspath(model, indexPaths: paths)
        // Sources and dependencies count as building until this model's readers are published.
        let sourcesToken = activity.begin(.javaSources)
        var dependenciesToken: IDEIndexActivity.Token?
        defer {
            activity.end(sourcesToken)
            if let dependenciesToken { activity.end(dependenciesToken) }
        }
        await adoptLanguageLevelIfNeeded(model.maxLanguageLevel, generation: generation)
        guard isCurrent(generation) else { return }

        let diff = JavaGradleProjectModel.diff(old: previousModel, new: model)
        let sourceTargets = model.sourceIndexTargets(paths: paths)
        let jarTargets = model.jarIndexTargets(paths: paths)
        if !jarTargets.isEmpty { dependenciesToken = activity.begin(.javaDependencies) }
        let shouldFullRebuild = previousModel == nil
            || diff.shouldForceFullRebuild(totalSourceRoots: sourceTargets.count, totalJars: jarTargets.count)

        let nameIndexPlan = JavaGradleProjectModel.applyPlan(
            for: model,
            paths: paths,
            loadedShardPaths: shouldFullRebuild ? [] : Set((projectSources + jarSources).map(\.shardPath).filter { !$0.isEmpty }),
            loadedNameRoots: shouldFullRebuild ? [] : Set(nameIndexRoots.map(\.path))
        )
        if shouldFullRebuild {
            buildNameIndex(roots: nameIndexPlan.nameRoots, generation: generation)
            await indexAllTargets(sourceTargets + jarTargets, model: model, generation: generation, logToConsole: logToConsole)
        } else if !diff.isEmpty {
            updateNameIndex(plan: nameIndexPlan, generation: generation)
            for directory in diff.removedSourceDirectories {
                try? FileManager.default.removeItem(at: paths.projectSourcesShard(for: directory))
            }
            for jar in diff.removedJars {
                try? FileManager.default.removeItem(at: paths.jarShard(jar))
                await shardHub.invalidate(paths.jarShard(jar))
            }
            let reindexDirs = diff.addedSourceDirectories + diff.changedSourceDirectories
            let reindexSources = reindexDirs.map { directory in
                (SourceRoot(directory: directory) as any JavaIndexableRoot, paths.projectSourcesShard(for: directory))
            }
            let reindexJars = diff.addedJars.map { jar in
                (JarRoot(jarURL: jar, languageLevel: model.maxLanguageLevel ?? Int.max) as any JavaIndexableRoot, paths.jarShard(jar))
            }
            // `indexAllTargets` publishes readers for every model target, not just the reindexed ones.
            await indexAllTargets(reindexSources + reindexJars, model: model, generation: generation, logToConsole: logToConsole)
        } else {
            updateNameIndex(plan: nameIndexPlan, generation: generation)
        }

        guard isCurrent(generation) else { return }
        if status.message?.hasPrefix("Indexing dependencies…") == true {
            status.message = nil
        }
        projectSourcesGeneration = generation
        await publishSources()
        await completionProvider.setSourceSetClasspath(model, indexPaths: paths)
        await navigationProvider.setSourceSetClasspath(model, indexPaths: paths)
        await findUsagesProvider.setSourceSetClasspath(model, indexPaths: paths)
        await codeActionProvider.setSourceSetClasspath(model, indexPaths: paths)
        await hoverProvider.setSourceSetClasspath(model, indexPaths: paths)
        await hierarchyProvider.setSourceSetClasspath(model, indexPaths: paths)
        await callHierarchyProvider.setSourceSetClasspath(model, indexPaths: paths)
        await inlayHintProvider.setSourceSetClasspath(model, indexPaths: paths)
        await codeVisionProvider.setSourceSetClasspath(model, indexPaths: paths)
        await lineMarkerProvider.setSourceSetClasspath(model, indexPaths: paths)
        await inspectionService.setSourceSetClasspath(model, indexPaths: paths)
        reindexTests(model: model)
        refreshPlatformReleases()
        refreshCompilerDiagnostics()
    }

    private func indexAllTargets(
        _ targets: [(root: any JavaIndexableRoot, shardURL: URL)],
        model: JavaGradleProjectModel,
        generation: Int,
        logToConsole: Bool
    ) async {
        let totalTargets = targets.count
        if logToConsole {
            appendBuildNote("Indexing \(model.classpathJars.count) dependencies…")
        }
        var completedTargets = 0
        // A dependency-heavy project reports two events per JAR, sometimes hundreds a second.
        // Every write to the Gradle console / status message re-renders their views, so collect
        // them and publish at most every 100 ms.
        var pendingNotes: [String] = []
        var pendingStatus: String?
        var lastFlush = ContinuousClock.now
        func flush() {
            appendBuildNotes(pendingNotes)
            pendingNotes.removeAll(keepingCapacity: true)
            if let message = pendingStatus {
                status.message = message
                pendingStatus = nil
            }
            lastFlush = .now
        }
        func handle(_ progress: JavaIndexScheduler.Progress) {
            switch progress {
            case .allFinished:
                return
            case .rootStarted(let id):
                if logToConsole {
                    pendingNotes.append("Indexing \(Self.shortRootName(id))…")
                }
                if logToConsole, totalTargets > 0 {
                    pendingStatus = "Indexing dependencies… (\(completedTargets)/\(totalTargets)): \(Self.shortRootName(id))"
                }
            case .rootSkipped(let id, let reason):
                completedTargets += 1
                if logToConsole {
                    pendingNotes.append("Skipped \(Self.shortRootName(id)) (\(reason))")
                }
            case .rootFinished(let id, let classCount):
                completedTargets += 1
                if logToConsole {
                    pendingNotes.append("Indexed \(Self.shortRootName(id)) (\(classCount) classes)")
                }
            case .rootFailed(let id, let message):
                completedTargets += 1
                if logToConsole {
                    pendingNotes.append("Failed to index \(Self.shortRootName(id)): \(message)")
                }
            }
            if logToConsole, totalTargets > 0, !progress.isRootStarted {
                pendingStatus = "Indexing dependencies… (\(completedTargets)/\(totalTargets))"
            }
            if ContinuousClock.now - lastFlush >= .milliseconds(100) {
                flush()
            }
        }
        // Project sources are this window's own. Dependency jars go through the shared hub: one
        // indexing run per jar across windows, and the same parsed reader for all of them.
        let projectTargets = targets.filter { !($0.root is JarRoot) }
        let jarTargets = targets.filter { $0.root is JarRoot }
        for await progress in await scheduler.index(projectTargets) {
            guard isCurrent(generation) else { return }
            handle(progress)
        }
        for await progress in await shardHub.indexJars(jarTargets) {
            guard isCurrent(generation) else { return }
            handle(progress)
        }
        guard isCurrent(generation) else { return }
        flush()

        // Opening a shard decodes its whole string table. Project shards are opened here, off the
        // main actor; jar readers come from the hub, which parses only the ones no window (or
        // earlier sync) already holds.
        let paths = paths
        let modelJarTargets = model.jarIndexTargets(paths: paths)
        async let projectReaders = Task.detached(priority: .userInitiated) {
            model.sourceIndexTargets(paths: paths).compactMap { target -> JavaIndex.Source? in
                guard let reader = try? JavaIndexShardReader(url: target.shardURL) else { return nil }
                return JavaIndex.Source(precedence: 1, reader: reader, shardPath: target.shardURL.path)
            }
        }.value
        let jarReaders = await shardHub.readers(for: modelJarTargets)
        let loaded = (
            await projectReaders,
            modelJarTargets.compactMap { target -> JavaIndex.Source? in
                jarReaders[target.shardURL].map {
                    JavaIndex.Source(precedence: 2, reader: $0, shardPath: target.shardURL.path)
                }
            }
        )
        guard isCurrent(generation) else { return }
        projectSources = loaded.0
        jarSources = loaded.1
    }

    /// A burst of writes under a generated directory (a build runs for seconds) becomes one look
    /// at the end of it.
    private func scheduleGeneratedSourcesRefresh() {
        generatedRefreshTask?.cancel()
        let generation = projectGeneration
        generatedRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.isCurrent(generation) else { return }
            self.refreshGeneratedSources()
        }
    }

    /// After a build, or whenever the files under a generated directory moved, annotation
    /// processors may have written, rewritten or removed sources there. A generated root is stamped
    /// by what it holds (`SourceRoot.stamp`), so the scheduler re-reads exactly the roots that
    /// changed and skips the rest; nothing is deleted first, and nothing is published when nothing
    /// changed. The targets are worked out now: a first build creates directories that did not exist
    /// when the model was read, and a clean removes them, which drops their shard from the sources.
    func refreshGeneratedSources() {
        guard let model = projectModel else { return }
        let generation = projectGeneration
        Task { [paths, scheduler] in
            let all = model.sourceIndexTargets(paths: paths)
            let generated = all.filter { ($0.root as? SourceRoot)?.isGenerated == true }
            // A cleaned directory has no root left to re-read, but its shard is still published.
            let declared = Set(model.declaredGeneratedSourceDirectories.map { paths.projectSourcesShard(for: $0).path })
            let wanted = Set(all.map(\.shardURL.path))
            var reindexed = false
            for await event in await scheduler.index(generated) {
                if case .rootFinished = event { reindexed = true }
            }
            let removed = projectSources.contains { declared.contains($0.shardPath) && !wanted.contains($0.shardPath) }
            guard reindexed || removed else { return }
            let sources = await Task.detached(priority: .userInitiated) {
                all.compactMap { target -> JavaIndex.Source? in
                    guard let reader = try? JavaIndexShardReader(url: target.shardURL) else { return nil }
                    return JavaIndex.Source(precedence: 1, reader: reader, shardPath: target.shardURL.path)
                }
            }.value
            guard isCurrent(generation) else { return }
            projectSources = sources
            await publishSources()
        }
    }

    /// Re-indexes the JDK only when the JDK now in effect (the project's choice, or the one its
    /// language level selects) is a different installation than the one already indexed (or in
    /// flight).
    private func adoptLanguageLevelIfNeeded(_ maxLevel: Int?, generation: Int) async {
        await jdk.refreshCurrent()
        guard isCurrent(generation) else { return }
        guard maxLevel != nil || jdk.current?.source != .automatic else { return }
        await adoptResolvedJDKIfNeeded(minimumFeatureVersion: maxLevel, generation: generation)
    }

    private func adoptResolvedJDKIfNeeded(minimumFeatureVersion: Int?, generation: Int) async {
        let resolution = await jdk.resolve(minimumFeatureVersion: minimumFeatureVersion)
        guard isCurrent(generation) else { return }
        guard let selectedPath = resolution?.installation.home.resolvingSymlinksInPath().path,
              selectedPath != (pendingJDKHomePath ?? indexedJDKHomePath) else { return }
        indexJDK(minimumFeatureVersion: minimumFeatureVersion)
    }

    /// The user chose another JDK (or removed the one in use): re-index against it, re-check open
    /// files with its `javac`, and let the Gradle project re-sync when Gradle would launch on a
    /// different JDK.
    private func jdkSelectionChanged() {
        let generation = projectGeneration
        let level = projectModel?.maxLanguageLevel
        Task {
            await jdk.refreshCurrent()
            guard isCurrent(generation) else { return }
            await adoptResolvedJDKIfNeeded(minimumFeatureVersion: level, generation: generation)
            guard isCurrent(generation) else { return }
            refreshCompilerDiagnostics()
            await gradle.jdkSelectionChanged()
            await maven.jdkSelectionChanged()
        }
    }

    private func appendBuildNote(_ text: String) {
        if gradle.isActive { gradle.appendConsoleNote(text) }
        else if maven.isActive { maven.appendConsoleNote(text) }
    }

    private func appendBuildNotes(_ notes: [String]) {
        if gradle.isActive { gradle.appendConsoleNotes(notes) }
        else if maven.isActive { maven.appendConsoleNotes(notes) }
    }

    private func indexJDK(minimumFeatureVersion: Int?) {
        jdkIndexingTask?.cancel()
        pendingJDKHomePath = nil
        // Only when JDK indexing is triggered mid-sync (a Gradle project's language level needing a
        // different installation than the one already indexed) is it meaningful to narrate into
        // *this* sync's console; the independent bootstrap-time index has no sync to narrate into.
        let noteToConsole = gradle.syncState.isSyncing || maven.syncState.isSyncing
        jdkIndexingTask = Task { [paths, shardHub] in
            // Resolving does synchronous filesystem/process work (java_home -X, walking
            // ~/Library/Java/JavaVirtualMachines); `IDEJDKSelection` hops it off the main actor so
            // it can't stall the UI during app launch.
            let installation = await jdk.resolve(minimumFeatureVersion: minimumFeatureVersion)?.installation
            guard !Task.isCancelled else { return }
            guard let installation else {
                return
            }
            let homePath = installation.home.resolvingSymlinksInPath().path
            pendingJDKHomePath = homePath
            // Opens ct.sym's directory, so off the main actor.
            let (root, kind) = await Task.detached(priority: .utility) { JDKIndexRoot.make(for: installation) }.value
            guard !Task.isCancelled else { return }
            let shardURL = paths.jdkShard(installation, kind: kind)
            let message = "Indexing JDK \(installation.featureVersion)…"
            if status.message == nil {
                status.set(message)
            }
            if noteToConsole {
                appendBuildNote(message)
            }
            // Shared with every other window: one indexing run and one parsed shard per JDK. Only
            // the window that starts the run hears its progress.
            let reader = await shardHub.shard(for: root, at: shardURL) { [weak self = self] progress in
                guard let self, noteToConsole, !Task.isCancelled else { return }
                switch progress {
                case .rootFinished(let id, let classCount):
                    self.appendBuildNote("Indexed \(Self.shortRootName(id)) (\(classCount) classes)")
                case .rootSkipped(let id, let reason):
                    self.appendBuildNote("Skipped \(Self.shortRootName(id)) (\(reason))")
                case .rootFailed(let id, let failureMessage):
                    self.appendBuildNote("Failed to index \(Self.shortRootName(id)): \(failureMessage)")
                case .rootStarted, .allFinished:
                    break
                }
            }
            guard !Task.isCancelled else { return }
            pendingJDKHomePath = nil
            status.clear(message)
            // A JDK that yields no classes must not replace one that works: with no `java.lang`
            // every `String` is unresolved.
            guard let reader, !reader.allQualifiedNames.isEmpty || jdkReader == nil else {
                if noteToConsole {
                    appendBuildNote("JDK \(installation.featureVersion) produced no classes; keeping the JDK already indexed")
                }
                return
            }
            let isReplacement = jdkReader != nil
            jdkReader = reader
            indexedJDKHomePath = homePath
            indexedJDK = installation
            // Release platforms read from another JDK's `ct.sym` go with it; the new JDK's are
            // indexed below, and their modules wait meanwhile.
            if platformJDKKey != installation.cacheKey {
                platformTask?.cancel()
                platformReaders = [:]
                unavailablePlatformReleases = []
                platformJDKKey = installation.cacheKey
            }
            // Publishing moves the index's sources version, which makes every inspection result
            // judged against the previous JDK stale and re-checks the open files once
            // (`onIndexSourcesPublished`). A second, forced re-analysis here only repeated it.
            await publishSources()
            if isReplacement {
                // `javac` and the language level follow the new JDK; a level change re-analyses
                // through `refreshInspectionLanguageLevel`.
                refreshCompilerDiagnostics()
            }
            refreshPlatformReleases()
        }
    }

    /// Brings the release platforms in line with the current model and JDK: drops the releases no
    /// module asks for any more, and indexes the missing ones from the JDK's `ct.sym` (shared
    /// across windows through `shardHub`, one release at a time, off the main actor). A result
    /// for a JDK or model that has moved on meanwhile is dropped, never published over the newer
    /// state; a release the JDK cannot provide is recorded and its modules stay pending.
    private func refreshPlatformReleases() {
        guard let installation = indexedJDK, jdkReader != nil else { return }
        let key = installation.cacheKey
        let wanted = (projectModel?.platformReleases ?? []).subtracting([installation.featureVersion])
        let dropped = Set(platformReaders.keys).subtracting(wanted)
        for release in dropped { platformReaders[release] = nil }
        unavailablePlatformReleases.formIntersection(wanted)
        if !dropped.isEmpty { Task { await publishSources() } }
        let missing = wanted.subtracting(platformReaders.keys).subtracting(unavailablePlatformReleases)
        guard !missing.isEmpty else { return }
        platformTask?.cancel()
        platformRun += 1
        let run = platformRun
        runningPlatformRun = run
        platformTask = Task { [paths, shardHub] in
            defer { if runningPlatformRun == run { runningPlatformRun = nil } }
            for release in missing.sorted() {
                guard !Task.isCancelled, platformJDKKey == key else { return }
                // Opens ct.sym's central directory, so off the main actor.
                let made = await Task.detached(priority: .utility) { JDKPlatformRoot.make(for: installation, release: release) }.value
                guard !Task.isCancelled, platformJDKKey == key else { return }
                guard let made else {
                    unavailablePlatformReleases.insert(release)
                    appendBuildNote("\(installation.displayName) has no Java \(release) API signatures; modules on --release \(release) are not checked for missing classes")
                    onIndexSourcesPublished?()
                    continue
                }
                let message = "Indexing Java \(release) API…"
                if status.message == nil { status.set(message) }
                let reader = await shardHub.shard(for: made.root, at: paths.jdkShard(installation, kind: made.kind))
                status.clear(message)
                guard !Task.isCancelled, platformJDKKey == key else { return }
                // An empty or failed read is not a platform: publishing it would make every class
                // of that release missing. Left out, the release stays required and pending.
                guard let reader, !reader.allQualifiedNames.isEmpty else { continue }
                guard (projectModel?.platformReleases ?? []).contains(release) else { continue }
                platformReaders[release] = reader
                await publishSources()
            }
        }
    }

    /// Short, human-readable form of a `JavaIndexableRoot.id` for the console/status bar -- strips
    /// the `"jar-"`/`"source-"` prefix `JarRoot`/`SourceRoot` use for shard-naming and keys, and
    /// collapses the remaining path to its last component instead of showing a full filesystem path.
    private static func shortRootName(_ id: String) -> String {
        for prefix in ["jar-", "source-"] where id.hasPrefix(prefix) {
            return (String(id.dropFirst(prefix.count)) as NSString).lastPathComponent
        }
        return id
    }

    private func publishSources() async {
        var sources: [JavaIndex.Source] = []
        if let jdkReader {
            // The JDK's own platform is the default: the one a module without a `--release` (or
            // with the JDK's own) and a file outside every module resolve against.
            if let indexedJDK {
                sources.append(.init(
                    precedence: 3, reader: jdkReader,
                    shardPath: JavaPlatformScope.token(release: indexedJDK.featureVersion), isDefaultPlatform: true))
            } else {
                sources.append(.init(precedence: 3, reader: jdkReader))
            }
            for (release, reader) in platformReaders.sorted(by: { $0.key < $1.key }) where release != indexedJDK?.featureVersion {
                sources.append(.init(precedence: 3, reader: reader, shardPath: JavaPlatformScope.token(release: release)))
            }
        }
        sources.append(contentsOf: projectSources)
        sources.append(contentsOf: jarSources)
        await javaIndex.setSources(sources, classpathComplete: isClasspathComplete)
        noteClasspathInputs()
        noteCompilerDependenciesIfChanged()
        if let indexedJDKHomePath {
            await navigationProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await findUsagesProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await codeVisionProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await hoverProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await hierarchyProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await callHierarchyProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await renameProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
            await refactoringProvider.setJDKHome(URL(fileURLWithPath: indexedJDKHomePath))
        }
        onIndexSourcesPublished?()
    }

    private func clearSourceSetClasspath() {
        Task {
            await completionProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await navigationProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await findUsagesProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await codeActionProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await hoverProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await hierarchyProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await callHierarchyProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await inlayHintProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await codeVisionProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await lineMarkerProvider.setSourceSetClasspath(nil, indexPaths: paths)
            await inspectionService.setSourceSetClasspath(nil, indexPaths: paths)
        }
    }
}

// MARK: - Gradle model consumer

extension IDEJavaSupport: IDEJavaModelConsumer {
    func javaModelDidChange(_: JavaGradleProjectModel?) {
        // The active build's model, not the argument: a Maven clear while Gradle owns the folder
        // must not wipe Gradle's model.
        let published = projectModel
        Task { [renameProvider, refactoringProvider, testIndex] in
            await renameProvider.setGradleModel(published)
            await refactoringProvider.setGradleModel(published)
            await testIndex.setGradleModel(published)
        }
    }

    func javaModelApplied(_ model: JavaGradleProjectModel, previous: JavaGradleProjectModel?, logToConsole: Bool) async {
        await applyGradleModel(model, previousModel: previous, generation: projectGeneration, logToConsole: logToConsole)
    }

    func javaCachedModelUnavailable() {
        guard let url = projectRootURL, gradle.isActive, projectModel == nil else { return }
        indexWholeTree(at: url, generation: projectGeneration)
    }

    func javaModelRemoved() {
        clearSourceSetClasspath()
        // Without a model the dependency jars are unknown again.
        Task { await publishSources() }
    }

    func buildSucceeded() {
        refreshGeneratedSources()
        recheckOpenJavaDocumentsAfterDependencyChange()
    }
}

/// The last overlay declarations version the window re-checked for.
private actor OverlayDeclarationWatch {
    private var seen = 0
    func moved(to version: Int) -> Bool {
        guard version != seen else { return false }
        seen = version
        return true
    }
}

private extension JavaIndexScheduler.Progress {
    var isRootStarted: Bool {
        if case .rootStarted = self {
            return true
        }
        return false
    }
}

/// Keeps the reference graph (`referenceGraph`) in step with the project: syncs it when the project's sources have
/// settled, and throws its answers away when what they were resolved against changes.
extension IDEJavaSupport {
    /// The compiler's results depend on more than the edited file: the JDK, the project model's
    /// jars, the project's own source readers and whether generated outputs were refreshed. When
    /// any of those move, cached `javac` results are stale; recompile the open files so an error
    /// in one clears when the declaration it calls into is fixed or a build fills in generated code.
    private func noteCompilerDependenciesIfChanged() {
        let fingerprint = compilerDependencyFingerprintValue()
        let previous = compilerDependencyFingerprint
        compilerDependencyFingerprint = fingerprint
        guard let previous, previous != fingerprint else { return }
        recheckOpenJavaDocumentsAfterDependencyChange()
    }

    private func compilerDependencyFingerprintValue() -> Int {
        var hasher = Hasher()
        hasher.combine(isClasspathComplete)
        if let jdkReader { hasher.combine(ObjectIdentifier(jdkReader)) }
        for (release, reader) in platformReaders.sorted(by: { $0.key < $1.key }) {
            hasher.combine(release)
            hasher.combine(ObjectIdentifier(reader))
        }
        for source in jarSources {
            hasher.combine(source.shardPath)
            hasher.combine(ObjectIdentifier(source.reader))
        }
        for source in projectSources {
            hasher.combine(source.shardPath)
            hasher.combine(ObjectIdentifier(source.reader))
        }
        return hasher.finalize()
    }

    /// Rechecks open Java files after a dependency, model or generated-source change. Bumps the
    /// compiler's dependency epoch first so results computed against the old inputs are stale,
    /// then forces the compiler and the project-wide inspections.
    func recheckOpenJavaDocumentsAfterDependencyChange() {
        guard let documents = openJavaDocuments?(), !documents.isEmpty else { return }
        Task { [compilerDiagnostics, inspectionService] in
            await compilerDiagnostics.noteDependenciesChanged()
            for document in documents {
                await compilerDiagnostics.compileNow(document, force: true)
                await inspectionService.analyzeNow(document, force: true)
                await inspectionService.runProjectInspections(for: document)
            }
        }
    }

    /// The classpath inputs of the index changed (the JDK, a platform, the dependency jars, whether the classpath is
    /// complete): every stored answer was resolved against the old ones.
    func noteClasspathInputs() {
        guard Self.referenceGraphEnabled else { return }
        let fingerprint = classpathFingerprintValue()
        if let previous = classpathFingerprint, previous != fingerprint {
            Task { [referenceGraph] in await referenceGraph.invalidateAll() }
        }
        classpathFingerprint = fingerprint
        scheduleReferenceGraphSync()
    }

    private func classpathFingerprintValue() -> Int {
        var hasher = Hasher()
        hasher.combine(isClasspathComplete)
        if let jdkReader { hasher.combine(ObjectIdentifier(jdkReader)) }
        for (release, reader) in platformReaders.sorted(by: { $0.key < $1.key }) {
            hasher.combine(release)
            hasher.combine(ObjectIdentifier(reader))
        }
        for source in jarSources {
            hasher.combine(source.shardPath)
            hasher.combine(ObjectIdentifier(source.reader))
        }
        return hasher.finalize()
    }

    /// The Gradle model changed what each module sees.
    func noteModelChanged() {
        guard Self.referenceGraphEnabled else { return }
        Task { [referenceGraph] in await referenceGraph.invalidateAll() }
        scheduleReferenceGraphSync()
    }

    /// Syncs the graph after a pause. It resolves against the index, so it waits for the stub shards to catch up with
    /// the files that changed, and only runs when the index can tell a missing class from an unloaded one: a sync
    /// against an incomplete classpath would store answers that lack resolutions and then trust them.
    func scheduleReferenceGraphSync() {
        guard Self.referenceGraphEnabled, projectRootURL != nil else { return }
        referenceGraphTask?.cancel()
        let generation = projectGeneration
        referenceGraphTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.syncReferenceGraph(generation: generation)
        }
    }

    private func syncReferenceGraph(generation: Int) async {
        if let refresh = stubRefreshTask { await refresh.value }
        guard isCurrent(generation), !Task.isCancelled, await javaIndex.canProveAbsence else { return }
        let roots = nameIndexRoots
        guard !roots.isEmpty else { return }
        await referenceGraph.attach(roots: roots)
        // No open-buffer reader: the graph stores what is on disk, and resolving against unsaved text would store
        // answers for text that is not the file.
        let environment = JavaReferenceEnvironment(
            index: javaIndex, jdkHome: indexedJDKHomePath.map { URL(fileURLWithPath: $0) }, cacheRoot: paths.root,
            gradleModel: projectModel, indexPaths: projectModel == nil ? nil : paths)
        let names = nameIndex
        var leftDirty = 0
        for root in roots {
            guard isCurrent(generation), !Task.isCancelled else { return }
            let report = await referenceGraph.sync(root: root, environment: environment) { identifiers, searchRoots in
                var files = Set<URL>()
                for identifier in identifiers { files.formUnion(await names.candidateFiles(containing: identifier, in: searchRoots)) }
                return Array(files)
            }
            leftDirty += report.leftDirty
        }
        // Dependents past the eager limit were left dirty (answered on demand meanwhile): finish them later.
        if leftDirty > 0, isCurrent(generation), !Task.isCancelled { scheduleReferenceGraphSync() }
    }
}
