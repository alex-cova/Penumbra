import Foundation
import JavaIntelligence
import Observation
import SwiftUI

/// Where a project of one kind stands in a window: whether it was recognized, whether the user let
/// its build scripts run, and how the last sync ended. Generalized from what was
/// `IDEJavaSupport.GradleSyncState`; the status bar, the console tab and the Reload / Show Output
/// commands read it.
enum IDEProjectSyncState: Equatable {
    /// No project open, or the open folder isn't a project of this kind.
    case notDetected
    /// A project was detected but hasn't synced yet (auto-sync is off, or the user hasn't answered
    /// the trust prompt).
    case awaitingTrust
    /// The user declined to trust this project's build scripts.
    case untrusted
    case syncing
    case synced(modules: Int, dependencies: Int)
    case failed(summary: String)

    var isSyncing: Bool {
        if case .syncing = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// How a user-visible (non-silent) sync ended, so the host can post a notification.
enum IDEProjectSyncOutcome: Equatable {
    case synced(modules: Int, dependencies: Int)
    case failed(summary: String)
    case cancelled
}

/// A task run that ended (finished, timed out or cancelled), with whatever output it produced, so a
/// language can pull compiler errors and test results out of it.
struct IDEProjectTaskReport: Sendable {
    let tasks: [String]
    let root: URL
    let exitCode: Int32
    let stdout: String
    let stderr: String
    var streamedDiagnostics: GradleProblemMatcher.StreamedDiagnostics? = nil
    var testSessionID: UUID? = nil

    var output: String { stdout + "\n" + stderr }
}

/// A task the project can run (`build`, `:app:test`), as the model lists it.
struct IDEProjectTask: Equatable, Sendable {
    /// What `runTasks` takes: Gradle's task path (`:app:test`).
    let path: String
    let name: String
    /// The module it belongs to (`:app`); `:` for the root project.
    let module: String
    /// The task group (`build`, `verification`), empty when it has none.
    let group: String
    let summary: String
}

/// What a project system asks of the host, as closures the host sets once. None of them keeps the
/// window alive: the host captures itself weakly, as it does for `LanguageEnvironment`.
struct IDEProjectEnvironment {
    /// Asks the user whether to trust `root` to run build scripts (a sheet). `nil` means never prompt
    /// automatically: a sync for an undecided root settles on `.awaitingTrust` instead of running anything.
    var requestTrust: (@MainActor (URL) async -> Bool)?
    /// A sync ended in `.failed` (not on a user-initiated cancel), so the host can surface the console.
    var syncFailed: @MainActor () -> Void = {}
    /// A user-visible sync ended.
    var syncFinished: @MainActor (IDEProjectSyncOutcome) -> Void = { _ in }
    /// A task run ended.
    var tasksFinished: @MainActor (IDEProjectTaskReport) -> Void = { _ in }
    /// Awaited by a build or task run before it starts, so unsaved buffers are on disk first.
    var prepareToRun: @MainActor () async -> Void = {}
}

/// A short, human-readable line for the status card ("Indexing JDK 24…", "Resolving Gradle
/// project…", or nil once idle). One per window, written by the project system and by the language
/// services that index in the background. Each writer clears only a message it set itself, so a
/// finishing task never blanks another's.
@MainActor
@Observable
final class IDEProjectStatus {
    var message: String?

    func set(_ message: String) {
        self.message = message
    }

    /// Clears the message if it is `message`.
    func clear(_ message: String) {
        if self.message == message { self.message = nil }
    }
}

/// How strongly a project system claims a folder. Equal strengths keep registration order, so Gradle
/// registered before npm still owns the sidebar when both match the root.
struct IDEProjectClaim: Equatable, Sendable {
    enum Strength: Int, Comparable, Sendable {
        case weak = 0
        case nested = 1
        case rootBuildFile = 2

        static func < (lhs: Strength, rhs: Strength) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var strength: Strength
    /// Package roots this system owns, the project root first. `owner(of:)` picks the deepest one
    /// that contains a file.
    var packageRoots: [URL]

    init(strength: Strength, packageRoots: [URL]) {
        self.strength = strength
        self.packageRoots = packageRoots
    }
}

/// One kind of project Umbra understands: it recognizes a folder, syncs the project model (asking for
/// trust first), keeps a console log, runs the project's tasks and shows a tool window. Gradle is the
/// first (`IDEGradleProjectSystem`); Maven is the second (`IDEMavenProjectSystem`); npm is the third
/// (`IDENpmProjectSystem`). SwiftPM or Cargo would be others. See `docs/LANGUAGE_SUPPORT_PLAN.md`
/// (phase 5 and its follow-up).
///
/// One instance per window, made with the window's other services (`IDEIntelligenceServices`). A
/// project system is not a language service: a language that wants the model (Java reads the active
/// build's) is handed it by whoever builds both.
@MainActor
protocol IDEProjectSystem: AnyObject {
    var id: String { get }
    /// "Gradle": titles the tool window and the console and names the sync in notifications.
    var displayName: String { get }
    var environment: IDEProjectEnvironment { get set }

    /// The open folder is a project of this kind.
    var isActive: Bool { get }
    var syncState: IDEProjectSyncState { get }
    /// A sync or a task run is going.
    var isBusy: Bool { get }
    var runningTasks: [String] { get }
    /// Output of the latest sync or task run.
    var console: IDEProjectConsoleLog { get }
    /// What the chrome asks about `console` (is there output, when did it start), without following every line.
    var consoleStatus: IDEProjectConsoleStatus { get }
    /// The tasks of the synced model, root project first; empty before a sync.
    var tasks: [IDEProjectTask] { get }
    /// Standardized paths of the source directories of the synced model; empty before a sync.
    var sourceRootPaths: Set<String> { get }
    /// Files that define the project changed on disk outside of a sync (a banner offers Reload).
    var hasConfigurationChanges: Bool { get }

    /// The folder changed (or closed). Synchronous, so what the caller reads next reflects it.
    func projectDidChange(root: URL?)
    /// Files changed on disk inside the open folder, as one batch of the window's project watcher.
    /// Systems never watch files themselves; they judge the paths they care about here.
    func filesDidChange(_ paths: Set<String>)
    /// Syncs again, asking for trust even if the user declined before.
    func reload()
    func dismissConfigurationChanges()
    func cancelSync()
    func cancelTasks()
    /// Runs project tasks through the console. No-op while busy.
    func runTasks(_ tasks: [String])
    /// Builds the whole project through the console (Build Project).
    func build()
    /// The window is closing: stop everything this project started.
    func stop()

    /// Contributions to the window's chrome, only while `isActive`.
    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow]
    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution]
    /// Buttons for the titlebar (Build Project).
    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem]
    /// The right-hand tool window's content.
    func makeSidebar() -> AnyView
    /// The bottom-panel tab that shows this system's console, when it has one. The status toast
    /// opens it while this system is the one being followed.
    var consoleTab: IDEBottomPanelTab? { get }
    /// Whether that console tab, and its tool-window entry, should be offered right now.
    var showsConsole: Bool { get }
    /// A diagram this system knows how to draw. Nil when `request` belongs to someone else.
    func loadDiagram(_ request: IDEDiagramRequest, settings: IDEDiagramSettings, workspace: IDEWorkspace) async -> IDEDiagramLoad?

