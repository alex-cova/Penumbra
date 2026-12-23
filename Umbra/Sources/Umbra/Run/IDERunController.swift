import EditorIntelligence
import Foundation
import JavaIntelligence

/// The Java launching the run controller asks for; `IDEJavaRunProvider` does it.
@MainActor
protocol IDEJavaLaunching: AnyObject {
    func launch(_ configuration: JavaRunConfiguration)
    func debugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool)
    func activeRunConfiguration() -> JavaRunConfiguration?
    func newConfigurationDraft() -> JavaRunConfiguration?
    func performRunCodeAction(_ command: CodeActionCommand, file: URL, source: @autoclosure () -> String)
    func chooseGradleRunTask(_ taskName: String, for prompt: IDEGradleRunTaskPrompt)
    func runHelp(fileURL: URL?) -> String
    func debugHelp(fileURL: URL?, canRun: Bool) -> String
    func canDebug(fileURL: URL?) -> Bool
}

extension IDEJavaRunProvider: IDEJavaLaunching {}

/// What Run asks of the window: the providers, the active document, the sessions and the Run tab.
@MainActor
protocol IDERunControllerHost: IDEProjectRoot, IDEEditorAccess {
    var runs: IDERunSessions { get }
    var runProviders: IDERunProviders { get }
    var javaLaunching: any IDEJavaLaunching { get }
    var runEligibility: IDERunEligibility { get }
    var activeRunProvider: (any IDERunProvider)? { get }
    func activeRunDocument() -> IDERunDocument?
    var runConfigurationStore: JavaRunConfigurationCatalog { get }
    var debugger: IDEDebuggerController { get }
    /// Asks again whether the Run button applies to the active file.
    func refreshRunAvailability()
    func showBottomTab(_ tab: IDEBottomPanelTab)
    func deselectBottomTab(_ tab: IDEBottomPanelTab)
    func isBottomTabSelected(_ tab: IDEBottomPanelTab) -> Bool
}

/// A program of a Swift package or Xcode project, as the run picker names it.
struct IDEPickedProgram: Hashable, Sendable {
    let providerID: String
    let name: String
}

/// The window's side of Run: the Run tab, the temporary and saved configurations and the Edit
/// Configurations dialog. What starting a program takes (validation, the before-launch steps, the
/// build, the JDK, the process) is the Java run provider's (`IDEJavaRunProvider`).
@MainActor @Observable
final class IDERunController {
    weak var host: (any IDERunControllerHost)?

    /// The last configuration Run launched in this project, restored across launches. Run Last
    /// Configuration reruns it, whatever file is active.
    var lastRunConfiguration: JavaRunConfiguration?
    /// Every run configuration of the project, for the toolbar picker.
    var runConfigurations: [JavaRunConfiguration] = []
    /// The working copy behind the Edit Configurations dialog; the dialog shows while it is set.
    var runConfigurationsEditor: IDERunConfigurationsEditor?
    /// Run or Debug was pressed in a Gradle module with neither `run` nor `bootRun`: the task
    /// picker shows while set.
    var gradleRunTaskPrompt: IDEGradleRunTaskPrompt?

    /// The program picked in the toolbar, kept per project on this Mac. It gives way to a run
    /// configuration selected or recorded after it.
    private(set) var pickedProgram: IDEPickedProgram?
    @ObservationIgnored private let defaults: UserDefaults
    static let pickedProgramKey = "umbra.run.pickedProgram"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func attach(host: any IDERunControllerHost) {
        self.host = host
    }

    /// The configuration the Edit Configurations dialog is open on. Setting one opens the dialog
    /// on it (a gutter's Modify Run Configuration…, a launch that needs fixing); `nil` closes it.
    var runConfigurationDraft: JavaRunConfiguration? {
        get {
            guard let editor = runConfigurationsEditor, let id = editor.selectedConfigurationID else {
                return nil
            }
            return editor.configurations.first { $0.id == id }
        }
        set { runConfigurationsEditor = newValue.map { makeRunConfigurationsEditor(highlighting: $0) } }
    }

    // MARK: - Programs

    /// Every program a run provider offers.
    var programs: [IDEPickedProgram] {
        host?.runProviders.providers.flatMap { provider in
            provider.programNames.map { IDEPickedProgram(providerID: provider.id, name: $0) }
        } ?? []
    }

    /// The picked program, while its project still has it.
    var currentProgram: IDEPickedProgram? {
        pickedProgram.flatMap { programs.contains($0) ? $0 : nil }
    }

    func pickedProgram(of providerID: String) -> String? {
        pickedProgram?.providerID == providerID ? pickedProgram?.name : nil
    }

    func pickProgram(_ name: String, of providerID: String) {
        let program = IDEPickedProgram(providerID: providerID, name: name)
        let changed = program != pickedProgram
        setPickedProgram(program)
        if changed { host?.refreshRunAvailability() }
    }

    func runCurrentProgram(mode: IDERunMode) {
        guard let program = currentProgram else { return }
        host?.runProviders.provider(id: program.providerID)?.runProgram(named: program.name, mode: mode)
    }

