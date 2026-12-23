import AppKit
import JavaIntelligence
import SubprocessKit
import SwiftIntelligence

/// Arguments, a working directory and environment variables for one program, used by Run, Debug
/// and Profile. All empty leaves a SwiftPM launch as `swift run --skip-build`.
struct IDESwiftLaunchSettings: Equatable, Sendable {
    var arguments: String = ""
    var workingDirectory: String?
    /// `NAME=value` pairs separated by spaces, quoted like arguments when a value has one.
    var environment: String = ""

    /// The variables added to the program's environment. A word without `=` is ignored.
    var environmentVariables: [String: String] {
        var variables: [String: String] = [:]
        for word in JavaCommandLine.split(environment) {
            guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { continue }
            variables[String(word[..<equals])] = String(word[word.index(after: equals)...])
        }
        return variables
    }

    var programArguments: [String] { JavaCommandLine.split(arguments) }

    /// Where both Swift run providers keep them: `[root#program: [arguments, directory, environment]]`.
    static let defaultsKey = "umbra.swift.launchSettings"

    static func load(key: String, from defaults: UserDefaults) -> IDESwiftLaunchSettings {
        guard let entry = defaults.dictionary(forKey: defaultsKey)?[key] as? [String: String]
        else { return IDESwiftLaunchSettings() }
        return IDESwiftLaunchSettings(arguments: entry["arguments"] ?? "", workingDirectory: entry["directory"],
                                      environment: entry["environment"] ?? "")
    }

    func save(key: String, to defaults: UserDefaults) {
        var all = defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        var entry: [String: String] = [:]
        if !arguments.isEmpty { entry["arguments"] = arguments }
        if let workingDirectory, !workingDirectory.isEmpty { entry["directory"] = workingDirectory }
        if !environment.isEmpty { entry["environment"] = environment }
        all[key] = entry.isEmpty ? nil : entry
        defaults.set(all, forKey: Self.defaultsKey)
    }

