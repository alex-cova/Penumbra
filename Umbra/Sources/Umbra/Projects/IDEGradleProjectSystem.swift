import Foundation
import JavaIntelligence
import Observation
import SwiftUI

/// What the Gradle project system tells the code that indexes the project's Java when the model
/// changes. `IDEJavaSupport` implements it; the Gradle system holds it weakly. It is the one place the
/// two know each other: Gradle produces the module and dependency model, Java indexes it.
@MainActor
protocol IDEJavaModelConsumer: AnyObject {
    /// The model was set or cleared (a new folder, a sync, a failed sync). The argument is the
    /// model that just changed. The consumer publishes whichever Java build is active.
    func javaModelDidChange(_ model: JavaGradleProjectModel?)
    /// A sync (or the cached model) produced `model`: index its source sets and dependencies. Called
    /// before the sync state becomes `.synced`.
    func javaModelApplied(_ model: JavaGradleProjectModel, previous: JavaGradleProjectModel?, logToConsole: Bool) async
    /// A cache file looked usable, so the whole-tree index was skipped, and the fingerprint then
    /// rejected it. Index sources the ordinary way.
    func javaCachedModelUnavailable()
    /// A sync failed or the folder changed: drop what was derived from the model.
    func javaModelRemoved()
    /// A build ended with exit code 0; annotation processors may have written generated sources.
    func buildSucceeded()
}

/// How a Gradle task run ended, for a caller that awaits it. Every path of
/// `IDEGradleProjectSystem.runGradleTasks` reports exactly one.
enum IDEGradleRunOutcome: Sendable {
    case finished(GradleCommandResult)
    case timedOut(partial: GradleCommandResult)
    case cancelled(partial: GradleCommandResult?)
    /// Nothing ran: not a Gradle project, busy, or the user declined to trust it.
    case notStarted(String)
    case failed(String)
}

extension IDEBottomPanelTab {
    /// The Gradle sync and task console.
    static let gradle = IDEBottomPanelTab("gradle")
}

/// Gradle as a project system: detects a Gradle folder, syncs its module and dependency model through
/// `GradleCommandRunner` (after the trust prompt), keeps the Gradle console, runs tasks, watches the
/// build files and shows the Gradle tool window. Split out of `IDEJavaSupport`, which indexes the
/// model it produces (`IDEJavaModelConsumer`).
///
/// A sync is silent when it only refreshes a cached model (nothing is announced, the console says so),
/// and every other sync tells the host how it ended (`environment.syncFinished`). A reload of the same
/// root cancels the previous task without changing the generation; a new root bumps it, so an
/// in-flight sync for the previous folder cannot publish over the new one.
@MainActor
@Observable
final class IDEGradleProjectSystem: IDEProjectSystem {
    let id = "gradle"
    let displayName = "Gradle"
    var consoleTab: IDEBottomPanelTab? { .gradle }
    @ObservationIgnored var environment = IDEProjectEnvironment()

    private(set) var syncState: IDEProjectSyncState = .notDetected
    /// Last successful project model. Used to pick `:app:run` versus `run` for the play button.
    private(set) var model: JavaGradleProjectModel? {
        didSet {
            if oldValue == nil, model == nil { return }
            onModelChanged?(model)
            consumer?.javaModelDidChange(model)
        }
    }
    /// Called whenever a sync sets or clears ``model`` (the Go to File index labels files with their module).
    @ObservationIgnored var onModelChanged: (@MainActor (JavaGradleProjectModel?) -> Void)?
    /// Live output of the most recent (or in-progress) sync or task run -- backs the "Gradle" console
    /// tab in the bottom panel. Reset at the start of every sync.
    private(set) var console = IDEProjectConsoleLog() {
        didSet { consoleStatus.follow(console) }
    }
    let consoleStatus = IDEProjectConsoleStatus()
    /// Set when the content of a Gradle build file differs from what the last sync (or the project
    /// open) saw, outside of a sync. A save of an unchanged file, `touch` and attribute writes don't
    /// count, and reverting an edit clears it. Cleared by Reload or Dismiss.
    private(set) var hasConfigurationChanges = false
    /// Relative paths of build files that differ from the baseline, when ``hasConfigurationChanges``.
    var changedConfigurationFilePaths: [String] { changedBuildFiles.sorted() }
    /// True while a user-triggered Gradle task (from the sidebar or elsewhere) is running.
    private(set) var isRunningTasks = false
    private var isDrainingTask = false
    @ObservationIgnored private var taskCancelledAt: Date?
    private(set) var runningTasks: [String] = []
    /// A cached model is being read or applied instead of the whole-tree index. Set before
    /// `languages.projectDidChange` returns, cleared once the model is installed or the cache misses,
    /// so the stand-in index does not start and then get thrown away.
    @ObservationIgnored private(set) var isLoadingCachedModel = false

    @ObservationIgnored weak var consumer: (any IDEJavaModelConsumer)?