    func editCurrentProgramSettings() {
        guard let program = currentProgram else { return }
        host?.runProviders.provider(id: program.providerID)?.editProgramSettings(program.name)
    }

    private func setPickedProgram(_ program: IDEPickedProgram?) {
        pickedProgram = program
        guard let root = host?.projectRootURL?.standardizedFileURL.path else { return }
        var all = defaults.dictionary(forKey: Self.pickedProgramKey) ?? [:]
        all[root] = program.map {
            [$0.providerID, $0.name, lastRunConfiguration?.id.uuidString ?? ""]
        }
        defaults.set(all, forKey: Self.pickedProgramKey)
    }

    private func loadPickedProgram() {
        guard let root = host?.projectRootURL?.standardizedFileURL.path,
              let stored = defaults.dictionary(forKey: Self.pickedProgramKey)?[root] as? [String], stored.count == 3,
              stored[2] == (lastRunConfiguration?.id.uuidString ?? "")
        else {
            pickedProgram = nil
            return
        }
        pickedProgram = IDEPickedProgram(providerID: stored[0], name: stored[1])
    }

    // MARK: - The Run tab

    func closeRunSession(_ id: UUID) {
        guard let host else { return }
        host.runs.close(id)
        if !host.runs.hasContent, host.isBottomTabSelected(.run) { host.deselectBottomTab(.run) }
    }

    /// Runs `session` again in the same tab, with the settings it has now.
    func rerun(_ session: IDERunSession) {
        host?.runProviders.provider(id: session.providerID)?.rerun(session)
    }

    // MARK: - ⌥↩ Run actions

    /// Carries out a Run, Debug or Modify Run Configuration chosen in the ⌥↩ menu on a `main`, a
    /// test method or a test class of the active file.
    func performRunCodeAction(_ command: CodeActionCommand) {
        guard let host, let editor = host.activeEditor, let file = editor.url else { return }
        host.javaLaunching.performRunCodeAction(command, file: file, source: editor.textView.text)
    }

    // MARK: - Run and Debug actions

    var runHelp: String {
        guard let host else { return "" }
        let file = host.runEligibility.runFileURL
        return host.activeRunProvider?.runHelp(fileURL: file) ?? host.javaLaunching.runHelp(fileURL: file)
    }

    var debugHelp: String {
        guard let host else { return "" }
        let eligibility = host.runEligibility
        if let provider = host.activeRunProvider {
            return provider.debugHelp(fileURL: eligibility.runFileURL, canRun: eligibility.runFileCanRun)
        }
        return host.javaLaunching.debugHelp(fileURL: eligibility.runFileURL, canRun: eligibility.runFileCanRun)
    }

    var runFileCanDebug: Bool {
        guard let host, host.runEligibility.runFileCanRun else { return false }
        let file = host.runEligibility.runFileURL
        return host.activeRunProvider?.canDebug(fileURL: file) ?? host.javaLaunching.canDebug(fileURL: file)
    }

    var isRunActive: Bool {
        guard let host else { return false }
        return host.runProviders.hasActiveWork || host.debugger.java.isActive || host.debugger.dap.isActive
            || host.runs.isAnyActive
    }

    func runActiveFile() {
        startActiveFile(mode: .run)
    }

    func debugActiveFile() {
        guard runFileCanDebug else { return }
        startActiveFile(mode: .debug)
    }

    /// The play and bug buttons: what the active file's run provider starts by default.
    private func startActiveFile(mode: IDERunMode) {
        guard let host, host.runEligibility.runFileCanRun, let provider = host.activeRunProvider,
              let document = host.activeRunDocument() else { return }
        provider.run(document, mode: mode)
    }

    func stopRunning() {
        guard let host else { return }
        host.runProviders.stopAll()
        host.runs.stopAll()
        let debugger = host.debugger
        if debugger.java.isActive || debugger.dap.isActive || debugger.gradleDebugActive || debugger.java.attachOutput == .maven {
            debugger.stop()
        }
    }

    func chooseGradleRunTask(_ taskName: String) {
        guard let prompt = gradleRunTaskPrompt else { return }
        gradleRunTaskPrompt = nil
        host?.javaLaunching.chooseGradleRunTask(taskName, for: prompt)
    }

    func dismissGradleRunTaskPrompt() {
        gradleRunTaskPrompt = nil
    }

    var canRunLast: Bool { currentProgram != nil || lastRunConfiguration != nil }

    /// Reruns the picked program or the last launched configuration, whatever file is active.
    func runLastRunConfiguration() {
        if currentProgram != nil { return runCurrentProgram(mode: .run) }
        guard let lastRunConfiguration else { return }
        host?.javaLaunching.launch(lastRunConfiguration)
    }

    /// Debug the last run configuration, else the active file's (Run ▸ Debug).
    func debugLastConfiguration() {
        if currentProgram != nil { return runCurrentProgram(mode: .debug) }
        guard let host, var configuration = lastRunConfiguration ?? host.javaLaunching.activeRunConfiguration() else { return }
        configuration.launchMode = .debug
        host.javaLaunching.debugLaunch(configuration, skippingBeforeLaunch: false)
    }

