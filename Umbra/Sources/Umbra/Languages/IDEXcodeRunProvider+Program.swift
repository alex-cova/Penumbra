import Foundation
import SwiftIntelligence

/// Run and Debug of an application or command line tool: a Debug build into the cache, then
/// the program inside the product (an iOS app: `IDEXcodeRunProvider+Simulator`). It is started directly, not through `open`, so its output
/// reaches the console and Stop reaches its process group.
extension IDEXcodeRunProvider {
    struct ProgramPayload {
        var target: String
    }

    private static let destination = "platform=macOS"

    // MARK: Launch settings

    func launchKey(_ target: String) -> String? {
        xcode.model.map { $0.projectURL.standardizedFileURL.path + "#" + target }
    }

    func setLaunchSettings(_ settings: IDESwiftLaunchSettings, for target: String) {
        guard let key = launchKey(target) else { return }
        settings.save(key: key, to: defaults)
    }

    func launchSettings(for target: String) -> IDESwiftLaunchSettings {
        guard let key = launchKey(target) else { return IDESwiftLaunchSettings() }
        return IDESwiftLaunchSettings.load(key: key, from: defaults)
    }

    /// Run ▸ Edit Launch Settings…: for the program Run would start from `fileURL`.
    func editLaunchSettings(fileURL: URL?) {
        guard let workspace else { return }
        var program: String?
        if case .program(let target)? = context(for: fileURL) {
            program = target
        } else if case .program(let target)? = context(for: nil) {
            program = target
        }
        guard let program else {
            workspace.reportRunProblem("This project has no program to configure.")
            return
        }
        editProgramSettings(program)
    }

    // MARK: Programs of the run picker

    var programNames: [String] {
        xcode.model?.targets.filter { $0.kind == .application || $0.kind == .commandLineTool }.map(\.name) ?? []
    }

    func runProgram(named name: String, mode: IDERunMode) {
        if mode == .debug { debugProgram(name) } else { runProgram(name) }
    }

    func editProgramSettings(_ program: String) {
        guard let workspace else { return }
        let current = launchSettings(for: program)
        Task {
            guard let edited = await current.prompt(program: program, rootName: "project", in: workspace.window) else { return }
            setLaunchSettings(edited, for: program)
        }
    }

    // MARK: Building

    /// The Swift menu's explicit scheme, else the one that runs `target`.
    func programScheme(for target: String) async -> String? {
        IDEXcodeScheme.forProgram(
            target, picked: selectedScheme, listed: await schemes(), files: xcode.model?.schemes ?? [])
    }

    /// Trust, a scheme, a Debug build and the product of `target`. Problems are reported here.
    private func buildDebug(
        _ target: String, action: String = "build",
        failed: @MainActor @escaping (String) -> Void,
        built: @MainActor @escaping (XcodeTestCommand.Product, IDESimulatorTarget?) -> Void
    ) {
        guard let workspace else { return }
        if xcode.isRunningTasks {
            workspace.reportRunProblem("Xcode is busy; wait for it or stop it first.")
            failed("Xcode is busy.")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            guard await self.xcode.ensureTrusted() else { return failed("The project is not trusted.") }
            guard let scheme = await self.programScheme(for: target) else {
                self.workspace?.reportRunProblem("This project has no scheme to build.")
                return failed("This project has no scheme to build.")
            }
            var device: IDESimulatorTarget?
            var destination = Self.destination
            if case .iOSSimulator(let minimum) = await self.platform(of: target) {
                do {
                    device = try await self.simulatorDevice(minimum: minimum) { _ in }
                } catch {
                    self.workspace?.reportRunProblem(error.localizedDescription)
                    return failed(error.localizedDescription)
                }
                destination = Self.destination(for: device!)
            }
            self.buildProduct(
                scheme: scheme, target: target, configuration: "Debug",
                destination: destination, action: action
            ) { [weak self, device] product, _ in
                if let product { return built(product, device) }
                let message = "The build of \(target) with scheme \(scheme) did not produce it; see the Xcode console."
                self?.workspace?.reportRunProblem(message)
                failed(message)
            }
        }
    }

    /// What Xcode itself sets so a program finds the frameworks built beside it.
    private func dyldEnvironment(for product: XcodeTestCommand.Product) -> [String: String] {
        ["DYLD_FRAMEWORK_PATH": product.directory.path, "DYLD_LIBRARY_PATH": product.directory.path]
    }

    // MARK: Run

    func runProgram(_ target: String) {
        workspace?.run.pickProgram(target, of: id)
        buildDebug(target, failed: { _ in }, built: { [weak self] product, device in
            if let device {
                self?.startSimulatorApp(target, product: product, device: device)
            } else {
                self?.startProgram(target, product: product)
            }
        })
    }

