import Foundation
import JavaIntelligence
import SubprocessKit
import SwiftIntelligence

/// Run with Coverage and Profile for an Xcode project.
///
/// Coverage is a test run with `-enableCodeCoverage YES` and then `xcrun xccov view` on the
/// bundle the run kept on `lastResultBundle` (`XCCovArchiveParser` reads the archive into the
/// report model the Coverage tab and the editor bands already draw). Profile is a Release build
/// into the cache and one `xctrace record` of the product, through the same recording path
/// `IDESwiftRunProvider` uses for SwiftPM programs (Xcode's Release default `dwarf-with-dsym`
/// keeps the Step 1 source lines).
extension IDEXcodeRunProvider {
    // MARK: - Entry points

    /// Run ▸ Run with Coverage / Profile: what the caret is in, else the project's tests or app.
    func runInstrumented(_ instrumentation: JavaRunInstrumentation, document: IDERunDocument?) -> Bool {
        switch instrumentation {
        case .coverage:
            if case .tests(let target)? = context(for: document?.url) {
                runTests(title: target, filters: [target], coverage: true)
            } else {
                runAllTestsWithCoverage()
            }
            return true
        case .profile:
            profileApplication()
            return true
        case .none:
            return false
        }
    }

    // MARK: - Gutter

    func supportsInstrumentation(at location: IDERunnableLocation) -> Bool {
        switch location.kind {
        case .test, .testGroup: true
        case .entryPoint, .preview: false
        }
    }

    func run(
        _ document: IDERunDocument, location: IDERunnableLocation,
        instrumentation: JavaRunInstrumentation
    ) {
        switch (location.kind, instrumentation) {
        case (.test, .coverage), (.testGroup, .coverage):
            runTests(title: location.title, filters: [testFilter(for: location, in: document)], coverage: true)
        case (.test, .profile), (.testGroup, .profile), (.entryPoint, _):
            workspace?.reportRunProblem("Profile a program, not its tests.")
        default:
            break
        }
    }

    /// Run ▸ Run All Tests with Coverage / Profile All Tests: the active test target, else every test.
    func runTestsInstrumented(_ instrumentation: JavaRunInstrumentation, document: IDERunDocument?) -> Bool {
        switch instrumentation {
        case .coverage:
            if case .tests(let target)? = context(for: document?.url) {
                runTests(title: target, filters: [target], coverage: true)
            } else {
                runAllTestsWithCoverage()
            }
            return true
        case .profile:
            workspace?.reportRunProblem("Profile a program, not its tests.")
            return true
        case .none:
            return false
        }
    }

    private func runAllTestsWithCoverage() {
        guard let model = xcode.model else { return }
        let targets = model.targets.filter { $0.kind == .test }.map(\.name)
        guard !targets.isEmpty else {
            workspace?.reportRunProblem("This project has no test target.")
            return
        }
        runTests(title: "all tests", filters: targets, coverage: true)
    }

    // MARK: - After a coverage run

