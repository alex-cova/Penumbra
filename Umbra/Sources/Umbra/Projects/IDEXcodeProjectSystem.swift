import Darwin
import EditorIntelligence
import Foundation
import JavaIntelligence
import Observation
import SubprocessKit
import SwiftUI

extension IDEBottomPanelTab {
    static let xcode = IDEBottomPanelTab("xcode")
}

/// One `xcodebuild` command the system runs.
struct IDEXcodeInvocation: Sendable, Equatable {
    var title: String
    var arguments: [String]
    /// Whether its output is read for compiler problems.
    var collectsDiagnostics = true
    /// Give xcodebuild a terminal so a test case line arrives when that test finishes.
    var liveOutput = false
}

struct IDEXcodeOutcome: Sendable, Equatable {
    var invocation: IDEXcodeInvocation
    var status: Int32
    var duration: TimeInterval
    var cancelled: Bool
    var output: String

    var succeeded: Bool { status == 0 && !cancelled }
}

/// An Xcode project: a `*.xcodeproj` directly inside the open folder. Reading it is the sync and
/// runs nothing; `xcodebuild` runs through SubprocessKit once the user trusts the folder, since
/// build phases can run scripts. Both `project.xcproj` (Xcode 27) and `project.pbxproj` are read.
/// Compiler problems go to Problems under their own source (`IDEProblemsStore.xcodeBuildSource`).
@MainActor
@Observable
final class IDEXcodeProjectSystem: IDEProjectSystem {
    let id = "xcode"
    let displayName = "Xcode"
    var consoleTab: IDEBottomPanelTab? { .xcode }

    @ObservationIgnored var environment = IDEProjectEnvironment()
    /// The trust sheet. The window sets it. Nil answers "no" and stores nothing.
    @ObservationIgnored var trustPrompt: (@MainActor (URL) async -> Bool)?
    /// Reveals the console. Called when a command starts, including one that only explains why it did not.
    @ObservationIgnored var onActivity: (@MainActor () -> Void)?
    /// Each line of a running command, after it is written to the console. A test run uses it to
    /// list a case while xcodebuild is still going.
    @ObservationIgnored var onProcessLine: (@MainActor (String) -> Void)?
    /// The child's whole environment. Nil inherits. Tests set a PATH that holds only a fake `xcodebuild`.
    @ObservationIgnored var launchEnvironment: [String: String]?
    /// Where the Scheme menu's pick is read from.
    @ObservationIgnored var defaults = UserDefaults.standard
    /// The project was read, re-read or closed: its model and folder (both nil when closed).
    @ObservationIgnored var onModelChanged: (@MainActor (IDEXcodeProjectModel?, URL?) -> Void)?
    /// Reload re-read the project file. The build settings behind the language server's compilation
    /// database may have changed with it, so the window restarts the server, which regenerates it.
    @ObservationIgnored var onDefinitionReloaded: (@MainActor () -> Void)?
    /// Receives the compiler problems of a finished build, per file, replacing the previous set.
    @ObservationIgnored var onBuildDiagnostics: (@MainActor ([URL: [Diagnostic]]) -> Void)?
    /// The text of an open buffer, so a compiler column lands in what the editor shows.
    @ObservationIgnored var bufferText: (@MainActor (URL) -> String?)?

    private(set) var syncState: IDEProjectSyncState = .notDetected
    private(set) var runningTasks: [String] = []
    private(set) var console = IDEProjectConsoleLog() {
        didSet { consoleStatus.follow(console) }
    }
    let consoleStatus = IDEProjectConsoleStatus()
    private(set) var tasks: [IDEProjectTask] = []
    private(set) var hasConfigurationChanges = false
    private(set) var isRunningTasks = false
    private(set) var model: IDEXcodeProjectModel?
    private(set) var rootURL: URL?

    @ObservationIgnored private let status: IDEProjectStatus
    @ObservationIgnored private let trustStore: ProjectTrustStore
    @ObservationIgnored private var definitionBaseline: Data?
    @ObservationIgnored private var projectGeneration = 0
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var modelTask: Task<Void, Never>?
    /// The app turns this on so opening a folder parses the project file off the main thread.
    /// Tests leave it off and read the model before `projectDidChange` returns.
    static var readsOffTheMainThread = false
    @ObservationIgnored private var statusMessage: String?

