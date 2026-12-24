import Darwin
import EditorIntelligence
import Foundation
import JavaIntelligence
import Observation
import SubprocessKit
import SwiftUI

/// The `swift` executable SwiftPM sync and build run. Empty settings mean the first `swift` on PATH,
/// then `/usr/bin/swift`. The Swift settings field stores the same key.
enum IDESwiftToolchain {
    static let pathKey = "umbra.swift.toolchainPath"

    static var selectedExecutable: String? {
        let raw = UserDefaults.standard.string(forKey: pathKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty, FileManager.default.isExecutableFile(atPath: raw) else { return nil }
        return raw
    }
}

extension IDEBottomPanelTab {
    static let swiftPM = IDEBottomPanelTab("swiftpm")
}

/// One `swift` command the system runs.
struct IDESwiftPMInvocation: Sendable, Equatable {
    var title: String
    var arguments: [String]
    /// Whether its output is read for compiler problems (build, test and run are; resolve is not).
    var collectsDiagnostics = true
    /// A test run. The child gets a terminal so each finished case is printed before the process exits.
    var liveOutput = false
}

struct IDESwiftPMOutcome: Sendable, Equatable {
    var invocation: IDESwiftPMInvocation
    var status: Int32
    var duration: TimeInterval
    var cancelled: Bool
    /// Standard output and error, as the command printed them.
    var output: String

    var succeeded: Bool { status == 0 && !cancelled }
}

/// A SwiftPM package: the root `Package.swift`. Reading it is the sync, and nothing is run to do
/// it. Commands run as `swift <subcommand>` through SubprocessKit after the user trusts the
/// folder; trust is its own file, since evaluating a manifest and building plugins execute code.
/// Compiler problems go to Problems through `onBuildDiagnostics`, not through
/// `environment.tasksFinished`, which Java's Gradle handling would read as a Gradle build.
@MainActor
@Observable
final class IDESwiftPMProjectSystem: IDEProjectSystem {
    static let dependenciesDiagramID = "swiftpm:dependencies"
    static let resolvedPackagesDiagramID = "swiftpm:resolved-packages"

    let id = "swiftpm"
    let displayName = "SwiftPM"
    var consoleTab: IDEBottomPanelTab? { .swiftPM }

    @ObservationIgnored var environment = IDEProjectEnvironment()
    /// The trust sheet. The window sets it. Nil answers "no" and stores nothing.
    @ObservationIgnored var trustPrompt: (@MainActor (URL) async -> Bool)?
    /// Reveals the console. Called when a command starts, including one that only explains why it did not.
    @ObservationIgnored var onActivity: (@MainActor () -> Void)?
    /// The child's whole environment. Nil inherits. Tests set a PATH that holds only a fake `swift`.
    @ObservationIgnored var launchEnvironment: [String: String]?
    /// Receives the compiler problems of a finished build, test or run, per file, replacing the
    /// previous set (an empty map clears it).
    @ObservationIgnored var onBuildDiagnostics: (@MainActor ([URL: [Diagnostic]]) -> Void)?
    @ObservationIgnored var onDependencyDiagnostics: (@MainActor ([URL: [Diagnostic]]) -> Void)?
    /// The text of an open buffer, so a compiler column lands in what the editor shows.
    @ObservationIgnored var bufferText: (@MainActor (URL) -> String?)?
    /// Each line of a running command, after it is written to the console. A test run uses it to
    /// list a case while the process is still going.
    @ObservationIgnored var onProcessLine: (@MainActor (String) -> Void)?
    /// Told whenever the manifest was read: the targets, so the Swift index can tell modules apart.
    @ObservationIgnored var onModelChanged: (@MainActor (IDESwiftPMManifest?, URL?) -> Void)?

    private(set) var syncState: IDEProjectSyncState = .notDetected
    private(set) var runningTasks: [String] = []
    private(set) var console = IDEProjectConsoleLog() {
        didSet { consoleStatus.follow(console) }
    }
    let consoleStatus = IDEProjectConsoleStatus()
    private(set) var tasks: [IDEProjectTask] = []
    private(set) var hasConfigurationChanges = false
    private(set) var isRunningTasks = false
    private(set) var manifest: IDESwiftPMManifest?
    private(set) var rootURL: URL?