    /// The Launch Settings dialog for `program`. Nil when cancelled.
    @MainActor
    func prompt(program: String, rootName: String, in window: NSWindow?) async -> IDESwiftLaunchSettings? {
        func field(_ value: String, _ placeholder: String) -> NSTextField {
            let field = NSTextField(string: value)
            field.placeholderString = placeholder
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.setAccessibilityLabel(placeholder)
            return field
        }
        let argumentsField = field(arguments, "Program arguments")
        let directoryField = field(workingDirectory ?? "", "Working directory (\(rootName) folder)")
        let environmentField = field(environment, "NAME=value, space separated")
        let stack = NSStackView(views: [
            NSTextField(labelWithString: "Program arguments"), argumentsField,
            NSTextField(labelWithString: "Working directory, absolute or inside the \(rootName)"), directoryField,
            NSTextField(labelWithString: "Environment variables"), environmentField
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 380, height: 156)
        environmentField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        argumentsField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        directoryField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        var alert = IDEAlert(
            title: "Launch Settings for “\(program)”",
            detail: "Used by Run, Debug and Profile on this Mac.",
            buttons: [.init(title: "Save"), .init(title: "Cancel")]
        )
        alert.accessory = stack
        alert.initialFirstResponder = argumentsField
        guard await alert.present(in: window) == 0 else { return nil }
        return IDESwiftLaunchSettings(
            arguments: argumentsField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            workingDirectory: directoryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            environment: environmentField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// A relative directory is inside the package. An absolute one is used as given. Empty stays the package.
    func directory(package root: URL) -> URL {
        guard let workingDirectory, !workingDirectory.isEmpty else { return root }
        if workingDirectory.hasPrefix("/") { return URL(fileURLWithPath: workingDirectory).standardizedFileURL }
        return root.appendingPathComponent(workingDirectory, isDirectory: true).standardizedFileURL
    }
}

/// Run, Run in Context and the gutter's play buttons for Swift files in a SwiftPM package.
///
/// A program is built through the project system first, so the compiler's problems reach Problems
/// and the SwiftPM console, and then started with `swift run --skip-build` as a Run-tab session
/// (interactive input, Stop, Rerun). Tests run as `swift test --filter …` with an xunit file the
/// Java report parser reads, so they land in Test Results. An executable target debugs through
/// `lldb-dap`. A test builds the test bundle and launches `xctest` under the same adapter.
@MainActor
final class IDESwiftRunProvider: IDERunProvider {
    let id = "swiftpm"
    let languageIdentifiers: Set<String> = ["swift"]
    let swiftPM: IDESwiftPMProjectSystem
    weak var workspace: IDEWorkspace?

    /// One identity per program, so a rerun takes over the tab of the last run of it.
    private var configurationIDs: [String: UUID] = [:]
    /// Where launch settings are kept.
    private let defaults: UserDefaults
    static let launchSettingsKey = IDESwiftLaunchSettings.defaultsKey
    private var lastTest: TestRun?

    private struct TestRun {
        let id = UUID()
        var title: String
        var filters: [String]
        var coverage = false
    }

    init(swiftPM: IDESwiftPMProjectSystem, workspace: IDEWorkspace, defaults: UserDefaults = .standard) {
        self.swiftPM = swiftPM
        self.workspace = workspace
        self.defaults = defaults
    }

    /// What Run uses for `executable` when the user has set arguments or a working directory.
    func setLaunchSettings(_ settings: IDESwiftLaunchSettings, for executable: String) {
        guard let key = launchKey(executable) else { return }
        settings.save(key: key, to: defaults)
    }

    func launchSettings(for executable: String) -> IDESwiftLaunchSettings {
        guard let key = launchKey(executable) else { return IDESwiftLaunchSettings() }
        return IDESwiftLaunchSettings.load(key: key, from: defaults)
    }

    private func launchKey(_ executable: String) -> String? {
        swiftPM.rootURL.map { $0.standardizedFileURL.path + "#" + executable }
    }

    /// Run ▸ Edit Launch Settings…: for the program Run would start from `fileURL`.
    func editLaunchSettings(fileURL: URL?) {
        guard let workspace else { return }
        var program: String?
        if case .executable(let name)? = context(for: fileURL) {
            program = name
        } else if case .executable(let name)? = context(for: nil) {
            program = name
        }
        guard let program else {
            workspace.reportRunProblem("This package has no program to configure.")
            return
        }
        editProgramSettings(program)
    }

    // MARK: Programs of the run picker

    var programNames: [String] { swiftPM.isActive ? swiftPM.manifest?.executableNames ?? [] : [] }

    func runProgram(named name: String, mode: IDERunMode) {
        if mode == .debug { debugExecutable(name) } else { runExecutable(name) }
    }

    func editProgramSettings(_ program: String) {
        guard let workspace else { return }
        let current = launchSettings(for: program)
        Task {
            guard let edited = await current.prompt(program: program, rootName: "package", in: workspace.window) else { return }
            setLaunchSettings(edited, for: program)
        }
    }

    // MARK: Availability

    enum Context {
        case executable(String)
        case tests(target: String)
    }

    /// What Run does for a file: its target's program, the package's only program, or its tests.
    func context(for url: URL?) -> Context? {
        guard swiftPM.isActive, let manifest = swiftPM.manifest, let root = swiftPM.rootURL else { return nil }
        if let url, let module = manifest.moduleResolver(root: root)(url), let target = manifest.target(named: module) {
            switch target.kind {
            case .test:
                return .tests(target: target.name)
            case .executable:
                return .executable(target.name)
            default:
                break
            }
        }
        // A library's file runs the picked program, else the package's only one.
        let executables = manifest.executableNames
        if let picked = workspace?.run.pickedProgram(of: id), executables.contains(picked) { return .executable(picked) }
        if executables.count == 1, let name = executables.first { return .executable(name) }
        if let first = executables.first, url == nil { return .executable(first) }
        return nil
    }

    func canRun(_ document: IDERunDocument) -> Bool {
        guard let language = document.languageIdentifier, languageIdentifiers.contains(language) else { return false }
        return context(for: document.url) != nil
    }

    func canDebug(fileURL: URL?) -> Bool {
        switch context(for: fileURL) {
        case .executable, .tests: return true
        case nil: return false
        }
    }

    func runHelp(fileURL: URL?) -> String {
        switch context(for: fileURL) {
        case .executable(let name)?: return "Run \(name)"
        case .tests(let target)?: return "Run tests of \(target)"
        case nil: return "Run (no executable target in this package)"
        }
    }

    func debugHelp(fileURL: URL?, canRun _: Bool) -> String {
        switch context(for: fileURL) {
        case .executable(let name)?: return "Debug \(name)"
        case .tests(let target)?: return "Debug tests of \(target)"
        case nil: return "Debug (no executable or test target in this package)"
        }
    }

    // MARK: Runnable locations

    func runnableLocations(in document: IDERunDocument) async -> [IDERunnableLocation] {
        guard let workspace, let parsed = SwiftAnalysis.parse(document.text) else { return [] }
        var locations: [IDERunnableLocation] = []
        func line(of bytes: Range<Int>) -> Int { parsed.text.position(atByte: bytes.lowerBound).line + 1 }

        if document.url?.lastPathComponent == "main.swift", context(for: document.url).map({
            if case .executable = $0 { return true }
            return false
        }) == true {
            locations.append(IDERunnableLocation(kind: .entryPoint, line: 1, title: "main"))
        }
        let xcTestCases = Set(await workspace.swiftSupport.index.descendants(of: "XCTestCase", visibleFrom: document.url).map(\.declaration.name))

        func visit(_ declarations: [SwiftFileModel.Declaration]) {
            for declaration in declarations {
                guard declaration.kind == .class || declaration.kind == .struct || declaration.kind == .actor
                    || declaration.kind == .enum else { continue }
                if declaration.attributes.contains("main") {
                    locations.append(IDERunnableLocation(kind: .entryPoint, line: line(of: declaration.nameBytes), title: "\(declaration.name).main()"))
                }
                let isXCTest = declaration.inherits.contains("XCTestCase") || xcTestCases.contains(declaration.name)
                let isSuite = declaration.attributes.contains("Suite")
                var tests: [IDERunnableLocation] = []
                for member in declaration.members where member.kind == .function {
                    let isXCTestMethod = isXCTest && member.name.hasPrefix("test") && member.parameters.isEmpty
                    if isXCTestMethod || member.attributes.contains("Test") {
                        tests.append(IDERunnableLocation(kind: .test, line: line(of: member.nameBytes), title: "\(member.name)()"))
                    }
                }
                if isXCTest || isSuite || !tests.isEmpty {
                    locations.append(IDERunnableLocation(kind: .testGroup, line: line(of: declaration.nameBytes), title: declaration.name))
                    locations.append(contentsOf: tests)
                }
                visit(declaration.members)
            }
        }
        visit(parsed.model.declarations)
        // Free `@Test` functions.
        for declaration in parsed.model.declarations where declaration.kind == .function && declaration.attributes.contains("Test") {
            locations.append(IDERunnableLocation(kind: .test, line: line(of: declaration.nameBytes), title: "\(declaration.name)()"))
        }
        // SwiftUI previews of a file in a code target: the gutter opens the canvas on one.
        if let url = document.url, workspace.swiftUIPreview.canPreview(file: url) {
            for block in SwiftPreviewExtractor.extract(from: parsed) {
                locations.append(IDERunnableLocation(kind: .preview(index: block.index), line: block.line, title: block.displayName))
            }
        }
        return locations.sorted { $0.line < $1.line }
    }

    // MARK: Running

    func run(_ document: IDERunDocument, mode: IDERunMode) {
        guard workspace != nil else { return }
        switch context(for: document.url) {
        case .executable(let name)?:
            if mode == .debug { debugExecutable(name) } else { runExecutable(name) }
        case .tests(let target)?:
            if mode == .debug {
                debugTests(
                    title: target, filters: ["\(target)."],
                    framework: IDESwiftTestLaunch.framework(of: document.text, line: nil)
                )
            } else {
                runTests(title: target, filters: ["\(target)."])
            }
        case nil: break
        }
    }

    func run(_ document: IDERunDocument, location: IDERunnableLocation, mode: IDERunMode) {
        guard workspace != nil else { return }
        switch location.kind {
        case .entryPoint:
            if case .executable(let name)? = context(for: document.url) {
                if mode == .debug { debugExecutable(name) } else { runExecutable(name) }
            }
        case .test, .testGroup:
            let filter = testFilter(for: location, in: document)
            if mode == .debug {
                debugTests(
                    title: location.title, filters: [filter],
                    framework: IDESwiftTestLaunch.framework(of: document.text, line: location.line)
                )
            } else {
                runTests(title: location.title, filters: [filter])
            }
        case .preview(let index):
            workspace?.swiftUIPreview.show(blockIndex: index)
        }
    }

    func runInContext(_ document: IDERunDocument, mode: IDERunMode) async -> Bool {
        guard workspace != nil else { return false }
        let locations = await runnableLocations(in: document)
        guard let parsed = SwiftAnalysis.parse(document.text) else { return false }
        let caretLine = parsed.text.position(utf16: document.caretUTF16Offset).line + 1
        // The nearest place at or above the caret: a test method inside a class beats the class. A
        // preview is not something to run.
        let runnable = locations.filter {
            if case .preview = $0.kind { return false }
            return true
        }
        if let location = runnable.last(where: { $0.line <= caretLine }) {
            if mode == .debug, case .preview = location.kind { return false }
            run(document, location: location, mode: mode)
            return true
        }
        return false
    }

    func rerun(_ session: IDERunSession) {
        guard workspace != nil else { return }
        if let profile = session.payload as? ProfilePayload {
            profileExecutable(profile.name)
        } else if let name = session.payload as? String {
            runExecutable(name)
        }
    }

    var hasActiveWork: Bool { swiftPM.isRunningTasks }

    func stop() {
        swiftPM.cancelTasks()
    }

    // MARK: Programs

    func runExecutable(_ name: String) {
        guard let workspace else { return }
        if swiftPM.isRunningTasks {
            workspace.reportRunProblem("SwiftPM is busy; wait for it or stop it first.")
            return
        }
        workspace.run.pickProgram(name, of: id)
        let build = IDESwiftPMInvocation(title: "swift build --product \(name)", arguments: ["build", "--product", name])
        swiftPM.run([build]) { [weak self] outcomes in
            guard let self, outcomes.first?.succeeded == true else { return }
            self.startSession(for: name)
        }
    }

    private func startSession(for name: String) {
        guard let workspace, let root = swiftPM.rootURL else { return }
        let key = root.path + "#" + name
        let configurationID = configurationIDs[key] ?? UUID()
        configurationIDs[key] = configurationID
        let environment = swiftPM.launchEnvironment
        _ = workspace.runs.start(IDERunRequest(
            id: configurationID, title: name, providerID: id, payload: name, allowsMultipleInstances: false,
            prepare: { session in
                guard let swift = IDESwiftPMProjectSystem.resolveSwift(environment: environment) else {
                    session.fail("No swift found on PATH.")
                    return
                }
                let settings = self.launchSettings(for: name)
                let programArguments = settings.programArguments
                let directory = settings.directory(package: root)
                var launchArguments = ["run"]
                if directory.path != root.standardizedFileURL.path {
                    launchArguments += ["--package-path", root.path]
                }
                launchArguments += ["--skip-build", name]
                launchArguments.append(contentsOf: programArguments)
                session.start(IDEProcessLaunch(
                    executable: URL(fileURLWithPath: swift),
                    arguments: launchArguments,
                    workingDirectory: directory,
                    environment: (environment ?? ProcessInfo.processInfo.environment)
                        .merging(settings.environmentVariables) { _, new in new },
                    displayCommand: "swift " + launchArguments.joined(separator: " ")
                ))
            }
        ))
        workspace.showRunTab()
    }

    /// Builds the executable and attaches `lldb-dap`. The binary is the product in `swift build --show-bin-path`.
    private func debugExecutable(_ name: String) {
        guard let workspace else { return }
        if swiftPM.isRunningTasks {
            workspace.reportRunProblem("SwiftPM is busy; wait for it or stop it first.")
            return
        }
        workspace.run.pickProgram(name, of: id)
        workspace.debugger.reconfigureSessions()
        workspace.debugger.dap.beginLaunch(of: name)
        workspace.bottomTabs.show(.debug)
        let build = IDESwiftPMInvocation(title: "swift build --product \(name)", arguments: ["build", "--product", name])
        let locate = IDESwiftPMInvocation(
            title: "swift build --show-bin-path",
            arguments: ["build", "--product", name, "--show-bin-path"],
            collectsDiagnostics: false
        )
        swiftPM.run([build, locate]) { [weak self] outcomes in
            guard let self, let workspace = self.workspace else { return }
            guard outcomes.count == 2, outcomes[0].succeeded, outcomes[1].succeeded,
                  let directory = Self.binDirectory(in: outcomes[1].output) else {
                workspace.debugger.dap.noteFailure("The debug build did not produce a binary.")
                return
            }
            let binary = URL(fileURLWithPath: directory).appendingPathComponent(name)
            guard FileManager.default.isExecutableFile(atPath: binary.path) else {
                workspace.debugger.dap.noteFailure("No executable at \(binary.path).")
                return
            }
            let lines = workspace.debugger.enabledLineBreakpointsByPath()
            let root = self.swiftPM.rootURL ?? binary.deletingLastPathComponent()
            let settings = self.launchSettings(for: name)
            let userPath = UserDefaults.standard.string(forKey: "umbra.lldbDapPath")
                ?? ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
            Task {
                guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
                    workspace.debugger.dap.noteFailure("lldb-dap was not found.")
                    return
                }
                await workspace.debugger.dap.launch(
                    adapterPath: adapter, program: binary, workingDirectory: settings.directory(package: root),
                    lineBreakpoints: lines, arguments: settings.programArguments,
                    environment: settings.environmentVariables
                )
            }
        }
    }

    /// Builds the test bundle and starts it under `lldb-dap` with the gutter's filter:
    /// `xctest -XCTest Class/method bundle` for XCTest, `swiftpm-testing-helper` for Swift Testing.
    private func debugTests(title: String, filters: [String], framework: IDESwiftTestLaunch.Framework) {
        guard let workspace else { return }
        if swiftPM.isRunningTasks {
            workspace.reportRunProblem("SwiftPM is busy; wait for it or stop it first.")
            return
        }
        let filter = filters.first ?? ""
        workspace.debugger.reconfigureSessions()
        workspace.debugger.dap.beginLaunch(of: title)
        workspace.bottomTabs.show(.debug)
        let build = IDESwiftPMInvocation(title: "swift build --build-tests", arguments: ["build", "--build-tests"])
        let locate = IDESwiftPMInvocation(
            title: "swift build --build-tests --show-bin-path",
            arguments: ["build", "--build-tests", "--show-bin-path"],
            collectsDiagnostics: false
        )
        swiftPM.run([build, locate]) { [weak self] outcomes in
            guard let self, let workspace = self.workspace else { return }
            guard outcomes.count == 2, outcomes[0].succeeded, outcomes[1].succeeded,
                  let directory = Self.binDirectory(in: outcomes[1].output),
                  let bundle = Self.testBundle(in: directory, filter: filter) else {
                workspace.debugger.dap.noteFailure("The debug build did not produce a test bundle.")
                return
            }
            let lines = workspace.debugger.enabledLineBreakpointsByPath()
            let root = self.swiftPM.rootURL ?? bundle.deletingLastPathComponent()
            let userPath = UserDefaults.standard.string(forKey: "umbra.lldbDapPath")
                ?? ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
            let swift = IDESwiftPMProjectSystem.resolveSwift(environment: self.swiftPM.launchEnvironment)
            Task {
                await workspace.debugger.dap.launchTests(
                    framework: framework, filter: filter, bundle: bundle,
                    productsDirectory: URL(fileURLWithPath: directory), workingDirectory: root,
                    lineBreakpoints: lines, userPath: userPath, swift: swift)
            }
        }
    }

    /// `Class/method` for `xctest -XCTest`. A module-only filter runs every test in the bundle.
    static func xctestIdentifier(from filter: String) -> String {
        let trimmed = filter.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let pieces = trimmed.split(separator: "/", maxSplits: 1).map(String.init)
        guard let type = pieces.first, !type.isEmpty else { return "" }
        if !type.contains("."), pieces.count == 1 { return "" }
        let name = type.split(separator: ".").last.map(String.init) ?? type
        if pieces.count == 2 { return "\(name)/\(pieces[1])" }
        return type.contains(".") ? name : ""
    }

    /// Arguments after the `xctest` executable: the identifier, then the built bundle.
    static func xctestArguments(filter: String, bundle: URL) -> [String] {
        let identifier = xctestIdentifier(from: filter)
        if identifier.isEmpty { return [bundle.path] }
        return ["-XCTest", identifier, bundle.path]
    }

    /// The `.xctest` product for the filter's module, or the only bundle in the products directory.
    static func testBundle(in directory: String, filter: String) -> URL? {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        let bundles = contents.filter { $0.pathExtension == "xctest" }
        let module = filter.split(separator: "/").first.map(String.init)?.split(separator: ".").first.map(String.init) ?? ""
        if let match = bundles.first(where: { $0.deletingPathExtension().lastPathComponent == module }) {
            return match
        }
        return bundles.count == 1 ? bundles[0] : nil
    }

    /// `/usr/bin/xcrun --find xctest`. The developer-directory lookup does not depend on PATH.
    static func resolveXCTest() async -> String? {
        var request = SubprocessRequest(executable: "/usr/bin/xcrun", arguments: ["--find", "xctest"])
        request.timeout = .seconds(20)
        guard let result = try? await SubprocessRunner.run(request), result.exit.succeeded else { return nil }
        let path = result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    static func binDirectory(in output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { $0.hasPrefix("/") }
    }

    // MARK: Tests

    /// `Module.Class/method` for a method, `Module.Class` for a class, from the document's text.
    func testFilter(for location: IDERunnableLocation, in document: IDERunDocument) -> String {
        guard let parsed = SwiftAnalysis.parse(document.text), let manifest = swiftPM.manifest, let root = swiftPM.rootURL
        else { return location.title }
        let module = document.url.flatMap { manifest.moduleResolver(root: root)($0) }
        let prefix = module.map { "\($0)." } ?? ""
        let bareName = location.title.replacing("()", with: "")
        func find(_ declarations: [SwiftFileModel.Declaration], owner: String?) -> String? {
            for declaration in declarations {
                let line = parsed.text.position(atByte: declaration.nameBytes.lowerBound).line + 1
                if line == location.line {
                    if location.kind == .testGroup { return prefix + declaration.name }
                    return owner.map { "\(prefix)\($0)/\(bareName)" } ?? "\(prefix)\(bareName)"
                }
                if declaration.kind.isNominalType, let found = find(declaration.members, owner: declaration.name) { return found }
            }
            return nil
        }
        return find(parsed.model.declarations, owner: nil) ?? location.title
    }

    func runTests(title: String, filters: [String], coverage: Bool = false) {
        guard let workspace else { return }
        if swiftPM.isRunningTasks {
            workspace.reportRunProblem("SwiftPM is busy; wait for it or stop it first.")
            return
        }
        let testRun = TestRun(title: title, filters: filters, coverage: coverage)
        lastTest = testRun
        let projectRoot = swiftPM.rootURL
        if coverage, IDEPreferences.shared.javaCoverageClearsOnRun { workspace.clearCoverage() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-swift-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var arguments = ["test"]
        for filter in filters { arguments += ["--filter", filter] }
        arguments += ["--xunit-output", directory.appendingPathComponent("TEST-swift.xml").path]
        if coverage { arguments = SwiftCoverageCommand.testArguments(filters: filters, xunitOutput: directory.appendingPathComponent("TEST-swift.xml").path) }
        workspace.testResults.beginRun(label: "Running \(title)…", rerunHandler: { [weak self] failedOnly in
            self?.rerunTests(failedOnly: failedOnly)
        })
        workspace.showTestResults()
        var invocation = IDESwiftPMInvocation(
            title: (coverage ? "swift test --enable-code-coverage " : "swift test ") + filters.joined(separator: " "), arguments: arguments
        )
        invocation.liveOutput = true
        swiftPM.onProcessLine = { [weak self] line in
            guard let self, let workspace = self.workspace, self.lastTest?.id == testRun.id,
                  let result = Self.xctestCase(from: line) else { return }
            workspace.testResults.noteRunningCase(result)
        }
        swiftPM.run([invocation]) { [weak self] outcomes in
            self?.swiftPM.onProcessLine = nil
            guard let self, let workspace = self.workspace else {
                try? FileManager.default.removeItem(at: directory)
                return
            }
            guard let outcome = outcomes.first else {
                workspace.testResults.stopRun(message: "The tests did not run.")
                try? FileManager.default.removeItem(at: directory)
                return
            }
            // The report is read after the index lookup below, so the directory goes at the end.
            Task { @MainActor [weak self] in
                defer { try? FileManager.default.removeItem(at: directory) }
                guard let self, let workspace = self.workspace else { return }
                let root = projectRoot ?? directory
                let classes = await workspace.swiftSupport.index.allTypeDeclarations()
                guard self.lastTest?.id == testRun.id, self.swiftPM.rootURL == projectRoot else { return }
                var files: [String: URL] = [:]
                for ref in classes where files[ref.declaration.name] == nil { files[ref.declaration.name] = ref.url }
                let sourceFiles = files
                let results = await Task.detached(priority: .utility) {
                    let parsed = JUnitXMLReportParser.parseReports(in: [directory], projectRoot: root) { className in
                        sourceFiles[className.split(separator: ".").last.map(String.init) ?? className]
                    }
                    let xctest = Self.addXCTestFailures(from: outcome.output, to: parsed, root: root)
                    let recorded = Self.addXCTestRecords(from: outcome.output, to: xctest)
                    return Self.addSwiftTestingLocations(from: outcome.output, to: recorded, root: root)
                }.value
                guard self.lastTest?.id == testRun.id, self.swiftPM.rootURL == projectRoot else { return }
                if results.cases.isEmpty {
                    let message = outcome.cancelled
                        ? "The test run was stopped."
                        : (outcome.status == 0 ? "No tests were found." : "swift test failed; see the SwiftPM console.")
                    workspace.testResults.stopRun(message: message)
                } else {
                    workspace.testResults.finishRun(results)
                }
                workspace.showTestResults()
                if coverage, !outcome.cancelled { self.collectCoverage(label: title) }
            }
        }
    }

    /// SwiftPM can omit the XCTest XML on failure. Its assertion output still identifies the
    /// exact test and source location, even when Swift Testing wrote a separate XML report.
    nonisolated private static func addXCTestFailures(
        from output: String, to report: JavaTestRunResult, root: URL
    ) -> JavaTestRunResult {
        let pattern = #/^(.+\.swift):(\d+)(?::\d+)?: error: -\[([^\s\]]+) ([^\]]+)\]\s*:\s*(.*)$/#
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        var failures: [String: JavaTestCaseResult] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: pattern), let number = Int(match.2), number > 0 else { continue }
            let failure = JavaTestCaseResult(
                className: String(match.3), name: String(match.4), status: .failed, message: String(match.5)
            )
            let path = String(match.1)
            let url = URL(fileURLWithPath: path, relativeTo: root).resolvingSymlinksInPath()
            let file = url.path.hasPrefix(rootPath) && FileManager.default.fileExists(atPath: url.path) ? url : nil
            if failures[failure.id]?.sourceFile != nil { continue }
            failures[failure.id] = JavaTestCaseResult(
                className: failure.className, name: failure.name, status: .failed, message: failure.message,
                sourceFile: file, line: file == nil ? nil : number
            )
        }
        guard !failures.isEmpty else { return report }
        let cases = report.cases.map { result in
            guard result.status == .failed, let failure = failures.removeValue(forKey: result.id) else { return result }
            return JavaTestCaseResult(
                className: result.className, name: result.name, status: result.status, duration: result.duration,
                message: result.message ?? failure.message, stackTrace: result.stackTrace,
                sourceFile: failure.sourceFile ?? result.sourceFile, line: failure.line ?? result.line, output: result.output
            )
        }
        let reportedIDs = Set(cases.map(\.id))
        return JavaTestRunResult(cases: cases + failures.values.filter { !reportedIDs.contains($0.id) }.sorted { $0.id < $1.id })
    }

    /// One finished XCTest, as the console prints it. Nil for every other line.
    nonisolated static func xctestCase(from line: String) -> JavaTestCaseResult? {
        let pattern = #/Test Case '-\[([^\s\]]+) ([^\]]+)\]' (passed|failed|skipped) \(([0-9.]+) seconds\)/#
        guard let match = line.firstMatch(of: pattern) else { return nil }
        let status: JavaTestCaseResult.Status
        switch match.3 {
        case "passed": status = .passed
        case "failed": status = .failed
        default: status = .skipped
        }
        return JavaTestCaseResult(
            className: String(match.1), name: String(match.2), status: status,
            duration: TimeInterval(match.4) ?? 0
        )
    }

    /// A passing XCTest can finish with no XML. The console still names each case.
    nonisolated private static func addXCTestRecords(
        from output: String, to report: JavaTestRunResult
    ) -> JavaTestRunResult {
        var seen = Set(report.cases.map(\.id))
        var extra: [JavaTestCaseResult] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let result = xctestCase(from: String(line)), seen.insert(result.id).inserted else { continue }
            extra.append(result)
        }
        guard !extra.isEmpty else { return report }
        return JavaTestRunResult(cases: report.cases + extra)
    }

    /// Swift Testing's XML omits the location available in the console. Associate it only when
    /// both the reported test name and the source basename resolve uniquely in the project.
    nonisolated private static func addSwiftTestingLocations(
        from output: String, to report: JavaTestRunResult, root: URL
    ) -> JavaTestRunResult {
        let pattern = #/Test (.+?) recorded an issue at ([^/:]+\.swift):(\d+):(\d+):/#
        let failures = Dictionary(grouping: report.cases.filter { $0.status == .failed && $0.sourceFile == nil }, by: \.name)
        var issues: [String: (file: String, line: Int)] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: pattern), let number = Int(match.3), number > 0,
                  let matches = failures[String(match.1)], matches.count == 1, let test = matches.first,
                  issues[test.id] == nil else { continue }
            issues[test.id] = (String(match.2), number)
        }
        guard !issues.isEmpty else { return report }