    /// Reads the `xccov` report of the bundle a finished coverage run kept, and publishes it.
    func collectCoverage(label: String) {
        guard let workspace, let root = xcode.rootURL, let bundle = lastResultBundle else { return }
        workspace.coverage.beginReport(message: "Building the coverage report for “\(label)”…")
        workspace.showCoverageTabIfWanted()
        let environment = xcode.launchEnvironment
        let includeTests = IDEPreferences.shared.javaCoverageIncludesTests
        let startedAt = Date()
        Task { @MainActor [weak self] in
            @MainActor func fail(_ message: String) {
                guard let workspace = self?.workspace else { return }
                workspace.coverage.fail(message)
                workspace.showCoverageTabIfWanted()
                workspace.notifications.post("Coverage failed", detail: message, category: .general, severity: .error, action: .showCoverage)
            }
            guard let archive = await self?.xccov(bundle: bundle, kind: "archive", environment: environment),
                  let report = await self?.xccov(bundle: bundle, kind: "report", environment: environment)
            else {
                return fail("xccov did not answer; see the Xcode console.")
            }
            let options = LLVMCoverageJSONParser.Options(projectRoot: root, includeTests: includeTests)
            let parsed = await Task.detached(priority: .userInitiated) { () -> Result<JavaCoverageReport, Error> in
                Result {
                    try XCCovArchiveParser.parse(archive: archive, report: report, name: label, options: options)
                }
            }.value
            guard let workspace = self?.workspace else { return }
            switch parsed {
            case .failure(let error):
                fail(error.localizedDescription)
            case .success(let result):
                var stale = Set<String>()
                // A buffer with unsaved edits is not the text that was compiled and run.
                for file in result.sourceFiles {
                    guard let url = file.url, let buffer = workspace.openBufferText(for: url) else { continue }
                    if (try? String(contentsOf: url, encoding: .utf8)) != buffer { stale.insert(url.standardizedFileURL.path) }
                }
                workspace.coverage.publish(IDECoverageSnapshot(
                    report: result, runID: UUID().uuidString, label: label, date: startedAt,
                    tasks: ["xcodebuild test -enableCodeCoverage YES"], runDirectory: bundle,
                    executionFiles: [], classDirectories: [], sourceDirectories: [root], java: nil, cliJar: nil
                ), staleFiles: stale)
                workspace.refreshCoverageBands()
                workspace.showCoverageTabIfWanted()
                let percent = result.totals.lines.percent.map { "\($0)% of lines" } ?? "no executable lines"
                workspace.notifications.post(
                    "Coverage for “\(label)”", detail: percent, category: .general, severity: .success, action: .showCoverage
                )
            }
        }
    }

    // MARK: - Profile

    /// Profile: a Release build of the first application target into the cache, then one Time
    /// Profiler recording of the product.
    func profileApplication() {
        guard let workspace, xcode.rootURL != nil, let model = xcode.model else { return }
        guard let target = model.targets.first(where: { $0.kind == .application })?.name else {
            workspace.reportRunProblem("This project has no application to profile.")
            return
        }
        if xcode.isRunningTasks {
            workspace.reportRunProblem("Xcode is busy; wait for it or stop it first.")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            guard await self.xcode.ensureTrusted() else { return }
            if case .iOSSimulator = await self.platform(of: target) {
                self.workspace?.reportRunProblem("Profiling iOS apps is not supported yet.")
                return
            }
            let scheme = await self.programScheme(for: target) ?? target
            self.buildProduct(scheme: scheme, target: target) { [weak self] binary in
                guard let binary else {
                    self?.workspace?.reportRunProblem("The Release build did not produce a program to profile.")
                    return
                }
                self?.record(name: target, binary: binary)
            }
        }
    }

    /// Builds `scheme` Release into the cache and resolves the product executable from
    /// `-showBuildSettings -json`, for Profile and its tests.
    func buildProduct(scheme: String, target: String? = nil, completion: @MainActor @escaping (URL?) -> Void) {
        buildProduct(scheme: scheme, target: target, configuration: "Release") { product, _ in
            guard let binary = product?.executable,
                  FileManager.default.isExecutableFile(atPath: binary.path) else { return completion(nil) }
            completion(binary)
        }
    }