    @ObservationIgnored private let status: IDEProjectStatus
    @ObservationIgnored private let trustStore: ProjectTrustStore
    @ObservationIgnored private var manifestBaseline: Data?
    @ObservationIgnored private var projectGeneration = 0
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var dependencyGraphTask: Task<IDEDiagramLoad, Never>?
    @ObservationIgnored private var refineTask: Task<Void, Never>?
    @ObservationIgnored private var manifestTask: Task<Void, Never>?
    /// The app turns this on so opening a folder parses `Package.swift` off the main thread.
    /// Tests leave it off and read the manifest before `projectDidChange` returns.
    static var readsOffTheMainThread = false
    /// Whether ``filesDidChange(_:)`` compares the manifest: it existed when the project loaded or reloaded.
    @ObservationIgnored private var watchesManifest = false
    @ObservationIgnored private var statusMessage: String?

    static var defaultTrustStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("swiftpm-trust.json")
    }

    static func dependenciesDiagramRequest() -> IDEDiagramRequest {
        IDEDiagramRequest(
            id: dependenciesDiagramID, title: "Targets", symbolName: "shippingbox", presentation: .dependencies
        )
    }

    static func resolvedPackagesDiagramRequest() -> IDEDiagramRequest {
        IDEDiagramRequest(
            id: resolvedPackagesDiagramID, title: "Package Dependencies", symbolName: "shippingbox", presentation: .dependencies
        )
    }

    init(status: IDEProjectStatus, trustStore: ProjectTrustStore = IDESharedServices.shared.swiftPMTrust) {
        self.status = status
        self.trustStore = trustStore
    }

    var isActive: Bool {
        if case .notDetected = syncState { return false }
        return rootURL != nil
    }

    var isBusy: Bool { isRunningTasks || dependencyGraphTask != nil }

    var sourceRootPaths: Set<String> {
        guard let manifest, let rootURL else { return [] }
        return Set(manifest.targets.filter(\.kind.isCode).map { manifest.directory(of: $0, root: rootURL).path })
    }

    var isTrusted: Bool {
        guard let rootURL else { return false }
        return trustStore.isTrusted(rootURL)
    }

    /// True when the folder is trusted, asking first when it is not; a yes is remembered. A
    /// SwiftUI preview builds and runs the package's code outside `run(_:)`, so it asks here.
    func ensureTrusted() async -> Bool {
        guard let root = rootURL else { return false }
        let token = projectGeneration
        let gate = IDEProjectTrustGate(store: trustStore, prompt: trustPrompt)
        guard await gate.confirmTrust(for: root, isCurrent: { self.projectGeneration == token }) else { return false }
        if case .untrusted = syncState, let manifest {
            syncState = .synced(modules: manifest.targets.count, dependencies: manifest.dependencyCount)
        }
        refineManifest(root: root)
        return true
    }

    // MARK: Lifecycle

    func projectDidChange(root: URL?) {
        clearStatus()
        projectGeneration += 1
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        dependencyGraphTask?.cancel()
        dependencyGraphTask = nil
        refineTask?.cancel()
        refineTask = nil
        manifestTask?.cancel()
        manifestTask = nil
        isRunningTasks = false
        runningTasks = []
        watchesManifest = false
        hasConfigurationChanges = false
        console = IDEProjectConsoleLog()
        let standardized = root?.standardizedFileURL
        rootURL = standardized
        guard let standardized else {
            setManifest(nil, root: nil)
            manifestBaseline = nil
            syncState = .notDetected
            return
        }
        let manifestFile = standardized.appendingPathComponent("Package.swift")
        guard FileManager.default.fileExists(atPath: manifestFile.path) else {
            applyManifest(at: standardized)
            return
        }
        watchesManifest = true
        if Self.readsOffTheMainThread {
            // Recognized now, so this turn's readers see a package. The grammar parse of
            // Package.swift happens off the main thread; a large manifest is most of this open.
            setManifest(nil, root: standardized)
            manifestBaseline = nil
            syncState = .syncing
            let generation = projectGeneration
            manifestTask?.cancel()
            manifestTask = Task { [weak self] in
                let read = await Task.detached(priority: .userInitiated) {
                    Self.readManifest(at: standardized)
                }.value
                guard let self, self.projectGeneration == generation, !Task.isCancelled else { return }
                self.install(read, root: standardized)
                if self.manifest != nil, self.trustStore.decision(for: standardized) == true {
                    self.refineManifest(root: standardized)
                }
            }
            return
        }
        applyManifest(at: standardized)
        // A folder the user trusted before is evaluated for the exact model, as a trusted Gradle project syncs.
        if manifest != nil, trustStore.decision(for: standardized) == true {
            refineManifest(root: standardized)
        }
    }