    /// Why this system wants `root`, or nil when the folder is not its kind of project.
    func claim(root: URL) -> IDEProjectClaim?
}

extension IDEProjectSystem {
    func filesDidChange(_: Set<String>) {}
    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] { [] }
    var consoleTab: IDEBottomPanelTab? { nil }
    /// Correct for any system, but it reads `console`, so its readers follow every line. A system that streams
    /// output keeps one status and updates it when `console` changes, as the shipped ones do.
    var consoleStatus: IDEProjectConsoleStatus { IDEProjectConsoleStatus(following: console) }
    var showsConsole: Bool { isActive && (isBusy || consoleStatus.hasOutput) }
    func loadDiagram(
        _: IDEDiagramRequest, settings _: IDEDiagramSettings, workspace _: IDEWorkspace
    ) async -> IDEDiagramLoad? { nil }

    func claim(root: URL) -> IDEProjectClaim? {
        guard isActive else { return nil }
        return IDEProjectClaim(strength: .rootBuildFile, packageRoots: [root])
    }
}

/// The project systems of one window, in the order they claim a folder.
@MainActor
@Observable
final class IDEProjectSystems {
    let systems: [any IDEProjectSystem]
    private(set) var root: URL?

    init(_ systems: [any IDEProjectSystem]) {
        self.systems = systems
    }

    /// The system that owns the sidebar. The strongest claim wins. Equal claims keep registration
    /// order, which is today's Gradle-then-npm choice when both match the folder.
    var active: (any IDEProjectSystem)? {
        guard let root else { return nil }
        var chosen: (any IDEProjectSystem)?
        var chosenStrength: IDEProjectClaim.Strength?
        for system in systems {
            guard let claim = system.claim(root: root) else { continue }
            if let chosenStrength, claim.strength <= chosenStrength { continue }
            chosen = system
            chosenStrength = claim.strength
        }
        return chosen
    }

    /// The deepest package root among the active claims that contains `url`.
    func owner(of url: URL) -> URL? {
        guard let root else { return nil }
        let file = url.standardizedFileURL.path
        var best: URL?
        for system in systems {
            guard let claim = system.claim(root: root) else { continue }
            for package in claim.packageRoots {
                let base = package.standardizedFileURL
                let contains = file == base.path || file.hasPrefix(base.path + "/")
                if contains, best == nil || base.path.count > best!.path.count {
                    best = base
                }
            }
        }
        return best
    }

    /// Every system that recognized the open folder, in registration order. A folder can be a
    /// Gradle project and an npm project at once; each keeps its own console and tasks.
    var activeSystems: [any IDEProjectSystem] {
        systems.filter(\.isActive)
    }

    /// The first active system whose build files changed. The reload banner names this one and
    /// reloads only it.
    var pendingReload: (any IDEProjectSystem)? {
        activeSystems.first { $0.hasConfigurationChanges }
    }

    /// The system the status toast reads: the first one that is busy, otherwise ``active``.
    var statusSystem: (any IDEProjectSystem)? {
        systems.first { $0.isBusy } ?? active
    }

    var isBusy: Bool { systems.contains { $0.isBusy } }

    func system(id: String) -> (any IDEProjectSystem)? {
        systems.first { $0.id == id }
    }

    func start(environment: IDEProjectEnvironment) {
        for system in systems { system.environment = environment }
    }

    func projectDidChange(root: URL?) {
        self.root = root
        for system in systems { system.projectDidChange(root: root) }
    }

    func filesDidChange(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        for system in systems where system.isActive { system.filesDidChange(paths) }
    }

    func stop() {
        for system in systems.reversed() { system.stop() }
    }
}