    /// Builds `scheme` into the cache, then asks `xcodebuild` where `target`'s product is. A nil
    /// product comes with what the failing command printed.
    func buildProduct(
        scheme: String, target: String?, configuration: String, destination: String? = nil,
        action: String = "build",
        completion: @MainActor @escaping (XcodeTestCommand.Product?, String) -> Void
    ) {
        guard let model = xcode.model, let root = xcode.rootURL else { return completion(nil, "") }
        let cache = Self.cacheFolder(for: root)
        let derivedData = cache.appendingPathComponent("DerivedData", isDirectory: true)
        try? FileManager.default.createDirectory(at: derivedData, withIntermediateDirectories: true)
        let build = IDEXcodeInvocation(
            title: "xcodebuild \(action) -scheme \(scheme)",
            arguments: XcodeTestCommand.buildArguments(
                project: model.projectURL, workspace: model.workspaceURL, scheme: scheme, configuration: configuration,
                derivedDataPath: derivedData, destination: destination, action: action)
        )
        let settings = IDEXcodeInvocation(
            title: "xcodebuild -showBuildSettings -scheme \(scheme)",
            arguments: XcodeTestCommand.showBuildSettingsArguments(
                project: model.projectURL, workspace: model.workspaceURL, scheme: scheme, configuration: configuration,
                derivedDataPath: derivedData, destination: destination,
                action: action == "build" ? nil : action),
            collectsDiagnostics: false
        )
        xcode.run([build, settings]) { outcomes in
            guard outcomes.count == 2, outcomes.allSatisfy(\.succeeded), let output = outcomes.last?.output else {
                return completion(nil, outcomes.last?.output ?? "")
            }
            completion(XcodeTestCommand.product(from: Data(output.utf8), target: target), output)
        }
    }

    private func record(name: String, binary: URL) {
        guard let workspace, let root = xcode.rootURL else { return }
        let runID = ISO8601DateFormatter().string(from: Date()).replacing(":", with: "-")
        let folder = IDESwiftRunProvider.profileFolder(for: root).appendingPathComponent(runID, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let trace = folder.appendingPathComponent("\(name).trace")
        let environment = xcode.launchEnvironment ?? ProcessInfo.processInfo.environment
        _ = workspace.runs.start(IDERunRequest(
            id: UUID(), title: "Profile \(name)", providerID: id, payload: IDESwiftRunProvider.ProfilePayload(name: name), allowsMultipleInstances: false,
            prepare: { [weak self] session in
                let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
                guard FileManager.default.isExecutableFile(atPath: xcrun.path) else {
                    session.fail("xcrun was not found. Profiling needs Xcode's command line tools (xctrace).")
                    return
                }
                session.onFinished = { [weak self] session in
                    if case .failed = session.state { return }
                    guard FileManager.default.fileExists(atPath: trace.path) else {
                        session.appendNote("No recording was written. Instruments needs the program to start and exit.")
                        return
                    }
                    self?.workspace?.openSwiftProfile(trace: trace, title: "Profile: \(name)", root: root)
                    IDESwiftRunProvider.pruneProfiles(in: IDESwiftRunProvider.profileFolder(for: root), keeping: folder.lastPathComponent)
                }
                let settings = self?.launchSettings(for: name) ?? IDESwiftLaunchSettings()
                session.start(IDEProcessLaunch(
                    executable: xcrun,
                    arguments: SwiftProfileCommand.recordArguments(
                        trace: trace, executable: binary, arguments: settings.programArguments,
                        environment: settings.environmentVariables),
                    workingDirectory: settings.directory(package: root), environment: environment,
                    displayCommand: "xctrace record --template '\(SwiftProfileCommand.template)' --launch -- \(binary.lastPathComponent)"
                ))
            }
        ))
        workspace.showRunTab()
    }

    /// `xcrun xccov view --<kind> --json <bundle>`. Off the main actor's path.
    func xccov(bundle: URL, kind: String, environment: [String: String]?) async -> Data? {
        guard let xcrun = Self.resolveXcrun(environment: environment) else { return nil }
        var request = SubprocessRequest(
            executable: xcrun, arguments: ["xccov", "view", "--\(kind)", "--json", bundle.path]
        )
        request.workingDirectory = xcode.rootURL ?? bundle.deletingLastPathComponent()
        request.environment = environment ?? ProcessInfo.processInfo.environment
        request.timeout = .seconds(120)
        guard let result = try? await SubprocessRunner.run(request) else { return nil }
        return result.stdout.text.data(using: .utf8)
    }
}
