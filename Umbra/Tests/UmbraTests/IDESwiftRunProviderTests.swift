import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

/// Run and tests for Swift through SwiftPM, against a fake `swift` on PATH.
@MainActor
final class IDESwiftRunProviderTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
        super.tearDown()
    }

    private let manifest = """
    // swift-tools-version: 5.9
    import PackageDescription
    let package = Package(
        name: "App",
        targets: [
            .executableTarget(name: "App"),
            .testTarget(name: "AppTests", dependencies: ["App"])
        ]
    )
    """

    private let testSource = """
    import XCTest
    @testable import App

    final class MathTests: XCTestCase, @unchecked Sendable {
        func testAdd() { XCTAssertEqual(1 + 1, 2) }
        func testSubtract() { XCTAssertEqual(2 - 1, 1) }
        func helper() {}
    }

    @Suite struct ParserTests {
        @Test func parses() {}
    }
    """

    private func waitUntil(seconds: Double = 8, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private struct Fixture {
        var directory: URL
        var root: URL
        var workspace: IDEWorkspace
        var system: IDESwiftPMProjectSystem
        var provider: IDESwiftRunProvider
        var argumentLog: URL
        var testFile: URL
        var mainFile: URL
    }

    private func makeFixture(swiftScript: String) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-swift-run-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("pkg", isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: root.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: root.appendingPathComponent("Tests/AppTests"), withIntermediateDirectories: true)
        try manifest.write(to: root.appendingPathComponent("Package.swift"), atomically: false, encoding: .utf8)
        let mainFile = root.appendingPathComponent("Sources/App/main.swift")
        try "print(\"hello\")\n".write(to: mainFile, atomically: false, encoding: .utf8)
        let testFile = root.appendingPathComponent("Tests/AppTests/MathTests.swift")
        try testSource.write(to: testFile, atomically: false, encoding: .utf8)

        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        try fileManager.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("args.log")
        let swift = bin.appendingPathComponent("swift")
        try "#!/bin/sh\necho \"$@\" >> \"\(log.path)\"\n\(swiftScript)\n".write(to: swift, atomically: false, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)

        let store = ProjectTrustStore(storeURL: directory.appendingPathComponent("swiftpm-trust.json"))
        store.setTrusted(true, for: root)
        let system = IDESwiftPMProjectSystem(status: IDEProjectStatus(), trustStore: store)
        system.launchEnvironment = ["PATH": bin.path + ":/bin:/usr/bin"]
        let workspace = IDEWorkspace()
        let provider = IDESwiftRunProvider(swiftPM: system, workspace: workspace)
        system.projectDidChange(root: root)
        return Fixture(
            directory: directory, root: root, workspace: workspace, system: system, provider: provider,
            argumentLog: log, testFile: testFile, mainFile: mainFile
        )
    }

    private func tearDown(_ fixture: Fixture) {
        fixture.system.stop()
        fixture.workspace.teardown()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    private func document(_ url: URL, caretLine: Int = 0) throws -> IDERunDocument {
        let text = try String(contentsOf: url, encoding: .utf8)
        var offset = 0
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where index < caretLine {
            offset += line.utf16.count + 1
        }
        return IDERunDocument(url: url, languageIdentifier: "swift", caretUTF16Offset: offset, text: text)
    }

    // MARK: Availability and places

    func testRunAppliesToAnExecutableTargetAndToATestTarget() throws {
        let fixture = try makeFixture(swiftScript: "exit 0")
        defer { tearDown(fixture) }
        XCTAssertTrue(fixture.provider.canRun(try document(fixture.mainFile)))
        XCTAssertTrue(fixture.provider.canRun(try document(fixture.testFile)))
        XCTAssertTrue(fixture.provider.canDebug(fileURL: fixture.mainFile))
        XCTAssertTrue(fixture.provider.canDebug(fileURL: fixture.testFile))
        XCTAssertEqual(fixture.provider.debugHelp(fileURL: fixture.mainFile, canRun: true), "Debug App")
        XCTAssertEqual(fixture.provider.debugHelp(fileURL: fixture.testFile, canRun: true), "Debug tests of AppTests")
        XCTAssertEqual(fixture.provider.runHelp(fileURL: fixture.mainFile), "Run App")
        XCTAssertEqual(fixture.provider.runHelp(fileURL: fixture.testFile), "Run tests of AppTests")
        let elsewhere = IDERunDocument(url: fixture.root.appendingPathComponent("x.rs"), languageIdentifier: "rust", text: "")
        XCTAssertFalse(fixture.provider.canRun(elsewhere))
    }

    func testRunnablePlacesAreTheEntryPointAndEachTest() async throws {
        let fixture = try makeFixture(swiftScript: "exit 0")
        defer { tearDown(fixture) }
        let places = await fixture.provider.runnableLocations(in: try document(fixture.testFile))
        XCTAssertEqual(places.map(\.kind), [.testGroup, .test, .test, .testGroup, .test])
        XCTAssertEqual(places.map(\.title), ["MathTests", "testAdd()", "testSubtract()", "ParserTests", "parses()"])
        XCTAssertEqual(places.map(\.line), [4, 5, 6, 10, 11])
        let entry = await fixture.provider.runnableLocations(in: try document(fixture.mainFile))
        XCTAssertEqual(entry, [IDERunnableLocation(kind: .entryPoint, line: 1, title: "main")])
    }

    // MARK: Running

    func testATestMethodRunsWithItsFilterAndFillsTestResults() async throws {
        let script = """
        if [ "$1" = package ]; then exit 1; fi
        if [ "$1" = test ]; then
          for last; do :; done
          cat > "$last" <<'XML'
        <?xml version="1.0"?>
        <testsuites><testsuite name="AppTests.MathTests" tests="2">
          <testcase classname="AppTests.MathTests" name="testAdd" time="0.01"/>
          <testcase classname="AppTests.MathTests" name="testSubtract" time="0.02"><failure message="boom"/></testcase>
        </testsuite></testsuites>
        XML
          exit 1
        fi
        exit 0
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        let doc = try document(fixture.testFile)
        let places = await fixture.provider.runnableLocations(in: doc)
        let add = try XCTUnwrap(places.first { $0.title == "testAdd()" })
        fixture.provider.run(doc, location: add, mode: .run)

        let finished = await waitUntil { fixture.workspace.testResults.cases.count == 2 && !fixture.system.isBusy }
        XCTAssertTrue(finished, fixture.workspace.testResults.summaryMessage ?? "no summary")
        XCTAssertEqual(fixture.workspace.testResults.failedCount, 1)
        XCTAssertEqual(fixture.workspace.testResults.passedCount, 1)
        XCTAssertTrue(fixture.workspace.testResults.canRerun)
        XCTAssertTrue(fixture.workspace.testResults.canRerunFailed)

        let log = try String(contentsOf: fixture.argumentLog, encoding: .utf8)
        XCTAssertTrue(log.contains("test --filter AppTests.MathTests/testAdd --xunit-output"), log)

        // Rerun Failed asks for just the failure.
        fixture.workspace.rerunTests(failedOnly: true)
        let reran = await waitUntil {
            ((try? String(contentsOf: fixture.argumentLog, encoding: .utf8)) ?? "")
                .contains("--filter AppTests.MathTests/testSubtract")
        }
        XCTAssertTrue(reran)
    }

    func testXCTestPassWithoutXMLFillsTestResults() async throws {
        let script = """
        if [ "$1" != test ]; then exit 1; fi
        printf '%s\\n' "Test Case '-[AppTests.MathTests testAdd]' passed (0.001 seconds)."
        exit 0
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        let doc = try document(fixture.testFile)
        let places = await fixture.provider.runnableLocations(in: doc)
        let add = try XCTUnwrap(places.first { $0.title == "testAdd()" })
        fixture.provider.run(doc, location: add, mode: .run)

        let finished = await waitUntil { fixture.workspace.testResults.cases.count == 1 && !fixture.system.isBusy }
        XCTAssertTrue(finished, fixture.workspace.testResults.summaryMessage ?? "no summary")
        XCTAssertEqual(fixture.workspace.testResults.passedCount, 1)
        XCTAssertEqual(fixture.workspace.testResults.failedCount, 0)
        let passed = try XCTUnwrap(fixture.workspace.testResults.cases.first)
        XCTAssertEqual(passed.id, "AppTests.MathTests.testAdd")
        XCTAssertEqual(passed.status, .passed)
    }

    func testXCTestAssertionIsRestoredWhenOnlySwiftTestingWritesXML() async throws {
        let script = """
        if [ "$1" != test ]; then exit 1; fi
        for last; do :; done
        cat > "${last%.xml}-swift-testing.xml" <<'XML'
        <testsuites><testsuite name="TestResults" tests="2">
          <testcase classname="AppTests" name="parses()" time="0.01"/>
          <testcase classname="AppTests" name="validates()" time="0.01"><failure message="Expectation failed"/></testcase>
        </testsuite></testsuites>
        XML
        printf '%s\\n' "$PWD/Tests/AppTests/MathTests.swift:5: error: -[AppTests.MathTests testAdd] : XCTAssertEqual failed"
        printf '%s\\n' "Test validates() recorded an issue at MathTests.swift:11:5: Expectation failed"
        exit 1
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        fixture.provider.runTests(title: "Tests", filters: [])

        let finished = await waitUntil { fixture.workspace.testResults.cases.count == 3 }
        XCTAssertTrue(finished, fixture.workspace.testResults.summaryMessage ?? "no summary")
        XCTAssertEqual(fixture.workspace.testResults.passedCount, 1)
        let failure = try XCTUnwrap(fixture.workspace.testResults.cases.first { $0.id == "AppTests.MathTests.testAdd" })
        XCTAssertEqual(failure.status, .failed)
        XCTAssertEqual(failure.sourceFile, fixture.testFile.resolvingSymlinksInPath())
        XCTAssertEqual(failure.line, 5)
        let swiftTesting = try XCTUnwrap(fixture.workspace.testResults.cases.first { $0.id == "AppTests.validates()" })
        XCTAssertEqual(swiftTesting.sourceFile, fixture.testFile.resolvingSymlinksInPath())
        XCTAssertEqual(swiftTesting.line, 11)

        try "import Testing\n".write(to: fixture.root.appendingPathComponent("MathTests.swift"), atomically: true, encoding: .utf8)
        fixture.provider.runTests(title: "Tests", filters: [])
        let secondRunFinished = await waitUntil { !fixture.workspace.testResults.isRunning }
        XCTAssertTrue(secondRunFinished)
        let ambiguous = try XCTUnwrap(fixture.workspace.testResults.cases.first { $0.id == "AppTests.validates()" })
        XCTAssertNil(ambiguous.sourceFile)
        XCTAssertNil(ambiguous.line)
    }

    func testAProgramIsBuiltFirstAndThenRunInTheRunTab() async throws {
        let script = """
        if [ "$1" = package ]; then exit 1; fi
        if [ "$1" = build ]; then echo "Build complete"; exit 0; fi
        if [ "$1" = run ]; then echo "hello from the program"; exit 0; fi
        exit 0
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        fixture.provider.run(try document(fixture.mainFile), mode: .run)

        let started = await waitUntil { !fixture.workspace.runs.sessions.isEmpty }
        XCTAssertTrue(started, fixture.system.console.lines.map(\.text).joined(separator: "\n"))
        let finished = await waitUntil {
            guard let session = fixture.workspace.runs.sessions.last else { return false }
            return !session.isActive
        }
        XCTAssertTrue(finished)
        let log = try String(contentsOf: fixture.argumentLog, encoding: .utf8)
        XCTAssertTrue(log.contains("build --product App"), log)
        XCTAssertTrue(log.contains("run --skip-build App"), log)
        XCTAssertEqual(fixture.workspace.runs.sessions.last?.title, "App")
    }

    func testLaunchSettingsReachRunAndAreKeptForThePackage() async throws {
        let script = """
        if [ "$1" = package ]; then exit 1; fi
        if [ "$1" = run ]; then echo "cwd=$(pwd)"; fi
        exit 0
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        let suite = "umbra-launch-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = fixture.root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        func provider() -> IDESwiftRunProvider {
            IDESwiftRunProvider(swiftPM: fixture.system, workspace: fixture.workspace, defaults: defaults)
        }
        let settings = IDESwiftLaunchSettings(
            arguments: "--name \"two words\"", workingDirectory: "data", environment: "DEBUG=1 NAME='a b'")
        provider().setLaunchSettings(settings, for: "App")
        XCTAssertEqual(provider().launchSettings(for: "App"), settings, "a new window reads them")
        XCTAssertEqual(provider().launchSettings(for: "Other"), IDESwiftLaunchSettings())
        XCTAssertEqual(settings.programArguments, ["--name", "two words"])

        let running = provider()
        running.run(try document(fixture.mainFile), mode: .run)
        let finished = await waitUntil {
            guard let session = fixture.workspace.runs.sessions.last else { return false }
            return !session.isActive
        }
        XCTAssertTrue(finished)
        let log = try String(contentsOf: fixture.argumentLog, encoding: .utf8)
        XCTAssertTrue(log.contains("--skip-build App --name two words"), log)
        XCTAssertTrue(log.contains("run --package-path"), "a directory other than the package names the package: \(log)")

        provider().setLaunchSettings(IDESwiftLaunchSettings(), for: "App")
        XCTAssertEqual(provider().launchSettings(for: "App"), IDESwiftLaunchSettings())
    }

    /// A real build and a real `lldb-dap`: Debug must start the program as Run would.
    func testLaunchSettingsReachDebug() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP"] == "1" else {
            throw XCTSkip("Set UMBRA_LLDB_DAP=1 to run the lldb-dap session")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-swift-debug-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("pkg", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
        try """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "App", targets: [.executableTarget(name: "App")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let out = directory.appendingPathComponent("seen.txt")
        let main = root.appendingPathComponent("Sources/App/main.swift")
        try """
        import Foundation
        let seen = CommandLine.arguments.dropFirst().joined(separator: "|") + "\\n"
            + URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent + "\\n"
            + (ProcessInfo.processInfo.environment["UMBRA_SEEN"] ?? "no")
        try seen.write(toFile: "\(out.path)", atomically: true, encoding: .utf8)
        """.write(to: main, atomically: true, encoding: .utf8)
        let trust = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        trust.setTrusted(true, for: root)
        let system = IDESwiftPMProjectSystem(status: IDEProjectStatus(), trustStore: trust)
        let workspace = IDEWorkspace()
        defer {
            workspace.debugger.dap.stop()
            system.stop()
            workspace.teardown()
        }
        let suite = "umbra-launch-debug-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = IDESwiftRunProvider(swiftPM: system, workspace: workspace, defaults: defaults)
        system.projectDidChange(root: root)
        let loaded = await waitUntil(seconds: 90) { system.manifest != nil }
        XCTAssertTrue(loaded)
        provider.setLaunchSettings(IDESwiftLaunchSettings(
            arguments: "one two", workingDirectory: "data", environment: "UMBRA_SEEN=yes"), for: "App")

        provider.run(try document(main), mode: .debug)
        let ran = await waitUntil(seconds: 180) { FileManager.default.fileExists(atPath: out.path) }
        XCTAssertTrue(ran, "\(workspace.debugger.dap.state)")
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "one|two\ndata\nyes")
    }

    func testAFailedBuildDoesNotStartTheProgram() async throws {
        let script = """
        if [ "$1" = package ]; then exit 1; fi
        if [ "$1" = build ]; then echo "error: nope" >&2; exit 1; fi
        exit 0
        """
        let fixture = try makeFixture(swiftScript: script)
        defer { tearDown(fixture) }
        fixture.provider.run(try document(fixture.mainFile), mode: .run)
        let done = await waitUntil { !fixture.system.isBusy && fixture.system.console.lines.contains { $0.text.contains("swift exited 1") } }
        XCTAssertTrue(done)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(fixture.workspace.runs.sessions.isEmpty)
    }

    func testXCTestIdentifierDropsTheModuleAndAModuleFilterRunsTheBundle() {
        XCTAssertEqual(IDESwiftRunProvider.xctestIdentifier(from: "ProbePkgTests.AddTests/testAdd"), "AddTests/testAdd")
        XCTAssertEqual(IDESwiftRunProvider.xctestIdentifier(from: "ProbePkgTests.AddTests"), "AddTests")
        XCTAssertEqual(IDESwiftRunProvider.xctestIdentifier(from: "ProbePkgTests."), "")
        let bundle = URL(fileURLWithPath: "/tmp/ProbePkgTests.xctest")
        XCTAssertEqual(
            IDESwiftRunProvider.xctestArguments(filter: "ProbePkgTests.AddTests/testAdd", bundle: bundle),
            ["-XCTest", "AddTests/testAdd", bundle.path]
        )
        XCTAssertEqual(IDESwiftRunProvider.xctestArguments(filter: "ProbePkgTests.", bundle: bundle), [bundle.path])
    }

    func testTestBundlePrefersTheFilterModule() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-xctest-bundles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("OtherTests.xctest"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("ProbePkgTests.xctest"), withIntermediateDirectories: true)
        let match = IDESwiftRunProvider.testBundle(in: directory.path, filter: "ProbePkgTests.AddTests/testAdd")
        XCTAssertEqual(match?.lastPathComponent, "ProbePkgTests.xctest")
    }
}
