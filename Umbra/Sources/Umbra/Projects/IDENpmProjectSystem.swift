import Darwin
import Foundation
import JavaIntelligence
import Observation
import SubprocessKit
import SwiftUI

extension IDEBottomPanelTab {
    static let npm = IDEBottomPanelTab("npm")
}

/// An npm project: the root package.json. Parsing the manifest is the sync. Scripts run as
/// `npm run <name>` through SubprocessKit, after the user trusts this folder. Trust is a separate
/// file from Gradle's, and this system does not call `environment.requestTrust` — that closure
/// asks about Gradle build scripts.
@MainActor
@Observable
final class IDENpmProjectSystem: IDEProjectSystem {
    static let dependenciesDiagramID = "npm:dependencies"
    static let lastScriptKeyPrefix = "umbra.npm.lastScript."

    let id = "npm"
    let displayName = "npm"
    var consoleTab: IDEBottomPanelTab? { .npm }

    @ObservationIgnored var environment = IDEProjectEnvironment()
    /// The npm trust sheet. The window sets it. Nil answers "no" and stores nothing.
    @ObservationIgnored var trustPrompt: (@MainActor (URL) async -> Bool)?
    /// Reveals the npm console. Called when a run starts, including one that only explains why it did not.
    @ObservationIgnored var onActivity: (@MainActor () -> Void)?
    /// The child's whole environment. Nil inherits, so a real npm can find node. Tests set a PATH
    /// that contains only a fake `npm`.
    @ObservationIgnored var launchEnvironment: [String: String]?

    private(set) var syncState: IDEProjectSyncState = .notDetected
    private(set) var runningTasks: [String] = []
    private(set) var console = IDEProjectConsoleLog() {
        didSet { consoleStatus.follow(console) }
    }
    let consoleStatus = IDEProjectConsoleStatus()
    private(set) var tasks: [IDEProjectTask] = []
    private(set) var hasConfigurationChanges = false
    private(set) var isRunningTasks = false

    @ObservationIgnored private let status: IDEProjectStatus
    @ObservationIgnored private let trustStore: ProjectTrustStore
    @ObservationIgnored private let scriptDefaults: UserDefaults
    @ObservationIgnored private var projectRootURL: URL?
    @ObservationIgnored private var manifest: IDENpmManifest?
    @ObservationIgnored private(set) var packageManager: IDENpmPackageManager = .npm
    @ObservationIgnored private(set) var workspaceGlobs: [String] = []
    /// `claim(root:)`'s workspace packages, listed once. `projectSystems.active` claims on every read
    /// and SwiftUI bodies read it, so listing `packages/*` each time cost a directory read per redraw
    /// on the main actor. Keyed by root and globs; a change in a listed folder drops it.
    @ObservationIgnored private var packageRootsCache: (root: URL, globs: [String], roots: [URL])?
    @ObservationIgnored private(set) var testRunner: IDENpmTestRunner?
    @ObservationIgnored private(set) var tsconfigBaseURL: String?
    @ObservationIgnored private(set) var tsconfigPaths: [String: [String]] = [:]
    /// The bytes of package.json as the last load, Reload or Dismiss saw them (nil when there was no
    /// file). The reload banner means "the file now differs from this", so a save of unchanged text
    /// raises nothing and an undone edit clears it.
    @ObservationIgnored private var manifestBaseline: Data?
    @ObservationIgnored private var projectGeneration = 0
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var manifestTask: Task<Void, Never>?
    /// The app turns this on so opening a folder reads `package.json` and the root listing off
    /// the main thread. Tests leave it off and read the manifest before `projectDidChange` returns.
    static var readsOffTheMainThread = false
    /// Whether ``filesDidChange(_:)`` compares the manifest: it existed when the project loaded or reloaded.
    @ObservationIgnored private var watchesManifest = false
    @ObservationIgnored private var statusMessage: String?