    static var defaultTrustStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("xcode-trust.json")
    }

    init(status: IDEProjectStatus, trustStore: ProjectTrustStore = IDESharedServices.shared.xcodeTrust) {
        self.status = status
        self.trustStore = trustStore
    }

    var isActive: Bool {
        if case .notDetected = syncState { return false }
        return rootURL != nil
    }

    var isBusy: Bool { isRunningTasks }

    /// True when the folder is trusted, asking first when it is not; a yes is remembered. A SwiftUI
    /// preview builds the target (its build phases run scripts) outside `run(_:)`, so it asks here.
    func ensureTrusted() async -> Bool {
        guard let root = rootURL else { return false }
        let token = projectGeneration
        let gate = IDEProjectTrustGate(store: trustStore, prompt: trustPrompt)
        guard await gate.confirmTrust(for: root, isCurrent: { self.projectGeneration == token }) else { return false }
        if case .untrusted = syncState, let model {
            syncState = .synced(modules: model.targets.count, dependencies: model.packageCount)
        }
        return true
    }

    var sourceRootPaths: Set<String> {
        Set(model?.sourceDirectories.map(\.path) ?? [])
    }

    var isTrusted: Bool {
        guard let rootURL else { return false }
        return trustStore.isTrusted(rootURL)
    }

    /// `Debug` when the project has it, else its first configuration.
    var buildConfiguration: String {
        guard let configurations = model?.configurations, !configurations.isEmpty else { return "Debug" }
        return configurations.contains("Debug") ? "Debug" : configurations[0]
    }

    // MARK: Lifecycle

    func projectDidChange(root: URL?) {
        cancelRun()
        hasConfigurationChanges = false
        console = IDEProjectConsoleLog()
        let standardized = root?.standardizedFileURL
        rootURL = standardized
        guard let standardized else {
            setModel(nil)
            definitionBaseline = nil
            syncState = .notDetected
            return
        }
        if Self.readsOffTheMainThread {
            beginModelLoad(root: standardized)
        } else {
            loadModel(root: standardized)
        }
    }

    func reload() {
        guard let root = rootURL else { return }
        hasConfigurationChanges = false
        loadModel(root: root)
        onDefinitionReloaded?()
    }

    func dismissConfigurationChanges() {
        if let model {
            definitionBaseline = model.definitionData
        }
        hasConfigurationChanges = false
    }

    func cancelSync() {}

    func cancelTasks() {
        runTask?.cancel()
    }

    func stop() {
        cancelRun()
        modelTask?.cancel()
        modelTask = nil
        rootURL = nil
        setModel(nil)
        definitionBaseline = nil
        syncState = .notDetected
    }

    private func cancelRun() {
        clearStatus()
        projectGeneration += 1
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        isRunningTasks = false
        runningTasks = []
    }

    // MARK: Model

    private struct ModelRead: Sendable {
        var model: IDEXcodeProjectModel?
        var baseline: Data?
        var failure: String?
    }

    /// One directory listing decides whether this folder is a project. The project file itself
    /// (a large `project.pbxproj`) is what opening used to read on the main thread.
    private func beginModelLoad(root: URL) {
        modelTask?.cancel()
        guard IDEXcodeProjectModel.findProject(in: root) != nil else {
            setModel(nil)
            definitionBaseline = nil
            syncState = .notDetected
            return
        }
        setModel(nil)
        definitionBaseline = nil
        syncState = .syncing
        let generation = projectGeneration
        modelTask = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) {
                Self.readModel(root: root)
            }.value
            guard let self, self.projectGeneration == generation, !Task.isCancelled else { return }
            self.apply(read, root: root)
        }
    }

    nonisolated private static func readModel(root: URL) -> ModelRead {
        do {
            let loaded = try IDEXcodeProjectModel.load(root: root)
            return ModelRead(model: loaded, baseline: loaded.definitionData, failure: nil)
        } catch {
            return ModelRead(model: nil, baseline: nil, failure: error.localizedDescription)
        }
    }

    private func apply(_ read: ModelRead, root: URL) {
        definitionBaseline = read.baseline
        if let failure = read.failure {
            setModel(nil)
            syncState = .failed(summary: failure)
            return
        }
        guard let model = read.model else { return }
        setModel(model)
        syncState = trustStore.decision(for: root) == false
            ? .untrusted
            : .synced(modules: model.targets.count, dependencies: model.packageCount)
    }

    private func loadModel(root: URL) {
        modelTask?.cancel()
        modelTask = nil
        guard IDEXcodeProjectModel.findProject(in: root) != nil else {
            setModel(nil)
            definitionBaseline = nil
            syncState = .notDetected
            return
        }
        apply(Self.readModel(root: root), root: root)
    }

    private func setModel(_ new: IDEXcodeProjectModel?) {
        model = new
        tasks = Self.tasks(for: new)
        onModelChanged?(new, rootURL)
    }

    static func tasks(for model: IDEXcodeProjectModel?) -> [IDEProjectTask] {
        guard let model else { return [] }
        var tasks = [IDEProjectTask(
            path: "build", name: "build", module: ":", group: "build", summary: "xcodebuild -alltargets build"
        )]
        for target in model.targets {
            tasks.append(IDEProjectTask(
                path: "build:\(target.name)", name: "build \(target.name)", module: target.name, group: "build",
                summary: "xcodebuild -target \(target.name) build"
            ))
        }
        tasks.append(IDEProjectTask(
            path: "clean", name: "clean", module: ":", group: "build", summary: "xcodebuild -alltargets clean"
        ))
        return tasks
    }

    /// Raises or clears the reload banner from the bytes of the project file after the watcher
    /// reported it. An event says the file was touched, not that it changed.
    func filesDidChange(_ paths: Set<String>) {
        guard let model else { return }
        let watched = Set(model.definitionFiles.flatMap { [$0.path, $0.standardizedFileURL.path] })
        guard !watched.isDisjoint(with: paths) else { return }
        hasConfigurationChanges = model.definitionData != definitionBaseline
    }

    // MARK: Tasks

    /// The commands of a task: one, except for a workspace's Build and Clean.
    func invocations(forTask path: String) -> [IDEXcodeInvocation] {
        guard let model else { return [] }
        let configuration = buildConfiguration
        switch path {
        case "build", "clean":
            guard let workspace = model.workspaceURL else {
                return [IDEXcodeInvocation(
                    title: "xcodebuild \(path)",
                    arguments: ["-project", model.projectURL.path, "-alltargets", "-configuration", configuration, path],
                    collectsDiagnostics: path == "build"
                )]
            }
            // `-alltargets` takes no workspace, so it is done scheme by scheme.
            return workspaceSchemes(model).map { scheme in
                // `build` leaves a scheme's test bundles out.
                let action = path == "build" && !scheme.tests.isEmpty ? "build-for-testing" : path
                return IDEXcodeInvocation(
                    title: "xcodebuild \(action) -scheme \(scheme.name)",
                    arguments: ["-workspace", workspace.path, "-scheme", scheme.name,
                                "-configuration", configuration, action],
                    collectsDiagnostics: path == "build"
                )
            }
        default:
            guard path.hasPrefix("build:") else { return [] }
            let name = String(path.dropFirst(6))
            guard model.targets.contains(where: { $0.name == name }) else { return [] }
            return [IDEXcodeInvocation(
                title: "xcodebuild -target \(name)",
                arguments: ["-project", model.project(of: name).path, "-target", name,
                            "-configuration", configuration, "build"]
            )]
        }
    }

    /// The Scheme menu's pick, else every saved scheme. With none saved, the schemes Xcode makes
    /// for the programs, which are named after them.
    private func workspaceSchemes(_ model: IDEXcodeProjectModel) -> [IDEXcodeScheme] {
        let picks = defaults.dictionary(forKey: IDEXcodeRunProvider.schemesKey) as? [String: String]
        if let root = rootURL, let picked = picks?[root.standardizedFileURL.path] {
            return [model.schemes.first { $0.name == picked } ?? IDEXcodeScheme(name: picked)]
        }
        if !model.schemes.isEmpty { return model.schemes }
        let programs = model.targets.filter { $0.kind == .application || $0.kind == .commandLineTool }
        return (programs.isEmpty ? [model.name] : programs.map(\.name)).map { IDEXcodeScheme(name: $0) }
    }

    func runTasks(_ paths: [String]) {
        let invocations = paths.flatMap { path in
            tasks.contains { $0.path == path } ? invocations(forTask: path) : []
        }
        guard !invocations.isEmpty else { return }
        run(invocations, completion: nil)
    }

    func build() {
        runTasks(["build"])
    }

    /// Runs the commands in order and stops after the first that fails. `completion` gets what ran
    /// (nothing when the folder was not trusted or the system was busy).
    func run(_ invocations: [IDEXcodeInvocation], completion: (@MainActor ([IDEXcodeOutcome]) -> Void)?) {
        guard !isRunningTasks, let root = rootURL, model != nil, !invocations.isEmpty else {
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
            var outcomes: [IDEXcodeOutcome] = []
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
                if case .untrusted = self.syncState, let model = self.model {
                    self.syncState = .synced(modules: model.targets.count, dependencies: model.packageCount)
                }
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken, !Task.isCancelled else { return }
            self.setStatus("Running \(invocations[0].title)…")
            self.console.reset()
            self.console.appendNote("Project: \(root.path)")
            self.onActivity?()
            guard let executable = Self.resolveXcodebuild(environment: environment) else {
                self.console.appendNote(IDEMissingTool.xcodebuild)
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
                self.console.appendNote(String(format: "xcodebuild exited %d in %.1fs", outcome.status, outcome.duration))
                if outcome.status != 0 { break }
            }
            guard generation == self.runGeneration, self.projectGeneration == projectToken else { return }
            self.console.markFinished()
        }
    }

    private func publishDiagnostics(from outcome: IDEXcodeOutcome, root: URL) {
        let messages = SwiftBuildOutputParser.parse(outcome.output)
        let lookup = bufferText
        let diagnostics = SwiftBuildOutputParser.diagnostics(from: messages, baseDirectory: root) { url in
            lookup?(url) ?? (try? String(contentsOf: url, encoding: .utf8))
        }
        onBuildDiagnostics?(diagnostics)
    }

    // MARK: Process

    private func launch(
        _ invocation: IDEXcodeInvocation, executable: String, root: URL, environment: [String: String]?
    ) async -> IDEXcodeOutcome {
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
                return IDEXcodeOutcome(
                    invocation: invocation, status: result.exit.status, duration: result.duration, cancelled: true, output: output
                )
            }
            for line in buffer.flush() {
                console.appendProcessLine(line)
                onProcessLine?(line.text)
            }
            return IDEXcodeOutcome(
                invocation: invocation, status: result.exit.status, duration: result.duration,
                cancelled: result.cancelled || Task.isCancelled, output: output
            )
        } catch {
            await Task.yield()
            console.appendNote("xcodebuild failed to start")
            return IDEXcodeOutcome(
                invocation: invocation, status: 1, duration: 0,
                cancelled: Task.isCancelled || projectGeneration != projectToken, output: ""
            )
        }
    }

    /// The first executable named `xcodebuild` on PATH, else `/usr/bin/xcodebuild` (the developer-tools shim).
    nonisolated static func resolveXcodebuild(environment: [String: String]?) -> String? {
        let path = environment?["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let fileManager = FileManager.default
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("xcodebuild").path
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        if environment == nil, fileManager.isExecutableFile(atPath: "/usr/bin/xcodebuild") { return "/usr/bin/xcodebuild" }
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
                id: "xcode", systemImage: "hammer", title: "Xcode", shortcut: nil, tint: .blue,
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
                .xcode, "text.alignleft", "Xcode", nil, .blue, .trailingBottom,
                order: IDEToolWindow.Order.xcodeConsole
            ))
        }
        return windows
    }

    func toolbarItems(for _: IDEWorkspace) -> [IDEToolbarItem] {
        guard isActive else { return [] }
        return [.button(
            id: "xcode.build", order: IDEToolbarItem.Order.build + 25, systemImage: "hammer", help: "Build Project (xcodebuild)",
            action: { [weak self] in self?.build() }
        )]
    }

    func bottomTabs(for _: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard showsConsole else { return [] }
        return [IDEBottomTabContribution(
            tab: .xcode, order: IDEBottomPanelTab.Order.xcode,
            item: { workspace in
                AnyView(IDEProjectTabItem(
                    title: "Xcode", symbol: "hammer",
                    isSelected: workspace.bottomTabs.isSelected(.xcode),
                    isBusy: workspace.xcode.isBusy,
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.xcode) }
                ))
            },
            content: { workspace in
                AnyView(IDEProjectConsoleView(
                    log: workspace.xcode.console,
                    fontName: workspace.preferences.fontName,
                    fontSize: workspace.preferences.fontSize
                ))
            },
            controls: { workspace in AnyView(IDEProjectConsoleControls(system: workspace.xcode)) },
            staysWhenLastShellCloses: true
        )]
    }

    func makeSidebar() -> AnyView {
        AnyView(IDEXcodeSidebarPanel())
    }
}

// MARK: - Chrome

struct IDEXcodeSidebarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @FocusState private var isListFocused: Bool

    var body: some View {
        let system = workspace.xcode
        VStack(alignment: .leading, spacing: 0) {
            header(system)
            if case let .failed(summary) = system.syncState {
                pinned(summary)
            } else if let model = system.model {
                IDEProjectTaskList(
                    tasks: system.tasks,
                    isRunDisabled: system.isRunningTasks,
                    onRun: { system.runTasks([$0.path]) },
                    isListFocused: $isListFocused
                ) {
                    section("Project")
                    infoRow(symbol: "hammer", title: model.name, detail: model.format == .xcproj ? "project.xcproj" : "pbxproj")
                    section("Tasks")
                } footer: {
                    if !model.targets.isEmpty {
                        section("Targets")
                        ForEach(model.targets, id: \.name) { target in
                            infoRow(symbol: target.kind.systemImage, title: target.name, detail: target.kind.rawValue)
                        }
                    }
                }
            } else {
                pinned("No Xcode project")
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

    private func header(_ system: IDEXcodeProjectSystem) -> some View {
        HStack(spacing: 2) {
            IDEPanelTitle("Xcode")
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
}