        let names = Set(issues.values.map(\.file))
        let root = root.resolvingSymlinksInPath()
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return report }
        var paths: [String: Set<URL>] = [:]
        for case let entry as URL in entries where names.contains(entry.lastPathComponent) {
            guard (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let resolved = entry.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(root.path + "/") else { continue }
            paths[entry.lastPathComponent, default: []].insert(resolved)
        }
        return JavaTestRunResult(cases: report.cases.map { test in
            guard let issue = issues[test.id], let files = paths[issue.file], files.count == 1,
                  let file = files.first else { return test }
            return JavaTestCaseResult(
                className: test.className, name: test.name, status: test.status, duration: test.duration,
                message: test.message, stackTrace: test.stackTrace, sourceFile: file, line: issue.line, output: test.output
            )
        })
    }

    /// Rerun from the Test Results tab: the last run, or just what failed.
    private func rerunTests(failedOnly: Bool) {
        guard let workspace, let last = lastTest else { return }
        guard failedOnly else {
            runTests(title: last.title, filters: last.filters, coverage: last.coverage)
            return
        }
        var filters: [String] = []
        for testCase in workspace.testResults.cases where testCase.status == .failed || testCase.status == .aborted {
            let method = testCase.name.replacing("()", with: "")
            filters.append("\(testCase.className)/\(method)")
        }
        guard !filters.isEmpty else { return }
        let unique = Array(NSOrderedSet(array: filters)) as? [String] ?? filters
        runTests(title: unique.count == 1 ? unique[0] : "\(unique.count) failed tests", filters: unique, coverage: last.coverage)
    }
}