    static var defaultTrustStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("npm-trust.json")
    }

    static func lastScriptKey(for root: URL) -> String {
        lastScriptKeyPrefix + root.standardizedFileURL.path
    }

    static func dependenciesDiagramRequest() -> IDEDiagramRequest {
        IDEDiagramRequest(
            id: dependenciesDiagramID, title: "Dependencies", symbolName: "shippingbox", presentation: .dependencies
        )
    }

    init(
        status: IDEProjectStatus,
        trustStore: ProjectTrustStore = IDESharedServices.shared.npmTrust,
        scriptDefaults: UserDefaults = .standard
    ) {
        self.status = status
        self.trustStore = trustStore
        self.scriptDefaults = scriptDefaults
    }

    var isActive: Bool {
        if case .notDetected = syncState { return false }
        return projectRootURL != nil
    }

    func claim(root: URL) -> IDEProjectClaim? {
        guard isActive else { return nil }
        let nested: [URL]
        if let cached = packageRootsCache, cached.root == root, cached.globs == workspaceGlobs {
            nested = cached.roots
        } else {
            nested = Self.packageRoots(globs: workspaceGlobs, under: root)
            packageRootsCache = (root, workspaceGlobs, nested)
        }
        return IDEProjectClaim(strength: .rootBuildFile, packageRoots: [root] + nested)
    }

    /// Whether `path` can change what `packageRoots(globs:under:)` lists: a glob's folder itself, or
    /// an entry directly inside a `dir/*` folder.
    static func affectsPackageRoots(_ path: String, globs: [String], under root: URL) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        for glob in globs {
            if glob.hasSuffix("/*") {
                let directory = root.appendingPathComponent(String(glob.dropLast(2))).path
                if path == directory || parent == directory { return true }
            } else if !glob.contains("*"), path == root.appendingPathComponent(glob).path {
                return true
            }
        }
        return false
    }

    /// `packages/*` and a path with no wildcard become directories under `root`.
    static func packageRoots(globs: [String], under root: URL) -> [URL] {
        var urls: [URL] = []
        for glob in globs {
            if glob.hasSuffix("/*") {
                let directory = root.appendingPathComponent(String(glob.dropLast(2)))
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                )) ?? []
                urls += children.filter { url in
                    (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
            } else if !glob.contains("*") {
                let url = root.appendingPathComponent(glob)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    urls.append(url)
                }
            }
        }
        return urls.map { $0.standardizedFileURL }
    }

    var isBusy: Bool { isRunningTasks }

    var sourceRootPaths: Set<String> { [] }

    /// `start` when the manifest has it, otherwise the script last chosen in this folder, otherwise the first.
    var preferredScript: String? {
        let names = tasks.map(\.name)
        guard !names.isEmpty else { return nil }
        if names.contains("start") { return "start" }
        if let root = projectRootURL,
           let remembered = scriptDefaults.string(forKey: Self.lastScriptKey(for: root)),
           names.contains(remembered) {
            return remembered
        }
        return names.first
    }

    func projectDidChange(root: URL?) {
        clearStatus()
        packageRootsCache = nil
        projectGeneration += 1
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        manifestTask?.cancel()
        manifestTask = nil
        isRunningTasks = false
        runningTasks = []
        watchesManifest = false
        hasConfigurationChanges = false
        console = IDEProjectConsoleLog()
        let standardized = root?.standardizedFileURL
        projectRootURL = standardized
        guard let standardized else {
            manifest = nil
            manifestBaseline = nil
            clearFacts()
            tasks = []
            syncState = .notDetected
            return
        }
        let manifestFile = standardized.appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: manifestFile.path) else {
            applyManifest(at: standardized)
            return
        }
        watchesManifest = true
        if Self.readsOffTheMainThread {
            // Recognized now. Reading package.json and listing the project root used to happen
            // here, on the thread that was opening the window.
            manifest = nil
            manifestBaseline = nil
            clearFacts()
            tasks = []
            syncState = .syncing
            let generation = projectGeneration
            manifestTask = Task { [weak self] in
                let read = await Task.detached(priority: .userInitiated) {
                    Self.readManifest(at: standardized)
                }.value
                guard let self, self.projectGeneration == generation, !Task.isCancelled else { return }
                self.install(read, root: standardized)
            }
            return
        }
        applyManifest(at: standardized)
    }

    func reload() {
        guard let root = projectRootURL else { return }
        hasConfigurationChanges = false
        applyManifest(at: root)
        if manifest != nil {
            watchesManifest = true
        } else {
            watchesManifest = false
        }
        guard manifest != nil, !trustStore.isTrusted(root) else { return }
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
            self.syncState = trusted
                ? .synced(modules: 1, dependencies: manifest.dependencyCount)
                : .untrusted
        }
    }

    /// Accepts package.json as it is now: a later event on a file that still has these bytes doesn't
    /// raise the banner again.
    func dismissConfigurationChanges() {
        if let root = projectRootURL {
            manifestBaseline = try? Data(contentsOf: root.appendingPathComponent("package.json"))
        }
        hasConfigurationChanges = false
    }

    func cancelSync() {}

    func cancelTasks() {
        runTask?.cancel()
    }

    /// Runs the named scripts in order and stops after the first non-zero exit. Does not remember a script.
    func runTasks(_ names: [String]) {
        guard !isRunningTasks, let root = projectRootURL, manifest != nil else { return }
        let scripts = names.filter { name in tasks.contains { $0.path == name } }
        guard !scripts.isEmpty else { return }
        runGeneration += 1
        let generation = runGeneration
        let projectToken = projectGeneration
        isRunningTasks = true
        runningTasks = scripts
        onActivity?()
        let prompt = trustPrompt
        let environment = launchEnvironment
        runTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.runGeneration {
                    self.clearStatus()
                    self.isRunningTasks = false
                    self.runningTasks = []
                    self.runTask = nil
                }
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
                    self.syncState = .synced(modules: 1, dependencies: manifest.dependencyCount)
                }
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
            let message = "Running npm \(scripts[0])…"
            self.setStatus(message)
            self.console.reset()
            self.console.appendNote("Project: \(root.path)")
            self.onActivity?()
            guard let executable = Self.resolveExecutable(named: self.packageManager.executableName, environment: environment)
                    ?? Self.resolveExecutable(named: "npm", environment: environment) else {
                self.console.appendNote(IDEMissingTool.packageManager(self.packageManager.executableName))
                self.console.markFinished()
                return
            }
            for name in scripts {
                guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
                self.runningTasks = [name]
                self.console.appendNote("npm run \(name)")
                let outcome = await self.launch(executable: executable, script: name, root: root, environment: environment)
                guard generation == self.runGeneration, self.projectGeneration == projectToken else { return }
                if outcome.cancelled {
                    self.console.appendNote("Cancelled")
                    break
                }
                self.console.appendNote(String(format: "npm exited %d in %.1fs", outcome.status, outcome.duration))
                if outcome.status != 0 { break }
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken else { return }
            self.console.markFinished()
        }
    }

    /// Remembers `name` for this folder, then runs it. The Build button does not come through here.
    func runScript(_ name: String) {
        if let root = projectRootURL {
            scriptDefaults.set(name, forKey: Self.lastScriptKey(for: root))
        }
        runTasks([name])
    }

    func build() {
        guard tasks.contains(where: { $0.path == "build" }) else { return }
        runTasks(["build"])
    }

    func stop() {
        clearStatus()
        projectGeneration += 1
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        manifestTask?.cancel()
        manifestTask = nil
        isRunningTasks = false
        runningTasks = []
        watchesManifest = false
        projectRootURL = nil
        manifest = nil
        manifestBaseline = nil
        tasks = []
        syncState = .notDetected
    }

    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
        var windows: [IDEToolWindow] = []
        if workspace.projectSystems.active?.id == id {
            windows.append(IDEToolWindow(
                id: "npm", systemImage: "shippingbox", title: "npm", shortcut: nil, tint: .orange,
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
                .npm, "text.alignleft", "npm", nil, .orange, .trailingBottom,
                order: IDEToolWindow.Order.npmConsole
            ))
        }
        return windows
    }

    func toolbarItems(for _: IDEWorkspace) -> [IDEToolbarItem] {
        guard isActive, tasks.contains(where: { $0.path == "build" }) else { return [] }
        return [.button(
            id: "npm.build", order: IDEToolbarItem.Order.build + 10, systemImage: "hammer", help: "Build Project (run the build script)",
            action: { [weak self] in self?.runTasks(["build"]) }
        )]
    }

    func bottomTabs(for _: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard showsConsole else { return [] }
        return [IDEBottomTabContribution(
            tab: .npm, order: IDEBottomPanelTab.Order.npm,
            item: { workspace in
                AnyView(IDEProjectTabItem(
                    title: "npm", symbol: "shippingbox",
                    isSelected: workspace.bottomTabs.isSelected(.npm),
                    isBusy: workspace.npm.isBusy,
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.npm) }
                ))
            },
            content: { workspace in
                AnyView(IDEProjectConsoleView(
                    log: workspace.npm.console,
                    fontName: workspace.preferences.fontName,
                    fontSize: workspace.preferences.fontSize
                ))
            },
            controls: { workspace in AnyView(IDEProjectConsoleControls(system: workspace.npm)) },
            staysWhenLastShellCloses: true
        )]
    }

    func makeSidebar() -> AnyView {
        AnyView(IDENpmSidebarPanel())
    }

    func loadDiagram(
        _ request: IDEDiagramRequest, settings _: IDEDiagramSettings, workspace _: IDEWorkspace
    ) async -> IDEDiagramLoad? {
        guard request.id == Self.dependenciesDiagramID else { return nil }
        guard let manifest else {
            return IDEDiagramLoad(document: .empty(title: request.title), failure: "This folder has no package.json.")
        }
        return IDEDiagramLoad(document: IDENpmDiagram.document(manifest: manifest, title: request.title))
    }

    // MARK: - Manifest

    private struct ManifestRead: Sendable {
        var baseline: Data?
        var manifest: IDENpmManifest?
        var facts: IDENpmProjectFacts?
    }

    nonisolated private static func readManifest(at root: URL) -> ManifestRead {
        let file = root.appendingPathComponent("package.json")
        guard let data = try? Data(contentsOf: file) else {
            return ManifestRead(baseline: nil, manifest: nil, facts: nil)
        }
        guard let parsed = IDENpmManifest.parse(data: data, folderName: root.lastPathComponent) else {
            return ManifestRead(baseline: data, manifest: nil, facts: nil)
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)).map(Set.init) ?? []
        let pnpm = try? String(contentsOf: root.appendingPathComponent("pnpm-workspace.yaml"), encoding: .utf8)
        let tsconfig = try? Data(contentsOf: root.appendingPathComponent("tsconfig.json"))
        let facts = IDENpmProjectFacts.read(
            packageJSON: data, siblingFileNames: names, pnpmWorkspace: pnpm, tsconfig: tsconfig
        )
        return ManifestRead(baseline: data, manifest: parsed, facts: facts)
    }

    private func applyManifest(at root: URL) {
        let file = root.appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            manifest = nil
            manifestBaseline = nil
            clearFacts()
            tasks = []
            syncState = .notDetected
            return
        }
        install(Self.readManifest(at: root), root: root)
    }

    private func install(_ read: ManifestRead, root: URL) {
        manifestBaseline = read.baseline
        guard let parsed = read.manifest else {
            manifest = nil
            clearFacts()
            tasks = []
            syncState = .failed(summary: "Couldn't read package.json")
            return
        }
        manifest = parsed
        if let facts = read.facts {
            packageManager = facts.packageManager
            workspaceGlobs = facts.workspaceGlobs
            testRunner = facts.testRunner
            tsconfigBaseURL = facts.baseURL
            tsconfigPaths = facts.paths
        } else {
            clearFacts()
        }
        tasks = parsed.scripts.map {
            IDEProjectTask(path: $0.name, name: $0.name, module: ":", group: "scripts", summary: $0.command)
        }
        if trustStore.decision(for: root) == false {
            syncState = .untrusted
        } else {
            syncState = .synced(modules: 1, dependencies: parsed.dependencyCount)
        }
    }

    /// Raises or clears the reload banner from the bytes of package.json after the project watcher
    /// reported it. An event says the file was touched, not that it changed: compare the bytes. A
    /// file that is gone differs from one that was there.
    func filesDidChange(_ paths: Set<String>) {
        if let cached = packageRootsCache,
           paths.contains(where: { Self.affectsPackageRoots($0, globs: cached.globs, under: cached.root) }) {
            packageRootsCache = nil
        }
        guard watchesManifest, let root = projectRootURL else { return }
        let file = root.appendingPathComponent("package.json")
        guard paths.contains(file.path) else { return }
        hasConfigurationChanges = (try? Data(contentsOf: file)) != manifestBaseline
    }

    // MARK: - Process

    private struct LaunchOutcome {
        var status: Int32
        var duration: TimeInterval
        var cancelled: Bool
    }

    private func launch(
        executable: String, script: String, root: URL, environment: [String: String]?
    ) async -> LaunchOutcome {
        var request = SubprocessRequest(executable: executable, arguments: ["run", script])
        request.workingDirectory = root
        request.environment = environment
        request.processGroup = true
        request.killGroupOnExit = true
        request.timeout = nil
        let buffer = IDENpmOutputBuffer()
        let projectToken = projectGeneration
        let onOutput: @Sendable (Data, SubprocessOutputSource) -> Void = { [weak self] data, source in
            let lines = buffer.consume(data, source: source)
            guard !lines.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.projectGeneration == projectToken else { return }
                self.console.appendProcessLines(lines)
            }
        }
        do {
            let result = try await SubprocessRunner.run(request, onOutput: onOutput)
            await Task.yield()
            guard projectGeneration == projectToken else {
                return LaunchOutcome(status: result.exit.status, duration: result.duration, cancelled: true)
            }
            for line in buffer.flush() { console.appendProcessLine(line) }
            return LaunchOutcome(
                status: result.exit.status, duration: result.duration, cancelled: result.cancelled || Task.isCancelled
            )
        } catch {
            await Task.yield()
            guard projectGeneration == projectToken else {
                return LaunchOutcome(status: 1, duration: 0, cancelled: true)
            }
            console.appendNote("npm failed to start")
            return LaunchOutcome(status: 1, duration: 0, cancelled: Task.isCancelled)
        }
    }

    private func clearFacts() {
        packageManager = .npm
        workspaceGlobs = []
        testRunner = nil
        tsconfigBaseURL = nil
        tsconfigPaths = [:]
    }

    /// The first executable of `name` on PATH. The lookup uses `launchEnvironment` when tests set it.
    private static func resolveExecutable(named name: String, environment: [String: String]?) -> String? {
        let path = environment?["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let fileManager = FileManager.default
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name).path
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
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
}