    private let jdk: IDEJDKSelection
    private let status: IDEProjectStatus
    @ObservationIgnored private let trustStore: ProjectTrustStore
    @ObservationIgnored private let modelCache: GradleProjectModelCache
    @ObservationIgnored private let runner: GradleCommandRunner
    @ObservationIgnored private let extractor: GradleProjectModelExtractor
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    /// The fingerprint walk and model decode for a reopen. Cancelled when the folder changes, so a
    /// stale cache cannot publish over the next project.
    @ObservationIgnored private var cacheLoadTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var projectRootURL: URL?
    /// Bumped on every `projectDidChange` so an in-flight sync for the previous folder cannot publish
    /// over the new one. Distinct from `Task.isCancelled`: a reload of the *same* root cancels the
    /// previous task without changing the generation.
    @ObservationIgnored private var projectGeneration = 0
    /// Home of the JDK the last Gradle sync launched on, so a JDK change only re-syncs when Gradle
    /// would launch on a different one.
    @ObservationIgnored private var javaHomePath: String?
    /// A lower JDK a sync fell back to after Gradle refused the automatic pick, and the key
    /// (project root + wrapper version) it belongs to. In-memory only: a new window may pay one
    /// failed launch again rather than trusting a stale remembered home forever.
    @ObservationIgnored private var rememberedGradleHome: URL?
    @ObservationIgnored private var rememberedGradleFeatureVersion: Int?
    @ObservationIgnored private var rememberedGradleKey: String?
    /// True from the moment a sync task is scheduled until it finishes, including the trust prompt.
    /// Build-file events in that window are dropped so the save that triggered a reload doesn't
    /// immediately raise the banner again.
    @ObservationIgnored private var syncInFlight = false
    /// Whether ``filesDidChange(_:)`` compares build files: the open folder is a Gradle project.
    @ObservationIgnored private var watchesBuildFiles = false
    /// The build files as the last sync, project open or Dismiss saw them. `nil` while it is being
    /// read; events in that window are skipped, because the snapshot is taken after them.
    @ObservationIgnored private var buildFileBaseline: GradleBuildFileSnapshot?
    /// Relative paths of the build files that differ from `buildFileBaseline`.
    @ObservationIgnored private var changedBuildFiles: Set<String> = []
    /// Bumped whenever the baseline is reset or dropped, so a read or a comparison that was in flight
    /// for the old one doesn't publish.
    @ObservationIgnored private var baselineGeneration = 0
    @ObservationIgnored private var dependencyGraphCache: [String: (fingerprint: GradleBuildFingerprint, graph: GradleDependencyGraph)] = [:]

    /// The trust store is the app's shared one by default, so every window sees the same Gradle trust
    /// decisions.
    init(
        jdk: IDEJDKSelection,
        status: IDEProjectStatus,
        trustStore: ProjectTrustStore = IDESharedServices.shared.gradleTrust,
        modelCacheRoot: URL = IDEGradleProjectSystem.defaultModelCacheRoot
    ) {
        self.jdk = jdk
        self.status = status
        self.trustStore = trustStore
        modelCache = GradleProjectModelCache(cacheRoot: modelCacheRoot)
        let runner = GradleCommandRunner(trustStore: trustStore)
        self.runner = runner
        extractor = GradleProjectModelExtractor(runner: runner)
    }