    private func startProgram(_ target: String, product: XcodeTestCommand.Product) {
        guard let workspace, let root = xcode.rootURL, let key = launchKey(target) else { return }
        guard let executable = product.executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            workspace.reportRunProblem("\(target) built no program to run.")
            return
        }
        let configurationID = configurationIDs[key] ?? UUID()
        configurationIDs[key] = configurationID
        let settings = launchSettings(for: target)
        let environment = (xcode.launchEnvironment ?? ProcessInfo.processInfo.environment)
            .merging(dyldEnvironment(for: product)) { _, new in new }
            .merging(settings.environmentVariables) { _, new in new }
        let arguments = settings.programArguments
        _ = workspace.runs.start(IDERunRequest(
            id: configurationID, title: target, providerID: id, payload: ProgramPayload(target: target),
            allowsMultipleInstances: false,
            prepare: { session in
                session.start(IDEProcessLaunch(
                    executable: executable, arguments: arguments,
                    workingDirectory: settings.directory(package: root), environment: environment,
                    displayCommand: ([executable.lastPathComponent] + arguments).joined(separator: " ")
                ))
            }
        ))
        workspace.showRunTab()
    }

    // MARK: Debug

    private func beginDebugging(_ title: String) {
        guard let workspace else { return }
        workspace.debugger.reconfigureSessions()
        workspace.debugger.dap.beginLaunch(of: title)
        workspace.bottomTabs.show(.debug)
    }

    private var lldbDAPPath: String? {
        UserDefaults.standard.string(forKey: "umbra.lldbDapPath")
            ?? ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
    }

    func debugProgram(_ target: String) {
        guard !xcode.isRunningTasks else {
            workspace?.reportRunProblem("Xcode is busy; wait for it or stop it first.")
            return
        }
        workspace?.run.pickProgram(target, of: id)
        beginDebugging(target)
        buildDebug(target, failed: { [weak self] message in
            self?.workspace?.debugger.dap.noteFailure(message)
        }, built: { [weak self] product, device in
            guard let self, let workspace = self.workspace, let root = self.xcode.rootURL else { return }
            if let device {
                return self.debugSimulatorApp(target, product: product, device: device, userPath: self.lldbDAPPath)
            }
            guard let executable = product.executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
                workspace.debugger.dap.noteFailure("\(target) built no program to debug.")
                return
            }
            let settings = self.launchSettings(for: target)
            let lines = workspace.debugger.enabledLineBreakpointsByPath()
            let userPath = self.lldbDAPPath
            let environment = self.dyldEnvironment(for: product)
                .merging(settings.environmentVariables) { _, new in new }
            Task {
                guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
                    workspace.debugger.dap.noteFailure("lldb-dap was not found.")
                    return
                }
                await workspace.debugger.dap.launch(
                    adapterPath: adapter, program: executable,
                    workingDirectory: settings.directory(package: root),
                    lineBreakpoints: lines, arguments: settings.programArguments, environment: environment
                )
            }
        })
    }

    /// `Target/Class/method` as `Module.Class/method`, the form both test launchers take.
    static func debugFilter(from filter: String, module: String) -> String {
        let pieces = filter.split(separator: "/", maxSplits: 1).map(String.init)
        return module + "." + (pieces.count == 2 ? pieces[1] : "")
    }

    /// `build-for-testing`, then the test bundle under `xctest` or the Swift Testing helper.
    func debugTests(target: String, title: String, filters: [String], framework: IDESwiftTestLaunch.Framework) {
        guard !xcode.isRunningTasks else {
            workspace?.reportRunProblem("Xcode is busy; wait for it or stop it first.")
            return
        }
        beginDebugging(title)
        buildDebug(target, action: "build-for-testing", failed: { [weak self] message in
            self?.workspace?.debugger.dap.noteFailure(message)
        }, built: { [weak self] product, device in
            guard let self, let workspace = self.workspace, let root = self.xcode.rootURL else { return }
            guard device == nil else {
                workspace.debugger.dap.noteFailure("Debugging iOS tests is not supported yet; Run Tests runs them.")
                return
            }
            guard product.testHost == nil else {
                workspace.debugger.dap.noteFailure("Debugging tests that run inside an app is not supported yet.")
                return
            }
            guard let bundle = product.product, FileManager.default.fileExists(atPath: bundle.path) else {
                workspace.debugger.dap.noteFailure("The build did not produce a test bundle for \(target).")
                return
            }
            let filter = Self.debugFilter(from: filters.first ?? target, module: product.moduleName ?? target)
            let lines = workspace.debugger.enabledLineBreakpointsByPath()
            let userPath = self.lldbDAPPath
            let directory = product.directory
            Task {
                await workspace.debugger.dap.launchTests(
                    framework: framework, filter: filter, bundle: bundle, productsDirectory: directory,
                    workingDirectory: root, lineBreakpoints: lines, userPath: userPath, swift: nil)
            }
        })
    }
}