/// Splits live process output into lines. One buffer per stream; a partial line waits for its newline.
private final class IDENpmOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func consume(_ data: Data, source: SubprocessOutputSource) -> [IDEProjectOutputLine] {
        let stream: IDEProjectOutputLine.Stream = source == .stdout ? .stdout : .stderr
        lock.lock()
        defer { lock.unlock() }
        var buffer = source == .stdout ? stdout : stderr
        buffer.append(data)
        let lines = takeLines(from: &buffer)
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

    private func takeLines(from buffer: inout Data) -> [String] {
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var chunk = buffer[..<newline]
            buffer.removeSubrange(..<buffer.index(after: newline))
            if chunk.last == 0x0D { chunk = chunk.dropLast() }
            lines.append(String(decoding: chunk, as: UTF8.self))
        }
        return lines
    }
}

// MARK: - Chrome

/// Which script the arrow keys, Return, and ⌘C act on. Names in a package.json are unique.
enum IDENpmScriptList {
    static func neighbor(of selected: String?, in names: [String], delta: Int) -> String? {
        IDEListNeighbor.move(selected, in: names, by: delta)
    }
}

struct IDENpmSidebarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var selectedName: String?
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isListFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if case let .failed(summary) = workspace.npm.syncState {
                pinned(summary)
            } else if workspace.npm.tasks.isEmpty {
                pinned("No scripts in package.json")
            } else {
                GeometryReader { proxy in
                    ScrollViewReader { scroller in
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(workspace.npm.tasks, id: \.name) { task in
                                    IDENpmScriptRow(
                                        task: task,
                                        isSelected: selectedName == task.name,
                                        isRunDisabled: workspace.npm.isRunningTasks,
                                        onSelect: { select(task.name) },
                                        onRun: { run(task.name) },
                                        onCopy: { copy(task.name) }
                                    )
                                    .id(task.name)
                                }
                            }
                            .padding(.vertical, IDEAppearance.Spacing.xs)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .topLeading)
                        }
                        .focusable()
                        .focusEffectDisabled()
                        .focused($isListFocused)
                        .ideSpeaksSelection(selectedName, isListFocused: isListFocused) { $0 }
                        .onKeyPress(phases: [.down, .repeat]) { press in
                            handleKey(press, scroller: scroller)
                        }
                        .background {
                            IDENpmScriptKeyMonitor(isActive: isListFocused, copy: copySelectedScript)
                        }
                    }
                }
                .onChange(of: workspace.npm.tasks.map(\.name)) { _, names in
                    if let selectedName, !names.contains(selectedName) {
                        self.selectedName = nil
                    }
                }
            }
            if case .untrusted = workspace.npm.syncState {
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

    private var header: some View {
        HStack(spacing: 2) {
            IDEPanelTitle("npm")
                .frame(maxWidth: .infinity, alignment: .leading)
            if workspace.npm.isRunningTasks {
                IDEIconButton(
                    systemImage: "stop.fill",
                    help: "Stop",
                    tint: IDEAppearance.ColorToken.error,
                    action: { workspace.npm.cancelTasks() }
                )
            }
            IDEIconButton(systemImage: "arrow.clockwise", help: "Reload", action: { workspace.npm.reload() })
        }
        .padding(.leading, IDEAppearance.Spacing.sm)
        .padding(.trailing, IDEAppearance.Spacing.xs)
        .frame(height: IDEAppearance.Spacing.tabHeight + 2)
    }

    private func select(_ name: String) {
        selectedName = name
        isListFocused = true
    }

    private func run(_ name: String) {
        select(name)
        guard !workspace.npm.isRunningTasks else { return }
        workspace.npm.runScript(name)
    }

    private func moveSelection(by delta: Int, scroller: ScrollViewProxy) {
        let names = workspace.npm.tasks.map(\.name)
        guard let name = IDENpmScriptList.neighbor(of: selectedName, in: names, delta: delta) else { return }
        selectedName = name
        isListFocused = true
        scroller.scrollTo(name)
    }

    private func handleKey(_ press: KeyPress, scroller: ScrollViewProxy) -> KeyPress.Result {
        switch press.key {
        case .upArrow:
            typeahead.reset()
            moveSelection(by: -1, scroller: scroller)
            return .handled
        case .downArrow:
            typeahead.reset()
            moveSelection(by: 1, scroller: scroller)
            return .handled
        case .return:
            typeahead.reset()
            guard let selectedName, !workspace.npm.isRunningTasks else { return .ignored }
            run(selectedName)
            return .handled
        case .escape:
            typeahead.reset()
            workspace.focusActiveEditor()
            return .handled
        default:
            return typeaheadSelect(press, scroller: scroller)
        }
    }

    private func typeaheadSelect(_ press: KeyPress, scroller: ScrollViewProxy) -> KeyPress.Result {
        guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
        let names = workspace.npm.tasks.map(\.name)
        if let name = IDEListTypeahead.match(
            query: typeahead.typed(character), in: names, selected: selectedName, title: { $0 }
        ) {
            selectedName = name
            isListFocused = true
            scroller.scrollTo(name)
        }
        return .handled
    }

    private func copySelectedScript() -> Bool {
        guard let selectedName, workspace.npm.tasks.contains(where: { $0.name == selectedName }) else { return false }
        copy(selectedName)
        return true
    }

    private func copy(_ name: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(name, forType: .string)
    }

    private func pinned(_ text: String) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .padding(.horizontal, IDEAppearance.Spacing.lg)
            .padding(.top, IDEAppearance.Spacing.sm)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onKeyPress(.escape) {
                workspace.focusActiveEditor()
                return .handled
            }
    }
}

