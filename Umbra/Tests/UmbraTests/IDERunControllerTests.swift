import EditorIntelligence
import JavaIntelligence
import XCTest
@testable import Umbra

/// Run's configurations and actions over a recording host and a throwaway configuration store.
@MainActor
final class IDERunControllerTests: XCTestCase, @unchecked Sendable {
    private final class FakeLaunching: IDEJavaLaunching {
        var launched: [UUID] = []
        var debugged: [JavaRunConfiguration] = []
        var chosenTasks: [String] = []
        var active: JavaRunConfiguration?

        func launch(_ configuration: JavaRunConfiguration) { launched.append(configuration.id) }
        func debugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool) { debugged.append(configuration) }
        func activeRunConfiguration() -> JavaRunConfiguration? { active }
        func newConfigurationDraft() -> JavaRunConfiguration? { nil }
        func performRunCodeAction(_ command: CodeActionCommand, file: URL, source: @autoclosure () -> String) {}
        func chooseGradleRunTask(_ taskName: String, for prompt: IDEGradleRunTaskPrompt) { chosenTasks.append(taskName) }
        func runHelp(fileURL: URL?) -> String { "run help" }
        func debugHelp(fileURL: URL?, canRun: Bool) -> String { "debug help" }
        func canDebug(fileURL: URL?) -> Bool { true }
    }

    private final class FakeProgramProvider: IDERunProvider {
        let id = "fake"
        let languageIdentifiers: Set<String> = ["swift"]
        var programNames = ["App", "Tool"]
        var started: [String] = []
        var edited: [String] = []
        var hasActiveWork: Bool { false }
        func canRun(_ document: IDERunDocument) -> Bool { true }
        func canDebug(fileURL: URL?) -> Bool { true }
        func runHelp(fileURL: URL?) -> String { "" }
        func debugHelp(fileURL: URL?, canRun: Bool) -> String { "" }
        func run(_ document: IDERunDocument, mode: IDERunMode) {}
        func runInContext(_ document: IDERunDocument, mode: IDERunMode) async -> Bool { false }
        func rerun(_ session: IDERunSession) {}
        func stop() {}
        func runProgram(named name: String, mode: IDERunMode) { started.append("\(mode) \(name)") }
        func editProgramSettings(_ program: String) { edited.append(program) }
    }

    private final class FakeHost: FakeEditorWindow, IDERunControllerHost {
        let runs = IDERunSessions()
        let programs = FakeProgramProvider()
        lazy var runProviders = IDERunProviders([programs])
        let launching = FakeLaunching()
        var javaLaunching: any IDEJavaLaunching { launching }
        let runEligibility = IDERunEligibility()
        var activeRunProvider: (any IDERunProvider)? { nil }
        var runConfigurationStore: JavaRunConfigurationCatalog
        let debugger = IDEDebuggerController()
        var shown: [IDEBottomPanelTab] = []
        var deselected: [IDEBottomPanelTab] = []
        var selectedTab: IDEBottomPanelTab?

        init(root: URL, store: URL) {
            runConfigurationStore = JavaRunConfigurationCatalog(store: JavaRunConfigurationStore(storeURL: store))
            super.init(root: root)
        }

        var availabilityRefreshes = 0
        func refreshRunAvailability() { availabilityRefreshes += 1 }
        func activeRunDocument() -> IDERunDocument? { nil }
        func showBottomTab(_ tab: IDEBottomPanelTab) { shown.append(tab) }
        func deselectBottomTab(_ tab: IDEBottomPanelTab) { deselected.append(tab) }
        func isBottomTabSelected(_ tab: IDEBottomPanelTab) -> Bool { selectedTab == tab }
    }

    private var directory: URL!
    private var host: FakeHost!
    private var run: IDERunController!
    private var defaults: UserDefaults!
    private let suite = "run-controller-tests-\(UUID().uuidString)"

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("run-controller-\(UUID().uuidString)")
        let project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        host = FakeHost(root: project, store: directory.appendingPathComponent("store.json"))
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        run = IDERunController(defaults: defaults)
        run.attach(host: host)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    func testThePickedProgramIsWhatRunLastAndDebugLastStart() {
        XCTAssertEqual(run.programs.map(\.name), ["App", "Tool"])
        XCTAssertFalse(run.canRunLast)
        run.pickProgram("Tool", of: "fake")
        XCTAssertEqual(host.availabilityRefreshes, 1)
        XCTAssertTrue(run.canRunLast)
        run.runLastRunConfiguration()
        run.debugLastConfiguration()
        run.editCurrentProgramSettings()
        XCTAssertEqual(host.programs.started, ["run Tool", "debug Tool"])
        XCTAssertEqual(host.programs.edited, ["Tool"])
    }

    func testThePickedProgramIsKeptPerProjectAndGivesWayToAConfiguration() {
        run.pickProgram("Tool", of: "fake")
        let reopened = IDERunController(defaults: defaults)
        reopened.attach(host: host)
        reopened.refreshLastRunConfiguration()
        XCTAssertEqual(reopened.currentProgram?.name, "Tool")

        let saved = configuration("Main")
        host.runConfigurationStore.save(saved, forProject: host.projectRootURL)
        host.runConfigurationStore.select(saved.id, forProject: host.projectRootURL)
        run.refreshLastRunConfiguration()
        XCTAssertNil(run.currentProgram, "a configuration recorded later is what Run Last repeats")
    }

    func testAProgramThatNoLongerExistsIsNotCurrent() {
        run.pickProgram("Tool", of: "fake")
        host.programs.programNames = ["App"]
        XCTAssertNil(run.currentProgram)
    }

    private func configuration(_ name: String) -> JavaRunConfiguration {
        JavaRunConfiguration(name: name, target: .singleFile(path: "/p/\(name).java"))
    }

    private func save(_ configurations: [JavaRunConfiguration], select: UUID?) {
        run.applyRunConfigurationEdits(.init(saved: configurations, deleted: [], templates: []), select: select)
    }

    func testEditsReachTheStoreAndThePicker() {
        let first = configuration("A"), second = configuration("B")
        save([first, second], select: second.id)

        XCTAssertEqual(run.runConfigurations.map(\.name), ["A", "B"])
        XCTAssertEqual(run.lastRunConfiguration?.id, second.id)

        run.applyRunConfigurationEdits(.init(saved: [], deleted: [second.id], templates: []), select: first.id)

        XCTAssertEqual(run.runConfigurations.map(\.name), ["A"])
        XCTAssertEqual(run.lastRunConfiguration?.id, first.id)
    }

    func testThePickerSelectsDuplicatesAndDeletes() {
        let first = configuration("A"), second = configuration("B")
        save([first, second], select: first.id)

        run.selectRunConfiguration(second.id)
        XCTAssertEqual(run.lastRunConfiguration?.id, second.id)
        XCTAssertTrue(host.launching.launched.isEmpty, "selecting does not run")

        run.duplicateRunConfiguration(first.id)
        XCTAssertEqual(run.runConfigurations.count, 3)

        run.deleteRunConfiguration(first.id)
        XCTAssertEqual(run.runConfigurations.count, 2)

        run.runRunConfiguration(second.id)
        XCTAssertEqual(host.launching.launched, [second.id])
    }

    func testRunLastAndDebugLastUseTheSelectedConfiguration() {
        run.runLastRunConfiguration()
        run.debugLastConfiguration()
        XCTAssertTrue(host.launching.launched.isEmpty)
        XCTAssertTrue(host.launching.debugged.isEmpty)

        let saved = configuration("A")
        save([saved], select: saved.id)
        run.runLastRunConfiguration()
        run.debugLastConfiguration()

        XCTAssertEqual(host.launching.launched, [saved.id])
        XCTAssertEqual(host.launching.debugged.map(\.id), [saved.id])
        XCTAssertEqual(host.launching.debugged.map(\.launchMode), [.debug])
    }

    func testRunInContextWithNoProviderRepeatsTheLastConfiguration() async {
        let saved = configuration("A")
        save([saved], select: saved.id)

        run.runInContext(debug: false)
        for _ in 0..<100 where host.launching.launched.isEmpty { await Task.yield() }

        XCTAssertEqual(host.launching.launched, [saved.id])
    }

    func testTheDraftOpensAndClosesTheDialog() {
        XCTAssertNil(run.runConfigurationsEditor)
        let saved = configuration("A")
        save([saved], select: saved.id)

        run.editRunConfiguration(saved.id)
        XCTAssertEqual(run.runConfigurationDraft?.id, saved.id)

        run.dismissRunConfigurationSheet()
        XCTAssertNil(run.runConfigurationDraft)
    }

    func testAGradleTaskChoiceNeedsAPrompt() {
        run.chooseGradleRunTask("run")
        XCTAssertTrue(host.launching.chosenTasks.isEmpty)
    }

    func testClosingTheLastSessionLeavesTheRunTab() {
        host.selectedTab = .run
        run.closeRunSession(UUID())
        XCTAssertEqual(host.deselected, [.run])
    }
}
