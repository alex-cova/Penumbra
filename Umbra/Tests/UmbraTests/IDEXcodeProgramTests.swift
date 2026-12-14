import Foundation
import JavaIntelligence
import SwiftIntelligence
import XCTest
@testable import Umbra

/// Run and Debug of an Xcode project's program.
@MainActor
final class IDEXcodeProgramTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated { IDEWorkspace.isSessionPersistenceEnabled = false }
    }

    override func tearDown() {
        MainActor.assumeIsolated { IDEWorkspace.isSessionPersistenceEnabled = true }
        super.tearDown()
    }

    func testBuildSettingsNameTheTargetsOwnProduct() throws {
        let output = Data("""
        warning: [123:456] noise
        [{"target":"Helper","buildSettings":{"TARGET_BUILD_DIR":"/b","EXECUTABLE_PATH":"Helper"}},
         {"target":"App","buildSettings":{"TARGET_BUILD_DIR":"/b","EXECUTABLE_PATH":"App.app/Contents/MacOS/App",
          "FULL_PRODUCT_NAME":"App.app","PRODUCT_MODULE_NAME":"App","TEST_HOST":""}}]
        """.utf8)
        let app = try XCTUnwrap(XcodeTestCommand.product(from: output, target: "App"))
        XCTAssertEqual(app.executable?.path, "/b/App.app/Contents/MacOS/App")
        XCTAssertEqual(app.product?.path, "/b/App.app")
        XCTAssertNil(app.testHost)
        XCTAssertEqual(XcodeTestCommand.executableURL(from: output)?.path, "/b/Helper")
        XCTAssertNil(XcodeTestCommand.product(from: output, target: "Missing"))
    }

    func testBuildAndSettingsArgumentsCarryTheDestinationAndAction() {
        XCTAssertEqual(
            XcodeTestCommand.buildArguments(
                scheme: "S", configuration: "Debug", destination: "platform=macOS", action: "build-for-testing"),
            ["build-for-testing", "-scheme", "S", "-configuration", "Debug", "-destination", "platform=macOS",
             "build-for-testing"])
        XCTAssertEqual(
            XcodeTestCommand.showBuildSettingsArguments(scheme: "S", action: "build-for-testing").suffix(3),
            ["-showBuildSettings", "-json", "build-for-testing"])
    }

    func testDebugFiltersUseTheModule() {
        XCTAssertEqual(IDEXcodeRunProvider.debugFilter(from: "Tests", module: "M"), "M.")
        XCTAssertEqual(IDEXcodeRunProvider.debugFilter(from: "Tests/Class", module: "M"), "M.Class")
        XCTAssertEqual(IDEXcodeRunProvider.debugFilter(from: "Tests/Class/test", module: "M"), "M.Class/test")
    }

    // MARK: Fake xcodebuild

    private struct Project {
        var directory: URL
        var root: URL
        var xcode: IDEXcodeProjectSystem
        var workspace: IDEWorkspace
        var provider: IDEXcodeRunProvider
        var target: String
        var main: URL

        @MainActor
        func close() {
            try? FileManager.default.removeItem(at: IDEXcodeRunProvider.cacheFolder(for: root))
            xcode.stop()
            workspace.teardown()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeProject(template id: String) throws -> Project {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-xcode-program-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let template = try XCTUnwrap(IDEProjectTemplates.template(id: id))
        let root = try IDEProjectWriter.create(
            template, options: IDENewProjectOptions(name: "RunApp", parentDirectory: directory))
        let store = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        store.setTrusted(true, for: root)
        let xcode = IDEXcodeProjectSystem(status: IDEProjectStatus(), trustStore: store)
        xcode.projectDidChange(root: root)
        let model = try XCTUnwrap(xcode.model)
        let target = try XCTUnwrap(model.targets.first {
            $0.kind == .application || $0.kind == .commandLineTool
        }?.name)
        let workspace = IDEWorkspace()
        let provider = IDEXcodeRunProvider(
            xcode: xcode, workspace: workspace,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "umbra-xcode-program-\(UUID().uuidString)")))
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        let main = try XCTUnwrap((enumerator?.allObjects as? [URL])?.first { $0.pathExtension == "swift" })
        return Project(
            directory: directory, root: root, xcode: xcode, workspace: workspace, provider: provider,
            target: target, main: main)
    }

    private func document(_ url: URL) throws -> IDERunDocument {
        let text = try String(contentsOf: url, encoding: .utf8)
        return IDERunDocument(url: url, languageIdentifier: "swift", caretUTF16Offset: 0, text: text)
    }

    private func waitUntil(seconds: Double = 8, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func testRunBuildsDebugAndStartsTheProductWithItsLaunchSettings() async throws {
        let project = try makeProject(template: "swift.xcode.command-line-tool")
        defer { project.close() }
        let bin = project.directory.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = project.directory.appendingPathComponent("args.log")
        let products = project.directory.appendingPathComponent("products", isDirectory: true)
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        for (name, script) in [
            (bin.appendingPathComponent("xcodebuild"), """
            echo "$@" >> "\(log.path)"
            case "$*" in
            *-showBuildSettings*) echo '[{"target":"\(project.target)","buildSettings":{"TARGET_BUILD_DIR":"\(products.path)","EXECUTABLE_PATH":"tool"}}]' ;;
            -list*) echo '{"project":{"schemes":["\(project.target)"]}}' ;;
            esac
            """),
            (products.appendingPathComponent("tool"), "echo \"ran with $*\"")
        ] {
            try "#!/bin/sh\n\(script)\n".write(to: name, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: name.path)
        }
        project.xcode.launchEnvironment = ["PATH": bin.path + ":/bin:/usr/bin"]
        project.provider.setLaunchSettings(IDESwiftLaunchSettings(arguments: "one two"), for: project.target)

        project.provider.run(try document(project.main), mode: .run)

        let ran = await waitUntil {
            project.workspace.runs.sessions.first?.log.plainText.contains("ran with one two") == true
        }
        let arguments = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertTrue(ran, arguments)
        XCTAssertTrue(arguments.contains("-configuration Debug"), arguments)
        XCTAssertTrue(arguments.contains("-destination platform=macOS"), arguments)
    }

    // MARK: Real toolchain

    /// The command line template against real `xcodebuild` and `lldb-dap`: Run prints, and a
    /// breakpoint stops.
    func testRealCommandLineToolRunsAndDebugs() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP"] == "1" else {
            throw XCTSkip("Set UMBRA_LLDB_DAP=1 to run the lldb-dap session")
        }
        let project = try makeProject(template: "swift.xcode.command-line-tool")
        defer { project.close() }
        let source = """
        let value = Int.random(in: 42...42)
        print("answer \\(value)")
        """
        try source.write(to: project.main, atomically: true, encoding: .utf8)

        project.provider.run(try document(project.main), mode: .run)
        let ran = await waitUntil(seconds: 400) {
            project.workspace.runs.sessions.first?.log.plainText.contains("answer 42") == true
        }
        XCTAssertTrue(ran, project.xcode.console.lines.map(\.text).joined(separator: "\n"))

        project.workspace.debugger.toggleBreakpoint(atLine: 2, file: project.main)
        defer {
            project.workspace.debugger.toggleBreakpoint(atLine: 2, file: project.main)
            project.workspace.debugger.dap.stop()
        }
        project.provider.run(try document(project.main), mode: .debug)
        let stopped = await waitUntil(seconds: 400) { project.workspace.debugger.dap.isStopped }
        XCTAssertTrue(stopped, project.workspace.debugger.dap.console.chunks.map(\.text).joined())
        XCTAssertEqual(project.workspace.debugger.dap.frames.first?.line, 2)
    }
}