private struct IDENpmScriptRow: View {
    let task: IDEProjectTask
    let isSelected: Bool
    let isRunDisabled: Bool
    let onSelect: () -> Void
    let onRun: () -> Void
    let onCopy: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Button(action: onRun) {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 12, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isRunDisabled)
            .focusable(false)
            .help("npm run \(task.name)")
            .accessibilityLabel("Run \(task.name)")

            VStack(alignment: .leading, spacing: 0) {
                Text(task.name)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)
                if !task.summary.isEmpty {
                    Text(task.summary)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDERowFill(isSelected: isSelected, isHovering: isHovering))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: onRun)
        .simultaneousGesture(TapGesture().onEnded(onSelect))
        .contextMenu {
            Button("Run") { onRun() }
                .disabled(isRunDisabled)
            Button("Copy") { onCopy() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(task.name)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .ideRowActions(openName: "Run", select: onSelect, open: onRun)
    }
}

/// Claims ⌘C while the script list is focused. The Edit menu's Copy item otherwise goes to the
/// editor, which shares the window, and SwiftUI does not deliver that shortcut to `onKeyPress`.
private struct IDENpmScriptKeyMonitor: NSViewRepresentable {
    var isActive: Bool
    var copy: () -> Bool

    func makeNSView(context: Context) -> IDENpmScriptKeyView {
        IDENpmScriptKeyView()
    }

    func updateNSView(_ view: IDENpmScriptKeyView, context: Context) {
        view.isActive = isActive
        view.copySelection = copy
    }
}

final class IDENpmScriptKeyView: NSView {
    var isActive = false
    var copySelection: () -> Bool = { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard isActive, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" else {
            return super.performKeyEquivalent(with: event)
        }
        return copySelection()
    }
}