    /// Runs (or debugs) what the caret is in, through the active document's run provider. Anywhere
    /// else, and in a file with no run provider, it repeats the last configuration, so the key is
    /// never dead.
    func runInContext(debug: Bool) {
        Task { @MainActor [self] in
            if let provider = host?.activeRunProvider, let document = host?.activeRunDocument(),
               await provider.runInContext(document, mode: debug ? .debug : .run) {
                return
            }
            if debug { debugLastConfiguration() } else { runLastRunConfiguration() }
        }
    }

    // MARK: - Run configuration picker

    func refreshLastRunConfiguration() {
        guard let host else { return }
        lastRunConfiguration = host.runConfigurationStore.last(forProject: host.projectRootURL)
        runConfigurations = host.runConfigurationStore.configurations(forProject: host.projectRootURL)
        loadPickedProgram()
    }

    /// Makes `id` the selected configuration without running it.
    func selectRunConfiguration(_ id: UUID) {
        guard let host else { return }
        setPickedProgram(nil)
        host.runConfigurationStore.select(id, forProject: host.projectRootURL)
        refreshLastRunConfiguration()
    }

    /// Runs the configuration `id` from the picker, selecting it.
    func runRunConfiguration(_ id: UUID) {
        guard let configuration = runConfigurations.first(where: { $0.id == id }) else { return }
        setPickedProgram(nil)
        host?.javaLaunching.launch(configuration)
    }

    func duplicateRunConfiguration(_ id: UUID) {
        guard let host else { return }
        host.runConfigurationStore.duplicate(id, forProject: host.projectRootURL)
        refreshLastRunConfiguration()
    }

    func deleteRunConfiguration(_ id: UUID) {
        guard let host else { return }
        host.runConfigurationStore.delete(id, forProject: host.projectRootURL)
        refreshLastRunConfiguration()
    }

    var hasTemporaryRunConfigurationSelected: Bool { lastRunConfiguration?.isTemporary == true }

    func saveSelectedTemporaryRunConfiguration() {
        if let id = lastRunConfiguration?.id { saveTemporaryRunConfiguration(id) }
    }

    /// Save Configuration: keeps a temporary configuration of the picker.
    func saveTemporaryRunConfiguration(_ id: UUID) {
        guard let host else { return }
        host.runConfigurationStore.makePermanent(id, forProject: host.projectRootURL)
        refreshLastRunConfiguration()
    }

    // MARK: - Edit Configurations

    /// The dialog's working copy: every configuration of the project and the templates, opened on
    /// `draft` (added as a new entry when it is not saved yet).
    func makeRunConfigurationsEditor(highlighting draft: JavaRunConfiguration?) -> IDERunConfigurationsEditor {
        var configurations: [JavaRunConfiguration] = []
        var templates: [JavaRunConfiguration.Kind: JavaRunConfiguration] = [:]
        if let host {
            let root = host.projectRootURL
            configurations = host.runConfigurationStore.configurations(forProject: root)
            for kind in JavaRunConfiguration.Kind.allCases {
                templates[kind] = host.runConfigurationStore.template(for: kind, forProject: root)
            }
        }
        return IDERunConfigurationsEditor(configurations: configurations, templates: templates, highlighting: draft)
    }

    /// Writes the dialog's changes to the stores and refreshes the picker. `select` becomes the
    /// selected configuration, so Run Last Configuration repeats what was just edited.
    func applyRunConfigurationEdits(_ changes: IDERunConfigurationsEditor.Changes, select: UUID?) {
        guard let host else { return }
        let root = host.projectRootURL
        for id in changes.deleted { host.runConfigurationStore.delete(id, forProject: root) }
        for configuration in changes.saved { host.runConfigurationStore.save(configuration, forProject: root) }
        for template in changes.templates { host.runConfigurationStore.setTemplate(template, forProject: root) }
        if let select { host.runConfigurationStore.select(select, forProject: root) }
        refreshLastRunConfiguration()
    }

    /// Opens the run configuration sheet for the active file's launch, or for the last one when
    /// the active file can't be launched.
    func editRunConfiguration() {
        runConfigurationsEditor = makeRunConfigurationsEditor(
            highlighting: host?.javaLaunching.activeRunConfiguration() ?? lastRunConfiguration
        )
    }

    func editRunConfiguration(_ id: UUID) {
        guard let configuration = runConfigurations.first(where: { $0.id == id }) else { return }
        runConfigurationDraft = configuration
    }

    func newRunConfiguration() {
        let draft = host?.javaLaunching.newConfigurationDraft()
        let editor = makeRunConfigurationsEditor(highlighting: nil)
        editor.add(kind: draft?.kind ?? .gradle, target: draft?.target ?? .gradleRun(projectPath: ":"))
        runConfigurationsEditor = editor
    }

    var canEditRunConfiguration: Bool {
        host?.projectRootURL != nil || host?.runEligibility.runFileCanRun == true || lastRunConfiguration != nil
    }

    func dismissRunConfigurationSheet() {
        runConfigurationsEditor = nil
    }
}