    /// `~/Library/Application Support/com.umbra.editor/gradle-trust.json`, alongside
    /// `IDESessionStore`'s `session.json`. Deliberately not under `JavaIndexPaths.default().root`
    /// (Caches, versioned by shard format) -- trust decisions shouldn't reset on a format bump.
    static var defaultTrustStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("gradle-trust.json")
    }

    static var defaultModelCacheRoot: URL {
        GradleProjectModelCache.defaultCacheRoot(bundleIdentifier: "com.umbra.editor")
    }

    // MARK: - State

    var isActive: Bool {
        if case .notDetected = syncState { return false }
        return projectRootURL != nil
    }

    var isBusy: Bool { syncState.isSyncing || isRunningTasks || isDrainingTask }

    /// The windows's Gradle project root, for callers that build a request against it.
    var rootURL: URL? { projectRootURL }

    var isTrusted: Bool {
        projectRootURL.map { trustStore.isTrusted($0) } ?? false
    }

    var tasks: [IDEProjectTask] {
        (model?.subprojects ?? []).flatMap { subproject in
            subproject.tasks.map {
                IDEProjectTask(path: $0.path, name: $0.name, module: subproject.path, group: $0.group, summary: $0.description)
            }
        }
    }

    /// Standardized paths of every Gradle source directory from the last successful sync. Empty
    /// before a sync; the Explorer also recognizes the `src/<set>/java` convention on its own.
    var sourceRootPaths: Set<String> {
        guard let model else { return [] }
        var paths: Set<String> = []
        for subproject in model.subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.sourceDirs {
                    paths.insert(directory.standardizedFileURL.path)
                }
            }
        }
        return paths
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == projectGeneration && !Task.isCancelled
    }

    // MARK: - Console

    /// Adds a line to the console, for messages from the host (why a launch did not start) and the
    /// indexing that follows a sync.
    func appendConsoleNote(_ text: String) {
        console.appendNote(text)
    }

    /// Adds several lines as one change, so a view redraws once.
    func appendConsoleNotes(_ notes: [String]) {
        guard !notes.isEmpty else { return }
        console.appendNotes(notes)
    }

    // MARK: - Lifecycle

    /// Re-targets the Gradle project at a new folder (or clears it when `url` is `nil`, e.g. the user
    /// closes the folder). Safe to call repeatedly; a new call cancels any sync still in flight for
    /// the previous root. If `url` looks like a Gradle project, also kicks off a sync (gated by trust
    /// and `javaGradleAutoSync`) that -- once it succeeds -- hands the model to the consumer, which
    /// replaces the whole-tree index with per-module sources and resolved dependency JARs.
    func projectDidChange(root url: URL?) {
        projectGeneration += 1
        let generation = projectGeneration
        javaHomePath = nil
        rememberedGradleHome = nil
        rememberedGradleFeatureVersion = nil
        rememberedGradleKey = nil
        syncTask?.cancel()
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        runTask?.cancel()
        stopBuildFileWatcher()
        syncInFlight = false
        hasConfigurationChanges = false
        projectRootURL = url
        dependencyGraphCache.removeAll()
        model = nil
        console = IDEProjectConsoleLog()
        isLoadingCachedModel = false

        guard let url, GradleProjectModelExtractor.isGradleProject(url) else {
            syncState = .notDetected
            return
        }

        syncState = .awaitingTrust
        startBuildFileWatcher(root: url)

        let canUseCache = IDEPreferences.shared.javaGradleAutoSync && trustStore.isTrusted(url)
        // The fingerprint walk and the model decode used to run here, on the main thread, before the
        // window could paint. `readiness` is one small file. A candidate skips the whole-tree index
        // (the flag is what Java reads on this same turn) and finishes off the main actor.
        if canUseCache, modelCache.readiness(projectRoot: url) == .candidate {
            isLoadingCachedModel = true
            let cache = modelCache
            cacheLoadTask = Task { [weak self] in
                let cached = await Task.detached(priority: .userInitiated) {
                    cache.loadIfValid(projectRoot: url)
                }.value
                guard let self, self.isCurrent(generation), !Task.isCancelled else { return }
                if let cached {
                    self.syncGradleProject(
                        url,
                        forcePrompt: false,
                        generation: generation,
                        silent: true,
                        invalidateCacheBeforeSync: false,
                        bootstrapModel: cached
                    )
                } else {
                    self.isLoadingCachedModel = false
                    self.consumer?.javaCachedModelUnavailable()
                    if IDEPreferences.shared.javaGradleAutoSync {
                        self.syncGradleProject(
                            url,
                            forcePrompt: false,
                            generation: generation,
                            silent: false,
                            invalidateCacheBeforeSync: false,
                            bootstrapModel: nil
                        )
                    }
                }
            }
            return
        }

        if IDEPreferences.shared.javaGradleAutoSync {
            syncGradleProject(
                url,
                forcePrompt: false,
                generation: generation,
                silent: false,
                invalidateCacheBeforeSync: false,
                bootstrapModel: nil
            )
        }
    }

    /// The window is closing: stop everything this project started, so a closed project leaves no
    /// sync, run or build-file watcher behind. Work still in flight sees a newer generation and does
    /// not publish.
    func stop() {
        projectGeneration += 1
        syncTask?.cancel()
        syncTask = nil
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        isLoadingCachedModel = false
        runTask?.cancel()
        syncInFlight = false
        stopBuildFileWatcher()
        rememberedGradleHome = nil
        rememberedGradleFeatureVersion = nil
        rememberedGradleKey = nil
        projectRootURL = nil
        model = nil
    }

    /// Accepts the build files as they are now: a later event on a file that still has these bytes
    /// doesn't raise the banner again.
    func dismissConfigurationChanges() {
        resetBuildFileBaseline()
    }

    // MARK: - Sync

    /// Re-runs Gradle extraction for the current project root -- backs "Java: Reload Gradle
    /// Project". Re-asks for trust even if the user previously declined.
    func reload() {
        guard !isRunningTasks, !isDrainingTask,
              let url = projectRootURL, GradleProjectModelExtractor.isGradleProject(url) else { return }
        dependencyGraphCache.removeAll()
        modelCache.invalidate(projectRoot: url)
        syncGradleProject(
            url,
            forcePrompt: true,
            generation: projectGeneration,
            silent: false,
            invalidateCacheBeforeSync: false,
            bootstrapModel: nil
        )
    }

    /// Cancels an in-progress sync -- backs the Gradle console tab's Cancel button. A no-op unless
    /// a sync is actually running: the task's own `catch` never sees a plain cancellation (it
    /// returns early once `isCurrent` sees `Task.isCancelled`), so the state transition has to
    /// happen here instead.
    func cancelSync() {
        guard case .syncing = syncState else { return }
        syncTask?.cancel()
        syncTask = nil
        syncInFlight = false
        status.clear(Self.resolvingMessage)
        syncState = .failed(summary: "Gradle sync was cancelled")
        console.appendNote("Sync cancelled")
        console.markFinished()
        environment.syncFinished(.cancelled)
    }

    /// The user chose another JDK (or removed the one in use): re-sync a trusted project when Gradle
    /// would now launch on a different JDK. A sync never asks for trust again.
    func jdkSelectionChanged() async {
        let generation = projectGeneration
        guard let url = projectRootURL, isActive, IDEPreferences.shared.javaGradleAutoSync,
              trustStore.isTrusted(url), !isBusy else { return }
        let gradleHome = await gradleJavaHome()?.resolvingSymlinksInPath().path
        guard isCurrent(generation), gradleHome != javaHomePath else { return }
        syncGradleProject(
            url,
            forcePrompt: false,
            generation: generation,
            silent: false,
            invalidateCacheBeforeSync: true,
            bootstrapModel: nil
        )
    }

    private static let resolvingMessage = "Resolving Gradle project…"

    private func gradleKey(for root: URL?) -> String? {
        root.map { "\($0.standardizedFileURL.path)|\(GradleJDKCompatibility.wrapperVersion(in: $0) ?? "")" }
    }

    private struct GradleLaunch {
        let home: URL?
        let featureVersion: Int?
        /// Only an automatic pick may be retried on a lower JDK; an explicit choice is the user's.
        let isAutomatic: Bool
    }

    /// The JDK a Gradle launch should use: a remembered fallback for this project and wrapper
    /// when the pick is automatic, otherwise what `IDEJDKSelection` resolves. Asking also drops
    /// a remembered fallback as soon as an explicit choice exists.
    private func gradleLaunch() async -> GradleLaunch {
        guard let resolution = await jdk.resolveForGradle() else {
            return GradleLaunch(home: nil, featureVersion: nil, isAutomatic: false)
        }
        guard resolution.source == .automatic else {
            rememberedGradleHome = nil
            rememberedGradleFeatureVersion = nil
            rememberedGradleKey = nil
            return GradleLaunch(home: resolution.installation.home, featureVersion: resolution.installation.featureVersion, isAutomatic: false)
        }
        if let rememberedGradleHome, rememberedGradleKey == gradleKey(for: projectRootURL) {
            return GradleLaunch(home: rememberedGradleHome, featureVersion: rememberedGradleFeatureVersion, isAutomatic: true)
        }
        return GradleLaunch(home: resolution.installation.home, featureVersion: resolution.installation.featureVersion, isAutomatic: true)
    }

    private func gradleJavaHome() async -> URL? {
        await gradleLaunch().home
    }

    private func syncGradleProject(
        _ url: URL,
        forcePrompt: Bool,
        generation: Int,
        silent: Bool,
        invalidateCacheBeforeSync: Bool,
        bootstrapModel: JavaGradleProjectModel?
    ) {
        syncTask?.cancel()
        if !silent {
            // What Gradle is about to read is the new baseline.
            resetBuildFileBaseline()
        }
        syncInFlight = true
        syncTask = Task { [trustStore, extractor, modelCache] in
            defer {
                if generation == projectGeneration && !Task.isCancelled {
                    syncInFlight = false
                }
            }
            if invalidateCacheBeforeSync {
                modelCache.invalidate(projectRoot: url)
            }
            if !trustStore.isTrusted(url) {
                let previouslyDeclined = trustStore.decision(for: url) == false
                if previouslyDeclined && !forcePrompt {
                    guard isCurrent(generation) else { return }
                    syncState = .untrusted
                    return
                }
                guard let requestTrust = environment.requestTrust else {
                    guard isCurrent(generation) else { return }
                    syncState = .awaitingTrust
                    return
                }
                let trusted = await requestTrust(url)
                trustStore.setTrusted(trusted, for: url)
                guard isCurrent(generation) else { return }
                guard trusted else {
                    syncState = .untrusted
                    return
                }
            }
            guard isCurrent(generation) else { return }

            if let bootstrapModel {
                model = bootstrapModel
                syncState = .synced(
                    modules: bootstrapModel.subprojects.count,
                    dependencies: bootstrapModel.classpathJars.count
                )
                await consumer?.javaModelApplied(bootstrapModel, previous: nil, logToConsole: false)
                // Java skipped the whole-tree index because this flag was set. It stays set through
                // the apply, then drops: a model that is already installed is not "about to replace"
                // the index, which is what the agent reads it as.
                if isCurrent(generation) { isLoadingCachedModel = false }
                guard isCurrent(generation) else { return }
            }

            let previousModel = model
            if !silent {
                syncState = .syncing
                status.set(Self.resolvingMessage)
            }
            // Gradle itself (9.x) needs a modern JDK to launch, independent of the project's
            // source level, so with no explicit choice this is the newest installation rather than
            // the one selected for `maxLanguageLevel`.
            let launch = await gradleLaunch()
            guard isCurrent(generation) else { return }
            var javaHome = launch.home
            var javaFeatureVersion = launch.featureVersion
            javaHomePath = javaHome?.resolvingSymlinksInPath().path

            if silent {
                console.appendNote("Refreshing Gradle project model in the background…")
            } else {
                console.reset()
            }
            console.appendNote("Project: \(url.path)")
            console.appendNote("Command: \(Self.projectModelCommandLine(project: url, javaHome: javaHome))")
            if let javaHome {
                console.appendNote("JAVA_HOME: \(javaHome.path)")
            }

            do {
                let timeout = Duration.seconds(max(30, IDEPreferences.shared.javaGradleSyncTimeoutSeconds))
                let startedAt = Date()
                // Extraction only reads the project, so it can safely run again on a lower JDK
                // when Gradle refused the automatic pick (`Unsupported class file major
                // version`). Timeouts and cancellations are not this error and never retry.
                var retryCandidates: [JDKInstallation]?
                var usedFallback = false
                let log = try Self.makeTemporaryLog()
                console.sessionLog = log
                var extracted: (model: JavaGradleProjectModel, result: GradleCommandResult)?
                while extracted == nil {
                    do {
                        extracted = try await extractor.extract(
                            projectDirectory: url,
                            javaHome: javaHome,
                            timeout: timeout,
                            log: log
                        )
                    } catch let GradleProjectModelExtractionError.syncFailed(failed)
                        where launch.isAutomatic
                            && GradleJDKCompatibility.unsupportedClassFileMajorVersion(in: failed) != nil {
                        guard isCurrent(generation) else { return }
                        if retryCandidates == nil {
                            retryCandidates = await jdk.gradleRetryCandidates(below: javaFeatureVersion ?? Int.max)
                        }
                        guard let next = retryCandidates?.first else {
                            throw GradleProjectModelExtractionError.syncFailed(failed)
                        }
                        retryCandidates?.removeFirst()
                        let major = GradleJDKCompatibility.unsupportedClassFileMajorVersion(in: failed)!
                        console.appendNote(
                            "Gradle cannot run on JDK \(javaFeatureVersion.map(String.init) ?? "?") "
                                + "(Unsupported class file major version \(major)); retrying on JDK \(next.featureVersion)"
                        )
                        console.appendNote("JAVA_HOME: \(next.home.path)")
                        javaHome = next.home
                        javaFeatureVersion = next.featureVersion
                        javaHomePath = next.home.resolvingSymlinksInPath().path
                        usedFallback = true
                    }
                }
                guard let (model, result) = extracted else { return }
                if usedFallback {
                    rememberedGradleHome = javaHome
                    rememberedGradleFeatureVersion = javaFeatureVersion
                    rememberedGradleKey = gradleKey(for: url)
                }
                guard isCurrent(generation) else { return }
                let elapsed = Date().timeIntervalSince(startedAt)
                console.appendNote(String(format: "Gradle exited %d in %.1fs", result.exitCode, elapsed))
                if !model.unresolved.isEmpty {
                    console.appendNote("Unresolved dependencies:")
                    for dependency in model.unresolved {
                        console.appendNote("  \(dependency)")
                    }
                }

                #if DEBUG || UMBRA_AUDIT_PROBE
                IDEAuditProbe.syncMonitor?.markCache("store.begin")
                #endif
                // Storing walks the whole project for the build-file fingerprint and encodes the
                // model, and the comparison encodes two whole models: up to seconds on a large
                // project, and it runs after every reopen (the silent refresh). Both happen off the
                // main actor; the sync waits for them, so what follows keeps its order.
                let comparedModel = silent ? previousModel : nil
                let cache = modelCache
                let unchanged = await Task.detached(priority: .utility) {
                    cache.store(projectRoot: url, model: model)
                    guard let comparedModel else { return false }
                    return Self.modelsAreEqual(comparedModel, model)
                }.value
                #if DEBUG || UMBRA_AUDIT_PROBE
                IDEAuditProbe.syncMonitor?.markCache("store.end")
                #endif
                guard isCurrent(generation) else { return }

                if unchanged {
                    console.appendNote("Background refresh: project model unchanged")
                    console.markFinished()
                    return
                }

                self.model = model
                await consumer?.javaModelApplied(model, previous: previousModel, logToConsole: !silent)
                guard isCurrent(generation) else { return }

                // Indexing usually overwrites this message and clears its own, but a sync whose
                // model is unchanged indexes nothing: clear ours here, as the failure path does,
                // or the loading toast never ends.
                status.clear(Self.resolvingMessage)
                syncState = .synced(modules: model.subprojects.count, dependencies: model.classpathJars.count)
                if silent {
                    console.appendNote("Background refresh finished")
                } else {
                    console.appendNote("Sync finished")
                }
                console.markFinished()
                if !silent {
                    environment.syncFinished(.synced(modules: model.subprojects.count, dependencies: model.classpathJars.count))
                }
            } catch {
                guard isCurrent(generation) else { return }
                if silent {
                    console.appendNote("Background refresh failed: \(Self.summarize(error))")
                    console.markFinished()
                    return
                }
                consumer?.javaModelRemoved()
                model = nil
                // Only clear the message this task set. JDK indexing and the whole-tree fallback
                // publish their own status and must not be blanked by a Gradle failure.
                status.clear(Self.resolvingMessage)
                let summary = Self.summarize(error)
                syncState = .failed(summary: summary)
                console.appendNote(summary)
                console.markFinished()
                environment.syncFailed()
                environment.syncFinished(.failed(summary: summary))
            }
        }
    }

    nonisolated private static func modelsAreEqual(_ lhs: JavaGradleProjectModel, _ rhs: JavaGradleProjectModel) -> Bool {
        guard let left = try? JSONEncoder().encode(lhs),
              let right = try? JSONEncoder().encode(rhs) else {
            return false
        }
        return left == right
    }

    private static func projectModelCommandLine(project: URL, javaHome: URL?) -> String {
        let java = javaHome.map { "JAVA_HOME=\($0.path) " } ?? ""
        return "\(java)cd \(project.path) && gradle --console=plain --init-script umbra-project-model.init.gradle --no-configuration-cache -PumbraModelOutput=model.json :umbraProjectModel"
    }

    private static func summarizeTaskRun(_ error: Error) -> String {
        switch error {
        case let error as GradleSessionLog.WriteFailure:
            error.localizedDescription
        case GradleCommandError.timedOut:
            "Gradle task timed out"
        case GradleCommandError.cancelled:
            "Gradle task was cancelled"
        default:
            summarize(error)
        }
    }

    private static func summarize(_ error: Error) -> String {
        switch error {
        case let GradleProjectModelExtractionError.syncFailed(result):
            Self.syncFailedSummary(result: result)
        case GradleProjectModelExtractionError.missingOutput:
            "Gradle produced no model"
        case GradleProjectModelExtractionError.decodingFailed:
            "Couldn't read Gradle's model"
        case GradleCommandError.untrusted:
            "The project is not trusted. Reload it to be asked again."
        case GradleCommandError.executableNotFound:
            IDEMissingTool.gradle
        case GradleCommandError.timedOut:
            "Gradle sync timed out"
        case GradleCommandError.cancelled:
            "Gradle sync was cancelled"
        default:
            String(describing: error)
        }
    }

    /// Why a sync failed, for the notification, the sidebar placeholder and the console's last
    /// line: the exit plus the most useful error output, not just the exit code.
    static func syncFailedSummary(result: GradleCommandResult) -> String {
        var header = "Gradle exited \(result.exitCode)"
        if let major = GradleJDKCompatibility.unsupportedClassFileMajorVersion(in: result) {
            // Class file major 71 is Java 27: the JDK Gradle was started on is newer than this Gradle can read.
            header += ": this Gradle cannot run on JDK \(major - 44) (Unsupported class file major version \(major)). "
                + "Choose an older JDK in Settings ▸ Java."
        }
        let tail = Self.failureTail(stdout: result.stdout, stderr: result.stderr)
        guard !tail.isEmpty else { return header }
        return ([header] + tail).joined(separator: "\n")
    }

    /// The last few non-empty lines of a failed invocation: stderr when it says anything, stdout
    /// otherwise (some failures only echo there). Capped so a stack trace doesn't flood the
    /// notification or the sidebar.
    private static func failureTail(stdout: String, stderr: String, maxLines: Int = 5) -> [String] {
        let source = stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stdout : stderr
        var lines: [String] = []
        for part in source.split(separator: "\n") {
            let line = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lines.append(line) }
        }
        // Gradle ends every failure with "Run with --stacktrace…": the cause is the "What went wrong" block.
        if let start = lines.firstIndex(of: "* What went wrong:") {
            let cause = lines[(start + 1)...].prefix { $0 != "* Try:" }
            if !cause.isEmpty { return Array(cause.prefix(maxLines)) }
        }
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        return lines
    }

    // MARK: - Tasks

    func runTasks(_ tasks: [String]) {
        runGradleTasks(tasks)
    }

    /// `build` for the whole project, every subproject included, so its compiler errors land in Problems.
    func build() {
        runGradleTasks(["build"])
    }

    /// Long enough to mean "until stopped" without overflowing the runner's `Task.sleep`.
    private static let applicationRunTimeout = Duration.seconds(365 * 24 * 60 * 60)

    /// Runs one or more Gradle tasks for the current project, streaming output into the Gradle
    /// console tab. No-op while a sync or another task run is already in progress. Asks for trust
    /// first when the project has not been trusted yet. `runsApplication` is for tasks that start the
    /// program (`run`, `bootRun`): a server runs until it is stopped, so the sync timeout doesn't apply.
    ///
    /// `completion` is called exactly once, whichever way the call ends, so a caller can await it
    /// (the agent does): refused to start, not trusted, finished, timed out, cancelled or failed.
    struct TestExecution {
        let session: GradleTestSession
        let environment: [String: String]
        let javaHome: URL?
        let workingDirectory: URL?
        let beforeLaunch: [JavaRunConfiguration.BeforeLaunchTask]
        let instrumentation: JavaRunInstrumentation
        let canReplay: Bool
        let replay: GradleLaunchSnapshot?
        let retryBuild: GradleTestRetryPlan.IncludedBuild?
        let willLaunch: @MainActor () async -> Void
        let update: @MainActor (GradleTestSession.Update) -> Void
        let settle: @MainActor (IDEGradleRunOutcome, GradleTestSession.Update) async -> Void
    }

    func runGradleTasks(
        _ taskPaths: [String],
        extraArguments: [String] = [],
        runsApplication: Bool = false,
        timeout customTimeout: Duration? = nil,
        test: TestExecution? = nil,
        completion: (@MainActor (IDEGradleRunOutcome) -> Void)? = nil
    ) {
        guard let url = projectRootURL, GradleProjectModelExtractor.isGradleProject(url) else {
            completion?(.notStarted("This project is not a Gradle project."))
            return
        }
        guard !taskPaths.isEmpty else {
            completion?(.notStarted("No Gradle task was given."))
            return
        }
        guard !isBusy else {
            completion?(.notStarted("Gradle is already busy with a sync or another task in this window. Try again when it finishes."))
            return
        }

        isRunningTasks = true
        taskCancelledAt = nil
        runningTasks = taskPaths
        let generation = projectGeneration
        let arguments = extraArguments.isEmpty ? ["--no-configuration-cache"] : extraArguments
        runTask = Task { [runner] in
            let outcome = await executeGradleTasks(
                taskPaths, arguments: arguments, runsApplication: runsApplication,
                timeout: customTimeout, root: url, generation: generation, runner: runner, test: test
            )
            runTask = nil
            isDrainingTask = false
            isRunningTasks = false
            runningTasks = []
            completion?(outcome)
        }
    }

    private func executeGradleTasks(
        _ tasks: [String], arguments: [String], runsApplication: Bool, timeout: Duration?,
        root: URL, generation: Int, runner: GradleCommandRunner, test: TestExecution?
    ) async -> IDEGradleRunOutcome {
        await environment.prepareToRun()
        var poller: Task<Void, Never>?
        let outcome: IDEGradleRunOutcome
        do {
            try Task.checkCancellation()
            guard generation == projectGeneration else { throw CancellationError() }
            console.reset()
            console.appendNote("Project: \(root.path)")
            console.appendNote("Tasks: \(tasks.joined(separator: " "))")
            if !trustStore.isTrusted(root) {
                let gate = IDEProjectTrustGate(store: trustStore, prompt: environment.requestTrust)
                guard await gate.confirmTrust(for: root) else {
                    if generation == projectGeneration {
                        console.appendNote("Not run: the project is not trusted. Run it again to be asked.")
                        console.markFinished()
                    }
                    let refused = IDEGradleRunOutcome.notStarted("The project is not trusted, so its Gradle build scripts were not run.")
                    if let test { await test.settle(refused, test.session.seal(unfinished: .unknown)) }
                    return refused
                }
            }
            let javaHome: URL?
            if let replay = test?.replay { javaHome = replay.javaHome }
            else if let configured = test?.javaHome { javaHome = configured }
            else { javaHome = await gradleJavaHome() }
            try Task.checkCancellation()
            guard generation == projectGeneration else { throw CancellationError() }
            if let javaHome { console.appendNote("JAVA_HOME: \(javaHome.path)") }

            let log = try test.map { try GradleSessionLog(directory: $0.session.directory) } ?? Self.makeTemporaryLog()
            console.sessionLog = log
            var listenerArguments: [String] = []
            if let test {
                if !GradleTestSidecar.configurationCacheEnabled(arguments: arguments) {
                    listenerArguments = try GradleTestSidecar.arguments(for: test.session, retryBuild: test.retryBuild)
                } else if test.retryBuild != nil {
                    throw GradleLaunchSnapshot.ReplayError.unavailable(
                        "Included build retries require Gradle's live test listener."
                    )
                }
                await test.willLaunch()
                poller = Task {
                    while !Task.isCancelled {
                        let update = await test.session.poll()
                        guard !Task.isCancelled, generation == self.projectGeneration else { return }
                        test.update(update)
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                }
            }
            let limit = timeout ?? (runsApplication
                ? Self.applicationRunTimeout
                : Duration.seconds(max(30, IDEPreferences.shared.javaGradleSyncTimeoutSeconds)))
            let result = try await runner.run(
                projectDirectory: root, tasks: tasks, arguments: arguments, javaHome: javaHome,
                timeout: limit, log: log, environmentOverrides: test?.environment ?? [:],
                instrumentationArguments: listenerArguments, snapshotDirectory: test?.session.directory,
                canReplay: test?.canReplay ?? false, replay: test?.replay, workingDirectory: test?.workingDirectory,
                beforeLaunch: test?.beforeLaunch ?? [], instrumentation: test?.instrumentation ?? .none,
                retryBuild: test?.retryBuild
            )
            outcome = .finished(result)
        } catch is CancellationError {
            outcome = .cancelled(partial: nil)
        } catch {
            switch error {
            case GradleCommandError.timedOut(let partial): outcome = .timedOut(partial: partial)
            case GradleCommandError.cancelled(let partial): outcome = .cancelled(partial: partial)
            default: outcome = .failed(Self.summarizeTaskRun(error))
            }
        }

        poller?.cancel()
        await poller?.value
        if let test {
            let unfinished: GradleTestEvent.Outcome
            if case .cancelled = outcome { unfinished = .cancelled } else { unfinished = .unknown }
            let final = await test.session.seal(unfinished: unfinished, cancelledAt: taskCancelledAt)
            await test.settle(outcome, final)
        }

        guard generation == projectGeneration else { return .cancelled(partial: nil) }
        let command: GradleCommandResult?
        switch outcome {
        case .finished(let result):
            console.appendNote("Gradle exited \(result.exitCode)")
            if result.exitCode == 0 { consumer?.buildSucceeded() }
            command = result
        case .cancelled(let partial):
            console.appendNote("Task run cancelled")
            command = partial
        case .timedOut(let partial):
            console.appendNote("Gradle task timed out")
            command = partial
        case .notStarted(let reason), .failed(let reason):
            console.appendNote(reason)
            command = nil
        }
        console.markFinished()
        if let command {
            environment.tasksFinished(IDEProjectTaskReport(
                tasks: tasks, root: root, exitCode: command.exitCode, stdout: command.stdout, stderr: command.stderr,
                streamedDiagnostics: command.streamedDiagnostics, testSessionID: test?.session.id
            ))
        }
        return outcome
    }

    private static func makeTemporaryLog() throws -> GradleSessionLog {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-gradle-\(UUID())", isDirectory: true)
        return try GradleSessionLog(directory: directory, removeOnClose: true)
    }

    func cancelTasks() {
        guard isRunningTasks, let runTask else { return }
        isDrainingTask = true
        taskCancelledAt = Date()
        isRunningTasks = false
        runningTasks = []
        runTask.cancel()
    }

    // MARK: - Dependency diagrams

    /// The module graph of the synced model; no Gradle run.
    var moduleDependencyGraph: GradleDependencyGraph? {
        model.map { GradleDependencyGraph.moduleGraph(from: $0) }
    }

    func invalidateDependencyGraphs() {
        dependencyGraphCache.removeAll()
    }

    /// The resolved libraries of one project's configuration, from a Gradle run unless the build files
    /// are unchanged since the last one. Shares the busy flag and the trust prompt with the other Gradle actions.
    func resolveDependencyGraph(projectPath: String, configuration: String) async -> Result<GradleDependencyGraph, IDEDiagramLoadFailure> {
        guard let url = projectRootURL, GradleProjectModelExtractor.isGradleProject(url) else {
            return .failure(.message("This project is not a Gradle project."))
        }
        let fingerprint = GradleBuildFingerprintCollector.collect(projectRoot: url)
        let cacheKey = projectPath + "|" + configuration
        if let cached = dependencyGraphCache[cacheKey], cached.fingerprint == fingerprint {
            return .success(cached.graph)
        }
        guard !isBusy else {
            return .failure(.message("Gradle is busy with a sync or another task in this window. Reload the diagram when it finishes."))
        }
        if !trustStore.isTrusted(url) {
            let gate = IDEProjectTrustGate(store: trustStore, prompt: environment.requestTrust)
            guard await gate.confirmTrust(for: url) else {
                return .failure(.message("The project is not trusted, so its Gradle build scripts were not run."))
            }
        }

        let taskPath = projectPath == ":" || projectPath.isEmpty ? ":umbraDependencyGraph" : projectPath + ":umbraDependencyGraph"
        isRunningTasks = true
        runningTasks = [taskPath]
        defer {
            isRunningTasks = false
            runningTasks = []
        }
        console.reset()
        console.appendNote("Project: \(url.path)")
        console.appendNote("Dependency diagram: \(projectPath) (\(configuration))")
        let javaHome = await gradleJavaHome()
        do {
            let log = try Self.makeTemporaryLog()
            console.sessionLog = log
            let graph = try await GradleDependencyGraphExtractor(runner: runner).extract(
                projectDirectory: url,
                projectPath: projectPath,
                configuration: configuration,
                javaHome: javaHome,
                timeout: .seconds(max(30, IDEPreferences.shared.javaGradleSyncTimeoutSeconds)),
                log: log
            )
            console.markFinished()
            dependencyGraphCache[cacheKey] = (fingerprint, graph)
            return .success(graph)
        } catch {
            console.markFinished()
            return .failure(.message(Self.summarizeDependencyGraph(error)))
        }
    }

    private static func summarizeDependencyGraph(_ error: Error) -> String {
        switch error {
        case let GradleDependencyGraphError.failed(result):
            return "Gradle exited with code \(result.exitCode) while resolving the dependencies. The Gradle console has the output."
        case GradleDependencyGraphError.missingOutput:
            return "Gradle finished without writing the dependency graph."
        case let GradleDependencyGraphError.decodingFailed(underlying, _):
            return "The dependency graph could not be read: \(underlying)"
        case let GradleDependencyGraphError.unavailable(message):
            return message
        default:
            return summarizeTaskRun(error)
        }
    }

    // MARK: - Build files

    private func startBuildFileWatcher(root: URL) {
        stopBuildFileWatcher()
        watchesBuildFiles = true
        resetBuildFileBaseline()
    }

    /// Re-judges the build files among `paths`, which the project watcher reported in the open
    /// folder's own path space. Events while a sync runs are dropped, so the save that triggered a
    /// reload doesn't raise the banner again.
    func filesDidChange(_ paths: Set<String>) {
        guard watchesBuildFiles, let root = projectRootURL, !syncInFlight else { return }
        if case .syncing = syncState { return }
        let rootPath = root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for path in paths where GradleBuildFiles.matches(path: path, root: rootPath) {
            let relativePath = String(path.dropFirst(prefix.count))
            Task { await self.compareBuildFile(relativePath: relativePath, root: root) }
        }
    }

    /// Re-reads the baseline from disk. The banner goes away: the files as they are now are what the
    /// next change is measured against.
    private func resetBuildFileBaseline() {
        baselineGeneration += 1
        let baselineToken = baselineGeneration
        let projectToken = projectGeneration
        buildFileBaseline = nil
        changedBuildFiles.removeAll()
        hasConfigurationChanges = false
        guard let root = projectRootURL else { return }
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                GradleBuildFileSnapshot.capture(projectRoot: root)
            }.value
            guard let self, self.projectGeneration == projectToken, self.baselineGeneration == baselineToken else { return }
            self.buildFileBaseline = snapshot
        }
    }

    /// Raises or clears the banner for one build file by comparing its bytes with the baseline. A
    /// file edited and then restored clears itself. Does nothing while the baseline is being read.
    private func compareBuildFile(relativePath: String, root: URL) async {
        guard let baseline = buildFileBaseline else { return }
        let token = baselineGeneration
        let differs = await Task.detached(priority: .utility) {
            baseline.differs(relativePath: relativePath, projectRoot: root)
        }.value
        guard watchesBuildFiles, projectRootURL == root, baselineGeneration == token else { return }
        if differs {
            changedBuildFiles.insert(relativePath)
        } else {
            changedBuildFiles.remove(relativePath)
        }
        hasConfigurationChanges = !changedBuildFiles.isEmpty
    }

    private func stopBuildFileWatcher() {
        baselineGeneration += 1
        buildFileBaseline = nil
        changedBuildFiles.removeAll()
        watchesBuildFiles = false
    }

    // MARK: - Chrome

    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
        var windows: [IDEToolWindow] = []
        if isActive {
            windows.append(IDEToolWindow(
                id: "gradle", systemImage: "square.stack.3d.up", title: "Gradle", shortcut: nil, tint: .purple,
                placement: .trailingTop, isOpen: workspace.sidebar.showsProjectSidebar,
                toggle: { [weak workspace] in workspace?.sidebar.toggleProjectSidebar() },
                order: IDEToolWindow.Order.gradleSidebar,
                // `focus:` keeps its label like the arguments above it.
                // swiftlint:disable:next trailing_closure
                focus: { [weak workspace] in workspace?.sidebar.showAndFocusProjectSidebar() }
            ))
        }
        if workspace.bottomTabs.isAvailable(.gradle) {
            windows.append(workspace.bottomToolWindow(
                .gradle, "text.alignleft", "Gradle Console", nil, .purple, .trailingBottom,
                order: IDEToolWindow.Order.gradleConsole
            ))
        }
        return windows
    }

    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] {
        [.button(
            id: "gradle.build", order: IDEToolbarItem.Order.build, systemImage: "hammer", help: "Build Project",
            action: { [weak workspace] in workspace?.buildGradleProject() }
        )]
    }

    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard workspace.bottomTabs.isAvailable(.gradle) else { return [] }
        return [IDEBottomTabContribution(
            tab: .gradle, order: IDEBottomPanelTab.Order.gradle,
            item: { workspace in
                AnyView(IDEProjectTabItem(
                    title: "Gradle", symbol: "hammer",
                    isSelected: workspace.bottomTabs.isSelected(.gradle),
                    isBusy: workspace.gradle.isBusy,
                    isFailed: workspace.gradle.syncState.isFailed,
                    busyDescription: "syncing", failedDescription: "sync failed",
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.gradle) }
                ))
            },
            content: { workspace in
                let console = workspace.gradle.console
                let fontName = workspace.preferences.fontName
                let fontSize = workspace.preferences.fontSize
                if let log = console.sessionLog {
                    return AnyView(IDEGradleLogView(
                        log: log, notes: console.lines.map(\.text), fontName: fontName, fontSize: fontSize,
                        isVisible: workspace.bottomTabs.isToolWindowOpen(.gradle)
                    ))
                }
                return AnyView(IDEProjectConsoleView(log: console, fontName: fontName, fontSize: fontSize))
            },
            controls: { workspace in AnyView(IDEProjectConsoleControls(system: workspace.gradle)) },
            staysWhenLastShellCloses: true
        )]
    }

    func makeSidebar() -> AnyView {
        AnyView(IDEGradleSidebarPanel())
    }
}