    func reload() {
        guard let root = rootURL else { return }
        cancelSync()
        hasConfigurationChanges = false
        applyManifest(at: root)
        if manifest != nil {
            watchesManifest = true
        } else {
            watchesManifest = false
        }
        guard manifest != nil else { return }
        if trustStore.isTrusted(root) {
            refineManifest(root: root)
            return
        }
        let generation = projectGeneration
        Task { [weak self] in
            guard let self else { return }
            let gate = IDEProjectTrustGate(store: self.trustStore, prompt: self.trustPrompt)
            let trusted = await gate.confirmTrust(
                for: root,
                recordDeclined: true,
                isCurrent: { self.projectGeneration == generation && !Task.isCancelled }
            )
            guard self.projectGeneration == generation, !Task.isCancelled else { return }
            guard let manifest = self.manifest else { return }
            self.syncState = trusted ? .synced(modules: manifest.targets.count, dependencies: manifest.dependencyCount) : .untrusted
            if trusted { self.refineManifest(root: root) }
        }
    }

    func dismissConfigurationChanges() {
        if let root = rootURL {
            manifestBaseline = try? Data(contentsOf: root.appendingPathComponent("Package.swift"))
        }
        hasConfigurationChanges = false
    }

    func cancelSync() {
        manifestTask?.cancel()
        manifestTask = nil
        refineTask?.cancel()
        refineTask = nil
        if syncState.isSyncing {
            syncState = .failed(summary: "SwiftPM sync cancelled")
        }
    }

    func cancelTasks() {
        runTask?.cancel()
    }

    func stop() {
        clearStatus()
        projectGeneration += 1
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        dependencyGraphTask?.cancel()
        dependencyGraphTask = nil
        refineTask?.cancel()
        refineTask = nil
        isRunningTasks = false
        runningTasks = []
        watchesManifest = false
        manifestTask?.cancel()
        manifestTask = nil
        rootURL = nil
        setManifest(nil, root: nil)
        manifestBaseline = nil
        syncState = .notDetected
    }

    // MARK: Tasks

    /// The command a task path stands for: `build`, `test`, `run:<name>`, `resolve`, `update`, `clean`.
    func invocation(forTask path: String) -> IDESwiftPMInvocation? {
        switch path {
        case "build": return IDESwiftPMInvocation(title: "swift build", arguments: ["build"])
        case "test": return IDESwiftPMInvocation(title: "swift test", arguments: ["test"])
        case "resolve":
            return IDESwiftPMInvocation(title: "swift package resolve", arguments: ["package", "resolve"], collectsDiagnostics: false)
        case "update":
            return IDESwiftPMInvocation(title: "swift package update", arguments: ["package", "update"], collectsDiagnostics: false)
        case "clean":
            return IDESwiftPMInvocation(title: "swift package clean", arguments: ["package", "clean"], collectsDiagnostics: false)
        default:
            guard path.hasPrefix("run:") else { return nil }
            let name = String(path.dropFirst(4))
            return IDESwiftPMInvocation(title: "swift run \(name)", arguments: ["run", name])
        }
    }

    func runTasks(_ paths: [String]) {
        let invocations = paths.compactMap { path in
            tasks.contains { $0.path == path } ? invocation(forTask: path) : nil
        }
        guard !invocations.isEmpty else { return }
        run(invocations, completion: nil)
    }

    func build() {
        runTasks(["build"])
    }

    /// Runs the commands in order and stops after the first that fails. `completion` gets what ran
    /// (nothing when the folder was not trusted or the system was busy).
    func run(_ invocations: [IDESwiftPMInvocation], completion: (@MainActor ([IDESwiftPMOutcome]) -> Void)?) {
        guard !isBusy, let root = rootURL, manifest != nil, !invocations.isEmpty else {
            completion?([])
            return
        }
        runGeneration += 1
        let generation = runGeneration
        let projectToken = projectGeneration
        isRunningTasks = true
        runningTasks = invocations.map(\.title)
        onActivity?()
        let prompt = trustPrompt
        let environment = launchEnvironment
        runTask = Task { [weak self] in
            guard let self else { return }
            var outcomes: [IDESwiftPMOutcome] = []
            defer {
                if generation == self.runGeneration {
                    self.clearStatus()
                    self.isRunningTasks = false
                    self.runningTasks = []
                    self.runTask = nil
                }
                if generation == self.runGeneration, self.projectGeneration == projectToken { completion?(outcomes) }
            }
            await self.environment.prepareToRun()
            guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
            if !self.trustStore.isTrusted(root) {
                let gate = IDEProjectTrustGate(store: self.trustStore, prompt: prompt)
                let answer = await gate.confirmTrust(
                    for: root,
                    isCurrent: {
                        generation == self.runGeneration
                            && self.projectGeneration == projectToken && !Task.isCancelled
                    }
                )
                guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
                guard answer else {
                    self.console.reset()
                    self.console.appendNote("Project: \(root.path)")
                    self.console.appendNote("Not run: the project is not trusted. Run it again to be asked.")
                    self.console.markFinished()
                    self.onActivity?()
                    return
                }
                if case .untrusted = self.syncState, let manifest = self.manifest {
                    self.syncState = .synced(modules: manifest.targets.count, dependencies: manifest.dependencyCount)
                }
                self.refineManifest(root: root)
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
            self.setStatus("Running \(invocations[0].title)…")
            self.console.reset()
            self.console.appendNote("Project: \(root.path)")
            self.onActivity?()
            guard let executable = Self.resolveSwift(environment: environment) else {
                self.console.appendNote(IDEMissingTool.swift)
                self.console.markFinished()
                return
            }
            for invocation in invocations {
                guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
                self.runningTasks = [invocation.title]
                self.console.appendNote(invocation.title)
                let outcome = await self.launch(invocation, executable: executable, root: root, environment: environment)
                guard generation == self.runGeneration, self.projectGeneration == projectToken else { return }
                outcomes.append(outcome)
                if invocation.collectsDiagnostics { self.publishDiagnostics(from: outcome, root: root) }
                if outcome.cancelled {
                    self.console.appendNote("Cancelled")
                    break
                }
                self.publishDependencyDiagnostics(from: outcome, root: root)
                self.console.appendNote(String(format: "swift exited %d in %.1fs", outcome.status, outcome.duration))
                if outcome.status != 0 { break }
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken else { return }
            self.console.markFinished()
        }
    }

    private func publishDiagnostics(from outcome: IDESwiftPMOutcome, root: URL) {
        let messages = SwiftBuildOutputParser.parse(outcome.output)
        let lookup = bufferText
        let diagnostics = SwiftBuildOutputParser.diagnostics(from: messages, baseDirectory: root) { url in
            lookup?(url) ?? (try? String(contentsOf: url, encoding: .utf8))
        }
        onBuildDiagnostics?(diagnostics)
    }

    private func publishDependencyDiagnostics(from outcome: IDESwiftPMOutcome, root: URL) {
        let arguments = outcome.invocation.arguments
        let isResolution = arguments.starts(with: ["package", "resolve"]) || arguments.starts(with: ["package", "update"])
        let conflict = outcome.output.split(whereSeparator: \.isNewline).first { line in
            let text = line.trimmingCharacters(in: .whitespaces).lowercased()
            return text.hasPrefix("error: dependencies could not be resolved") ||
                (text.hasPrefix("error:") && text.contains("version solving failed"))
        }
        if !outcome.succeeded, let conflict {
            let manifest = root.appendingPathComponent("Package.swift")
            let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
            let message = conflict.trimmingCharacters(in: .whitespaces).dropFirst("error:".count)
                .trimmingCharacters(in: .whitespaces)
            let diagnostic = Diagnostic(
                severity: .error, message: message, range: TextRange(start: start, end: start),
                source: "SwiftPM dependency resolution"
            )
            onDependencyDiagnostics?([manifest: [diagnostic]])
        } else if isResolution || (outcome.succeeded && outcome.invocation.collectsDiagnostics) {
            onDependencyDiagnostics?([:])
        }
    }

    // MARK: Manifest

    private struct ManifestRead: Sendable {
        var baseline: Data?
        var manifest: IDESwiftPMManifest?
        var unreadable: Bool
    }

    /// `Package.swift` is already known to exist. A missing read or a parse that finds no package
    /// call is unreadable.
    nonisolated private static func readManifest(at root: URL) -> ManifestRead {
        let file = root.appendingPathComponent("Package.swift")
        guard let data = try? Data(contentsOf: file) else {
            return ManifestRead(baseline: nil, manifest: nil, unreadable: true)
        }
        guard let source = String(data: data, encoding: .utf8),
              let parsed = IDESwiftPMManifest.parse(source: source, folderName: root.lastPathComponent) else {
            return ManifestRead(baseline: data, manifest: nil, unreadable: true)
        }
        return ManifestRead(baseline: data, manifest: parsed, unreadable: false)
    }

    private func applyManifest(at root: URL) {
        let file = root.appendingPathComponent("Package.swift")
        guard FileManager.default.fileExists(atPath: file.path) else {
            setManifest(nil, root: root)
            manifestBaseline = nil
            syncState = .notDetected
            return
        }
        install(Self.readManifest(at: root), root: root)
    }

    private func install(_ read: ManifestRead, root: URL) {
        manifestBaseline = read.baseline
        guard let parsed = read.manifest else {
            setManifest(nil, root: root)
            syncState = .failed(summary: "Couldn't read Package.swift")
            return
        }
        setManifest(parsed, root: root)
        if trustStore.decision(for: root) == false {
            syncState = .untrusted
        } else {
            syncState = .synced(modules: parsed.targets.count, dependencies: parsed.dependencyCount)
        }
    }

    private func setManifest(_ new: IDESwiftPMManifest?, root: URL?) {
        manifest = new
        tasks = Self.tasks(for: new)
        onModelChanged?(new, root)
    }

    static func tasks(for manifest: IDESwiftPMManifest?) -> [IDEProjectTask] {
        guard let manifest else { return [] }
        var tasks = [IDEProjectTask(path: "build", name: "build", module: ":", group: "build", summary: "swift build")]
        if manifest.hasTests {
            tasks.append(IDEProjectTask(path: "test", name: "test", module: ":", group: "build", summary: "swift test"))
        }
        for name in manifest.executableNames {
            tasks.append(IDEProjectTask(path: "run:\(name)", name: "run \(name)", module: ":", group: "run", summary: "swift run \(name)"))
        }
        tasks.append(IDEProjectTask(path: "resolve", name: "resolve", module: ":", group: "package", summary: "swift package resolve"))
        tasks.append(IDEProjectTask(path: "update", name: "update", module: ":", group: "package", summary: "swift package update"))
        tasks.append(IDEProjectTask(path: "clean", name: "clean", module: ":", group: "package", summary: "swift package clean"))
        return tasks
    }

    /// Replaces the syntactic model with `swift package dump-package`'s. It evaluates the manifest,
    /// so it runs only for a trusted folder.
    private func refineManifest(root: URL) {
        refineTask?.cancel()
        let token = projectGeneration
        let environment = launchEnvironment
        refineTask = Task { [weak self] in
            guard let executable = Self.resolveSwift(environment: environment) else { return }
            var request = SubprocessRequest(executable: executable, arguments: ["package", "dump-package"])
            request.workingDirectory = root
            request.environment = environment
            request.processGroup = true
            request.killGroupOnExit = true
            request.timeout = .seconds(90)
            guard let result = try? await SubprocessRunner.run(request), result.exit.succeeded, !Task.isCancelled else { return }
            let data = result.stdout.data
            await MainActor.run {
                guard let self, self.projectGeneration == token, let exact = IDESwiftPMManifest.parse(
                    dumpPackage: data, folderName: root.lastPathComponent
                ) else { return }
                self.setManifest(exact, root: root)
                self.syncState = .synced(modules: exact.targets.count, dependencies: exact.dependencyCount)
            }
        }
    }

    /// Raises or clears the reload banner from the bytes of Package.swift after the project watcher
    /// reported it. An event says the file was touched, not that it changed: compare the bytes. A
    /// file that is gone differs from one that was there.
    func filesDidChange(_ paths: Set<String>) {
        guard watchesManifest, let root = rootURL else { return }
        let file = root.appendingPathComponent("Package.swift")
        guard paths.contains(file.path) else { return }
        hasConfigurationChanges = (try? Data(contentsOf: file)) != manifestBaseline
    }

    // MARK: Process

    private func launch(
        _ invocation: IDESwiftPMInvocation, executable: String, root: URL, environment: [String: String]?
    ) async -> IDESwiftPMOutcome {
        var request = SubprocessRequest(executable: executable, arguments: invocation.arguments)
        request.workingDirectory = root
        request.environment = environment
        request.processGroup = true
        request.killGroupOnExit = true
        request.allocateTerminal = invocation.liveOutput
        request.timeout = nil
        let buffer = IDEProjectOutputBuffer()
        let projectToken = projectGeneration
        let onOutput: @Sendable (Data, SubprocessOutputSource) -> Void = { [weak self] data, source in
            let lines = buffer.consume(data, source: source)
            guard !lines.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.projectGeneration == projectToken else { return }
                self.console.appendProcessLines(lines)
                for line in lines { self.onProcessLine?(line.text) }
            }
        }
        do {
            let result = try await SubprocessRunner.run(request, onOutput: onOutput)
            await Task.yield()
            let output = result.stdout.text + "\n" + result.stderr.text
            guard projectGeneration == projectToken else {
                return IDESwiftPMOutcome(
                    invocation: invocation, status: result.exit.status, duration: result.duration, cancelled: true, output: output
                )
            }
            for line in buffer.flush() {
                console.appendProcessLine(line)
                onProcessLine?(line.text)
            }
            return IDESwiftPMOutcome(
                invocation: invocation, status: result.exit.status, duration: result.duration,
                cancelled: result.cancelled || Task.isCancelled, output: output
            )
        } catch {
            await Task.yield()
            if projectGeneration == projectToken, !Task.isCancelled {
                console.appendNote("swift failed to start")
            }
            return IDESwiftPMOutcome(
                invocation: invocation, status: 1, duration: 0, cancelled: Task.isCancelled || projectGeneration != projectToken,
                output: ""
            )
        }
    }

    /// The first executable named `swift` on PATH, else `/usr/bin/swift` (the toolchain shim).
    /// A toolchain chosen in Swift settings wins over both. The lookup uses `launchEnvironment` when tests set it.
    static func resolveSwift(environment: [String: String]?) -> String? {
        if let selected = IDESwiftToolchain.selectedExecutable { return selected }
        let path = environment?["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let fileManager = FileManager.default
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("swift").path
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        if environment == nil, fileManager.isExecutableFile(atPath: "/usr/bin/swift") { return "/usr/bin/swift" }
        return nil
    }

    private func setStatus(_ message: String) {
        statusMessage = message
        status.set(message)
    }

    private func clearStatus() {
        if let statusMessage {
            status.clear(statusMessage)
            self.statusMessage = nil
        }
    }

    // MARK: Chrome

    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
        var windows: [IDEToolWindow] = []
        if workspace.projectSystems.active?.id == id {
            windows.append(IDEToolWindow(
                id: "swiftpm", systemImage: "swift", title: "SwiftPM", shortcut: nil, tint: .orange,
                placement: .trailingTop, isOpen: workspace.sidebar.showsProjectSidebar,
                toggle: { [weak workspace] in workspace?.sidebar.toggleProjectSidebar() },
                order: IDEToolWindow.Order.gradleSidebar,
                // `focus:` keeps its label like the arguments above it.
                // swiftlint:disable:next trailing_closure
                focus: { [weak workspace] in workspace?.sidebar.showAndFocusProjectSidebar() }
            ))
        }
        if showsConsole {
            windows.append(workspace.bottomToolWindow(
                .swiftPM, "text.alignleft", "SwiftPM", nil, .orange, .trailingBottom,
                order: IDEToolWindow.Order.swiftPMConsole
            ))
        }
        return windows
    }

    func toolbarItems(for _: IDEWorkspace) -> [IDEToolbarItem] {
        guard isActive else { return [] }
        return [.button(
            id: "swiftpm.build", order: IDEToolbarItem.Order.build + 20, systemImage: "hammer", help: "Build Project (swift build)",
            action: { [weak self] in self?.build() }
        )]
    }

    func bottomTabs(for _: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard showsConsole else { return [] }
        return [IDEBottomTabContribution(
            tab: .swiftPM, order: IDEBottomPanelTab.Order.swiftPM,
            item: { workspace in
                AnyView(IDEProjectTabItem(
                    title: "SwiftPM", symbol: "swift",
                    isSelected: workspace.bottomTabs.isSelected(.swiftPM),
                    isBusy: workspace.swiftPM.isBusy,
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.swiftPM) }
                ))
            },
            content: { workspace in
                AnyView(IDEProjectConsoleView(
                    log: workspace.swiftPM.console,
                    fontName: workspace.preferences.fontName,
                    fontSize: workspace.preferences.fontSize
                ))
            },
            controls: { workspace in AnyView(IDEProjectConsoleControls(system: workspace.swiftPM)) },
            staysWhenLastShellCloses: true
        )]
    }

    func makeSidebar() -> AnyView {
        AnyView(IDESwiftPMSidebarPanel())
    }

    func loadDiagram(
        _ request: IDEDiagramRequest, settings _: IDEDiagramSettings, workspace _: IDEWorkspace
    ) async -> IDEDiagramLoad? {
        if request.id == Self.resolvedPackagesDiagramID {
            return await loadResolvedPackages(title: request.title)
        }
        guard request.id == Self.dependenciesDiagramID else { return nil }
        guard let manifest else {
            return IDEDiagramLoad(document: .empty(title: request.title), failure: "This folder has no Package.swift.")
        }
        return IDEDiagramLoad(document: IDESwiftPMDiagram.document(manifest: manifest, title: request.title))
    }

    private func loadResolvedPackages(title: String) async -> IDEDiagramLoad {
        let empty = IDEDiagramDocument.empty(title: title)
        guard let root = rootURL, manifest != nil else {
            return IDEDiagramLoad(document: empty, failure: "This folder has no Package.swift.")
        }
        guard !isBusy else {
            return IDEDiagramLoad(document: empty, failure: "SwiftPM is busy. Reload after its current task finishes.")
        }
        let generation = projectGeneration
        let gate = IDEProjectTrustGate(store: trustStore, prompt: trustPrompt)
        let trusted = await gate.confirmTrust(for: root, isCurrent: { self.projectGeneration == generation && !Task.isCancelled })
        guard trusted, projectGeneration == generation, !Task.isCancelled else {
            return IDEDiagramLoad(document: empty, failure: "Trust this package to resolve its dependencies.")
        }
        guard !isBusy else {
            return IDEDiagramLoad(document: empty, failure: "SwiftPM is busy. Reload after its current task finishes.")
        }
        let environment = launchEnvironment
        guard let executable = Self.resolveSwift(environment: environment) else {
            return IDEDiagramLoad(document: empty, failure: IDEMissingTool.swift)
        }
        let task = Task.detached(priority: .utility) {
            var request = SubprocessRequest(executable: executable, arguments: ["package", "show-dependencies", "--format", "json"])
            request.workingDirectory = root
            request.environment = environment
            request.timeout = .seconds(120)
            request.processGroup = true
            request.killGroupOnExit = true
            request.stdoutCapture = .bounded(head: 4 * 1024 * 1024, tail: 0)
            request.stderrCapture = .bounded(head: 0, tail: 8192)
            do {
                let result = try await SubprocessRunner.run(request)
                guard result.exit.succeeded, !result.cancelled else {
                    let detail = result.stderr.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return IDEDiagramLoad(document: empty, failure: detail.isEmpty ? "SwiftPM could not resolve the dependency graph." : detail)
                }
                if result.stdout.omittedBytes > 0 {
                    return IDEDiagramLoad(document: empty, failure: "The resolved dependency graph exceeds the output limit.")
                }
                return try IDESwiftPMDiagram.resolvedPackages(result.stdout.data, title: title)
            } catch {
                return IDEDiagramLoad(document: empty, failure: "Could not load the SwiftPM dependency graph: \(error.localizedDescription)")
            }
        }
        dependencyGraphTask = task
        defer {
            if projectGeneration == generation { dependencyGraphTask = nil }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// Splits live process output into lines. One buffer per stream; a partial line waits for its newline.
/// Shared by the project systems that run a child process.
final class IDEProjectOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func consume(_ data: Data, source: SubprocessOutputSource) -> [IDEProjectOutputLine] {
        let stream: IDEProjectOutputLine.Stream = source == .stdout ? .stdout : .stderr
        lock.lock()
        defer { lock.unlock() }
        var buffer = source == .stdout ? stdout : stderr
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var chunk = buffer[..<newline]
            buffer.removeSubrange(..<buffer.index(after: newline))
            if chunk.last == 0x0D { chunk = chunk.dropLast() }
            lines.append(String(decoding: chunk, as: UTF8.self))
        }
        if source == .stdout { stdout = buffer } else { stderr = buffer }
        return lines.map { IDEProjectOutputLine(stream: stream, text: $0) }
    }

    func flush() -> [IDEProjectOutputLine] {
        lock.lock()
        defer { lock.unlock() }
        var lines: [IDEProjectOutputLine] = []
        if !stdout.isEmpty {
            lines.append(IDEProjectOutputLine(stream: .stdout, text: String(decoding: stdout, as: UTF8.self)))
            stdout.removeAll(keepingCapacity: false)
        }
        if !stderr.isEmpty {
            lines.append(IDEProjectOutputLine(stream: .stderr, text: String(decoding: stderr, as: UTF8.self)))
            stderr.removeAll(keepingCapacity: false)
        }
        return lines
    }
}

// MARK: - Chrome

struct IDESwiftPMSidebarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @FocusState private var isListFocused: Bool

    var body: some View {
        let system = workspace.swiftPM
        VStack(alignment: .leading, spacing: 0) {
            header(system)
            if case let .failed(summary) = system.syncState {
                pinned(summary)
            } else if system.manifest == nil {
                pinned("No Package.swift")
            } else {
                IDEProjectTaskList(
                    tasks: system.tasks,
                    isRunDisabled: system.isRunningTasks,
                    onRun: { system.runTasks([$0.path]) },
                    isListFocused: $isListFocused
                ) {
                    section("Tasks")
                } footer: {
                    if let manifest = system.manifest, !manifest.targets.isEmpty {
                        section("Targets")
                        ForEach(manifest.targets, id: \.name) { target in
                            infoRow(symbol: Self.symbol(for: target.kind), title: target.name, detail: target.kind.rawValue)
                        }
                    }
                    if let manifest = system.manifest, !manifest.packages.isEmpty {
                        section("Dependencies")
                        ForEach(manifest.packages, id: \.name) { package in
                            infoRow(symbol: "shippingbox", title: package.name, detail: package.isLocal ? "local" : "")
                        }
                    }
                }
            }
            if case .untrusted = system.syncState {
                Text("This folder is not trusted, so nothing was run. Run a task to be asked again.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .padding(.horizontal, IDEAppearance.Spacing.lg)
                    .padding(.vertical, IDEAppearance.Spacing.sm)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(IDEAppearance.ColorToken.panel)
        .ideProjectSidebarFocus(on: $isListFocused)
    }

    private func header(_ system: IDESwiftPMProjectSystem) -> some View {
        HStack(spacing: 2) {
            IDEPanelTitle("SwiftPM")
                .frame(maxWidth: .infinity, alignment: .leading)
            if system.isRunningTasks {
                IDEIconButton(
                    systemImage: "stop.fill",
                    help: "Stop",
                    tint: IDEAppearance.ColorToken.error,
                    action: { system.cancelTasks() }
                )
            }
            IDEIconButton(systemImage: "arrow.clockwise", help: "Reload", action: { system.reload() })
        }
        .padding(.leading, IDEAppearance.Spacing.sm)
        .padding(.trailing, IDEAppearance.Spacing.xs)
        .frame(height: IDEAppearance.Spacing.tabHeight + 2)
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased())
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.top, IDEAppearance.Spacing.sm)
            .padding(.bottom, IDEAppearance.Spacing.xxs)
    }

    private func infoRow(symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 12)
            Text(title)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .lineLimit(1)
            if !detail.isEmpty {
                Text(detail)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, 3)
    }

    private func pinned(_ text: String) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .padding(.horizontal, IDEAppearance.Spacing.lg)
            .padding(.top, IDEAppearance.Spacing.sm)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private static func symbol(for kind: IDESwiftPMManifest.TargetKind) -> String {
        switch kind {
        case .regular: return "cube"
        case .executable: return "terminal"
        case .test: return "checkmark.seal"
        case .macro: return "wand.and.stars"
        case .plugin: return "puzzlepiece.extension"
        case .system: return "gearshape"
        case .binary: return "shippingbox"
        }
    }
}

