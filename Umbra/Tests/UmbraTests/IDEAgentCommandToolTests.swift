import AgentKit
import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

// MARK: - Fixtures captured from real Gradle 9.6.1 runs (paths replaced with /proj)

private enum GradleFixture {
    static let compileError = """
    > Task :compileJava FAILED
    /proj/src/main/java/demo/Calc.java:5: error: ';' expected
            return a - b
                        ^
    1 error
    FAILURE: Build failed with an exception.

    * What went wrong:
    Execution failed for task ':compileJava' (registered by plugin class 'org.gradle.api.plugins.JavaBasePlugin').
    > Compilation failed; see the compiler output below.
      /proj/src/main/java/demo/Calc.java:5: error: ';' expected
              return a - b
                          ^
      1 error

    * Try:
    > Check your code and dependencies to fix the compilation error(s)
    > Run with --scan to get full insights from a Build Scan (powered by Develocity).

    BUILD FAILED in 269ms
    """

    static let testFailure = """
    > Task :test FAILED

    CalcTest > addsTwoNumbers FAILED
        java.lang.AssertionError at CalcTest.java:8

    1 test completed, 1 failed

    FAILURE: Build failed with an exception.

    * What went wrong:
    Execution failed for task ':test'.
    > There were failing tests. See the report at: file:///proj/build/reports/tests/test/index.html

    * Try:
    > Run with --scan to get full insights from a Build Scan (powered by Develocity).

    BUILD FAILED in 534ms
    """

    static let configurationFailure = """
    FAILURE: Build failed with an exception.

    * Where:
    Build file '/proj/build.gradle' line: 3

    * What went wrong:
    A problem occurred evaluating root project 'calc'.
    > Could not find method bogus() for arguments [] on root project 'calc'.

    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 1s
    """

    static let failingXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuite name="demo.CalcTest" tests="2" skipped="0" failures="1" errors="0" timestamp="2026-10-04T04:48:48.735Z" hostname="h" time="0.004">
      <properties/>
      <testcase name="addsTwoNumbers" classname="demo.CalcTest" time="0.002">
        <failure message="java.lang.AssertionError: expected:&lt;5&gt; but was:&lt;-1&gt;" type="java.lang.AssertionError">java.lang.AssertionError: expected:&lt;5&gt; but was:&lt;-1&gt;
    \tat org.junit.Assert.fail(Assert.java:89)
    \tat org.junit.Assert.assertEquals(Assert.java:647)
    \tat demo.CalcTest.addsTwoNumbers(CalcTest.java:8)
    \tat java.base/jdk.internal.reflect.DirectMethodHandleAccessor.invoke(DirectMethodHandleAccessor.java:104)
    \tat org.gradle.api.internal.tasks.testing.junit.JUnitTestExecutor.runRequest(JUnitTestExecutor.java:175)
    </failure>
      </testcase>
      <testcase name="subtracts" classname="demo.CalcTest" time="0.001"/>
      <system-out><![CDATA[]]></system-out>
      <system-err><![CDATA[]]></system-err>
    </testsuite>
    """
}

final class IDEGradleSummaryTests: XCTestCase, @unchecked Sendable {
    private let root = URL(fileURLWithPath: "/proj")

    private func input(_ commandLine: String = "gradle test", exit: Int32? = 1, stdout: String = "", stderr: String = "") -> IDEGradleSummary.Input {
        IDEGradleSummary.Input(commandLine: commandLine, projectRoot: root, exitCode: exit, stdout: stdout, stderr: stderr, duration: 3.25)
    }

    func testACompileErrorIsListedOnceWithAProjectRelativeLocation() {
        let summary = IDEGradleSummary.make(input("gradle classes", stdout: GradleFixture.compileError))
        XCTAssertTrue(summary.hasPrefix("`gradle classes` failed (exit code 1) in 3.2 s."), summary)
        XCTAssertTrue(summary.contains("Compiler errors (1):"))
        XCTAssertTrue(summary.contains("  src/main/java/demo/Calc.java:5: ';' expected"), summary)
        XCTAssertEqual(summary.components(separatedBy: "';' expected").count - 1, 1, "Gradle prints the error twice; the model sees it once")
        XCTAssertFalse(summary.contains("Last lines of output"), "no log tail when the cause was found")
    }

    func testFailedTestsShowNameMessageAndTheProjectsFrames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gradle-xml-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try GradleFixture.failingXML.write(to: directory.appendingPathComponent("TEST-demo.CalcTest.xml"), atomically: true, encoding: .utf8)
        var run = input(stdout: GradleFixture.testFailure)
        run.tests = JUnitXMLReportParser.parseReports(in: [directory], projectRoot: root)

        let summary = IDEGradleSummary.make(run)
        XCTAssertTrue(summary.contains("Tests: 2 run, 1 failed, 0 skipped."), summary)
        XCTAssertTrue(summary.contains("  FAILED demo.CalcTest > addsTwoNumbers"))
        XCTAssertTrue(summary.contains("    java.lang.AssertionError: expected:<5> but was:<-1>"))
        XCTAssertTrue(summary.contains("    at demo.CalcTest.addsTwoNumbers(CalcTest.java:8)"))
        XCTAssertFalse(summary.contains("org.junit.Assert"), "framework frames are noise")
        XCTAssertFalse(summary.contains("jdk.internal"))
        XCTAssertFalse(summary.contains("org.gradle"), "Gradle's own frames are noise too")
        XCTAssertFalse(summary.contains("Gradle reports:"), "the test failure is the story, not Gradle's wrapper sentence")
    }

    func testAConfigurationFailureReportsWhatWentWrong() {
        let summary = IDEGradleSummary.make(input(stderr: GradleFixture.configurationFailure))
        XCTAssertTrue(summary.contains("Gradle reports: A problem occurred evaluating root project 'calc'. > Could not find method bogus()"), summary)
    }

    func testWhenNothingStructuredIsFoundTheEndOfTheLogIsShown() {
        let log = (1...100).map { "log line \($0)" }.joined(separator: "\n")
        let summary = IDEGradleSummary.make(input(stdout: log))
        XCTAssertTrue(summary.contains("Last lines of output:"))
        XCTAssertTrue(summary.contains("log line 100"))
        XCTAssertFalse(summary.contains("log line 50\n"), "only the tail, not the log")
    }

    func testSuccessTimeoutAndCancellationHaveTheirOwnVerdicts() {
        XCTAssertTrue(IDEGradleSummary.make(input("gradle build", exit: 0, stdout: "BUILD SUCCESSFUL")).hasPrefix("`gradle build` succeeded in 3.2 s."))
        var timeout = input(exit: nil); timeout.timedOut = true
        XCTAssertTrue(IDEGradleSummary.make(timeout).contains("timed out after 3.2 s and was stopped"))
        var cancelled = input(exit: nil); cancelled.cancelled = true
        XCTAssertTrue(IDEGradleSummary.make(cancelled).contains("was cancelled"))
    }

    func testLongErrorAndFailureListsAreCapped() {
        let errors = (1...30).map { "/proj/A.java:\($0): error: boom \($0)\n  x\n  ^" }.joined(separator: "\n") + "\n30 errors"
        let summary = IDEGradleSummary.make(input(stdout: errors))
        XCTAssertTrue(summary.contains("Compiler errors (30):"))
        XCTAssertTrue(summary.contains("[15 more not shown]"))
    }

    func testOnlyReportDirectoriesWrittenDuringTheRunAreRead() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("gradle-reports-\(UUID().uuidString)")
        let stale = project.appendingPathComponent("old/build/test-results/test")
        let fresh = project.appendingPathComponent("new/build/test-results/test")
        for directory in [stale, fresh] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: project) }
        let oldFile = stale.appendingPathComponent("TEST-a.xml")
        try "<testsuite/>".write(to: oldFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: oldFile.path)
        try "<testsuite/>".write(to: fresh.appendingPathComponent("TEST-b.xml"), atomically: true, encoding: .utf8)

        let found = IDEGradleSummary.freshTestReportDirectories(under: project, since: Date().addingTimeInterval(-60))
        XCTAssertEqual(found.map { $0.resolvingSymlinksInPath().path }, [fresh.resolvingSymlinksInPath().path])
    }
}

final class IDEAgentBufferTriageTests: XCTestCase, @unchecked Sendable {
    private let root = URL(fileURLWithPath: "/proj")

    func testOnlyABufferStillHoldingTheAgentsTextIsTheAgents() {
        let agentText = "class A { int x = 2; }"
        let result = IDEAgentBufferTriage.classify(
            unsaved: [
                "/proj/src/A.java": agentText,
                "/proj/src/B.java": "the user's own edits",
                "/proj/src/C.java": "agent wrote this, then the user typed more",
                "/elsewhere/D.java": "outside the project",
            ],
            root: root,
            written: [
                "src/A.java": CheckpointLog.hash(of: agentText),
                "src/C.java": CheckpointLog.hash(of: "agent wrote this"),
            ])
        XCTAssertEqual(result.agentOwned, ["src/A.java"])
        XCTAssertEqual(result.userOwned, ["src/B.java", "src/C.java"])
    }

    func testNothingUnsavedMeansNothingToDo() {
        XCTAssertEqual(IDEAgentBufferTriage.classify(unsaved: [:], root: root, written: ["a": 1]), .init())
    }
}

final class IDEAgentLiveOutputTests: XCTestCase, @unchecked Sendable {
    func testKeepsTheTailOnWholeLinesAndSaysSo() {
        let lines = (1...100).map { "line \($0)" }.joined(separator: "\n")
        let kept = IDEAgentLiveOutput.append("", lines, limit: 200)
        XCTAssertTrue(kept.hasPrefix("[… earlier output not shown …]\nline "))
        XCTAssertTrue(kept.hasSuffix("line 100"))
        XCTAssertLessThan(kept.count, 260)
        XCTAssertEqual(IDEAgentLiveOutput.append("a\n", "b\n", limit: 200), "a\nb\n")
    }
}

@MainActor
final class IDEAgentSettingsEnvironmentTests: XCTestCase, @unchecked Sendable {
    func testExtraEnvironmentLinesAreParsed() {
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        settings.commandEnvironmentText = "# comment\nFOO=bar\n  PATH = /opt/x/bin \nBAD LINE\n=novalue\nURL=https://a.b/?c=d\n"
        XCTAssertEqual(settings.commandEnvironment, ["FOO": "bar", "PATH": "/opt/x/bin", "URL": "https://a.b/?c=d"])
    }
}

// MARK: - Tools through a fake host

@MainActor
final class CommandHost: IDEAgentHost {
    var agentProjectRoot: URL?
    var unsaved: [String: String] = [:]
    var saved: [String] = []
    var problems: [IDEAgentProblem] = []
    var fresh = IDEAgentFreshProblems()
    var freshRequests: [[String]] = []
    var gradleOutcome: IDEGradleRunOutcome = .notStarted("not configured")
    var gradleRequests: [(tasks: [String], options: [String])] = []
    var javaHome: URL?
    var isGradle = false
    var isMaven = false
    var mavenOutcome: IDEMavenRunOutcome = .notStarted("not configured")
    var mavenRequests: [(goals: [String], options: [String])] = []
    var revealedMaven = 0
    /// When set, `agentRunGradle` runs this real executable (offline) instead of returning `gradleOutcome`.
    var gradleExecutable: String?

    init(root: URL) { agentProjectRoot = root }

    func agentUnsavedBuffers() -> [String: String] { unsaved }
    func agentEditorContext() -> String { "[Editor state]" }
    func agentProblems() -> [IDEAgentProblem] { problems }
    func agentReplaceText(relativePath: String, expecting: String, edits: [AgentTextEdit]) async throws {
        let url = agentProjectRoot!.appendingPathComponent(relativePath)
        try AgentTextEdit.apply(edits, to: expecting).write(to: url, atomically: true, encoding: .utf8)
    }
    func agentCreateFile(relativePath: String, contents: String) async throws {
        let url = agentProjectRoot!.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }
    func agentTrashFile(relativePath: String) async throws {
        try FileManager.default.removeItem(at: agentProjectRoot!.appendingPathComponent(relativePath))
    }
    func agentShowDiff(relativePath: String, original: String?) {}
    func agentCommandEnvironment() async -> [String: String] { AgentCommandEnvironment.make(javaHome: javaHome) }
    func agentSaveBuffers(relativePaths: [String]) async {
        saved += relativePaths
        for path in relativePaths { unsaved.removeValue(forKey: agentProjectRoot!.appendingPathComponent(path).path) }
    }
    var agentIsGradleProject: Bool { isGradle }
    var agentIsMavenProject: Bool { isMaven }
    func agentRevealMaven() { revealedMaven += 1 }
    func agentRunMaven(goals: [String], options: [String], timeout: TimeInterval) async -> IDEMavenRunOutcome {
        mavenRequests.append((goals, options))
        return mavenOutcome
    }
    var revealedGradle = 0
    var shownFiles: [(path: String, line: Int?, column: Int?)] = []
    var commandLines: [(id: UUID, line: String?)] = []

    func agentRevealGradle() { revealedGradle += 1 }
    func agentShowFile(relativePath: String, line: Int?, column: Int?) async throws {
        shownFiles.append((relativePath, line, column))
    }
    func agentShowCommand(id: UUID, title: String, line: String?) {
        commandLines.append((id, line))
    }
    func agentRunGradle(tasks: [String], options: [String], timeout: TimeInterval) async -> IDEGradleRunOutcome {
        gradleRequests.append((tasks, options))
        guard let gradleExecutable, let root = agentProjectRoot else { return gradleOutcome }
        let command = ([gradleExecutable] + tasks + options + ["--console=plain", "--offline", "--no-configuration-cache"])
            .map { "'\($0)'" }.joined(separator: " ")
        var environment = AgentCommandEnvironment.make(javaHome: javaHome)
        environment["PATH"] = (URL(fileURLWithPath: gradleExecutable).deletingLastPathComponent().path) + ":" + (environment["PATH"] ?? "")
        let result = try? await AgentCommandRunner.run(
            AgentCommandSpec(command: command, workingDirectory: root, environment: environment, timeout: timeout), onOutput: { _ in })
        guard let result else { return .failed("could not start gradle") }
        return .finished(GradleCommandResult(exitCode: result.exitCode ?? 1, stdout: result.output, stderr: ""))
    }
    func agentCancelGradle() {}
    func agentFreshProblems(relativePaths: [String]) async -> IDEAgentFreshProblems {
        freshRequests.append(relativePaths)
        return fresh
    }
}

@MainActor
final class IDEAgentCommandToolTests: XCTestCase, @unchecked Sendable {
    private var project: URL!
    private var host: CommandHost!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            project = FileManager.default.temporaryDirectory
                .appendingPathComponent("agent-tools-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            host = CommandHost(root: project)
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            try? FileManager.default.removeItem(at: project)
        }
    }

    private func support() -> IDEAgentCommandSupport {
        IDEAgentCommandSupport(root: project, box: IDEAgentHostBox(host))
    }

    private func context(scope: CheckpointScope? = nil) -> ToolContext {
        ToolContext(workspace: DiskAgentWorkspace(root: project), ledger: ReadLedger(), callID: "c", checkpoint: scope)
    }

    func testTheApprovalCardNamesTheCommandWhereWhyAndWarnings() async throws {
        let tool = IDERunCommandTool(support: support())
        let arguments = try ToolArguments(json: #"{"command":"sudo make install","reason":"to install the tool"}"#)
        let request = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertEqual(request?.command, "sudo make install")
        XCTAssertEqual(request?.workingDirectory, project.path)
        XCTAssertEqual(request?.reason, "to install the tool")
        XCTAssertEqual(request?.editableArgument, "command")
        XCTAssertEqual(request?.warnings, ["Runs with administrator rights (sudo)."])
        XCTAssertEqual(tool.risk, .command)
    }

    /// The model hears its command was stopped, and the run goes on.
    func testARunningCommandIsAJobThatStopsWithoutStoppingTheRun() async throws {
        let jobs = await MainActor.run { IDEAgentJobs() }
        var support = support()
        support.jobs = jobs
        let tool = IDERunCommandTool(support: support)
        let arguments = try ToolArguments(json: #"{"command":"echo started; sleep 30","reason":"test"}"#)
        let context = context()
        let running = Task { try await tool.run(arguments, context: context) }
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { jobs.running.first?.output.text != "started\n" }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let id = await MainActor.run { jobs.running.first?.id }
        let job = try XCTUnwrap(id)
        await MainActor.run {
            XCTAssertEqual(jobs[job]?.callID, "c")
            XCTAssertEqual(jobs[job]?.origin, .agent)
            jobs.stop(job)
        }
        let output = try await running.value
        XCTAssertTrue(output.hasSuffix("[cancelled by the user]"), output)
        await MainActor.run { XCTAssertEqual(jobs[job]?.ending, .stopped) }
    }

    func testTheUsersOwnUnsavedFilesAreNamedAndNeverSaved() async throws {
        let log = CheckpointLog()
        let run = await log.beginRun(label: "x")
        let agentText = "agent text"
        await log.willChange(run: run, path: "A.java", original: "old")
        await log.didChange(run: run, path: "A.java", written: agentText)
        host.unsaved = [
            project.appendingPathComponent("A.java").path: agentText,
            project.appendingPathComponent("Mine.java").path: "my own unsaved work",
        ]
        let scope = CheckpointScope(log: log, run: run)
        let tool = IDERunCommandTool(support: support())

        let request = await tool.approvalRequest(for: try ToolArguments(json: #"{"command":"ls","reason":"r"}"#), context: context(scope: scope))
        XCTAssertTrue(host.commandLines.isEmpty, "asking does not open a terminal tab")
        XCTAssertEqual(request?.notes.count, 2)
        XCTAssertTrue(request?.notes.first?.contains("Saves the files the agent changed first: A.java") == true)
        XCTAssertTrue(request?.notes.last?.contains("unsaved changes in Mine.java") == true)

        _ = try await tool.run(try ToolArguments(json: #"{"command":"echo hi","reason":"r"}"#), context: context(scope: scope))
        XCTAssertEqual(host.saved, ["A.java"], "the agent's buffer is saved before the command, the user's is not")
    }

    func testARunReportsOutputExitCodeAndStreamsProgress() async throws {
        let tool = IDERunCommandTool(support: support())
        let chunks = LockedStrings()
        let ctx = ToolContext(
            workspace: DiskAgentWorkspace(root: project), ledger: ReadLedger(), callID: "c", progress: { chunks.append($0) })
        let output = try await tool.run(try ToolArguments(json: #"{"command":"echo hello; echo oops 1>&2; exit 3","reason":"r"}"#), context: ctx)
        XCTAssertTrue(output.hasPrefix("$ echo hello; echo oops 1>&2; exit 3\n"))
        XCTAssertTrue(output.contains("hello") && output.contains("oops"))
        XCTAssertTrue(output.contains("[exit code 3 after "))
        XCTAssertTrue(chunks.joined.contains("hello"))
        XCTAssertTrue(host.commandLines.first?.line?.hasPrefix("$ echo hello") == true)
        XCTAssertTrue(host.commandLines.contains { $0.line?.contains("hello") == true })
        XCTAssertEqual(host.commandLines.last?.line, nil, "the tab stops accepting output when the command ends")
        XCTAssertEqual(Set(host.commandLines.map(\.id)).count, 1)
    }

    func testTimeoutsAndEmptyOutputAndLongOutputAreFormatted() {
        let timeout = IDERunCommandTool.format(
            command: "sleep 9", result: AgentCommandResult(exitCode: nil, signal: 15, output: "", omittedBytes: 0, timedOut: true, cancelled: false, duration: 5),
            timeout: 5)
        XCTAssertTrue(timeout.contains("(no output)") && timeout.contains("[timed out after 5 s and was killed, with everything it started]"))
        let long = String(repeating: "x\n", count: 50_000)
        let truncated = IDERunCommandTool.format(
            command: "big", result: AgentCommandResult(exitCode: 0, signal: nil, output: long, omittedBytes: 0, timedOut: false, cancelled: false, duration: 1),
            timeout: 120)
        XCTAssertLessThan(truncated.count, 25_000)
        XCTAssertTrue(truncated.contains("characters omitted from the middle"))
    }

    func testLargeOutputIsSavedWholeAndTheMiddleCanBeReadBack() async throws {
        let outputs = IDEAgentToolOutputs(
            directory: project.appendingPathComponent("saved-outputs"), conversationID: UUID())
        let ctx = ToolContext(
            workspace: DiskAgentWorkspace(root: project), ledger: ReadLedger(), callID: "c", outputStore: outputs)
        let tool = IDERunCommandTool(support: support())
        let output = try await tool.run(try ToolArguments(json: #"{"command":"seq 1 20000","reason":"r"}"#), context: ctx)

        XCTAssertLessThan(output.count, 25_000)
        XCTAssertFalse(output.contains("\n10000\n"), "the middle is not shown")
        let pointer = try XCTUnwrap(output.range(of: #"read_tool_output\(id: "out_[0-9a-f]+""#, options: .regularExpression), "the middle says how to read it")
        let id = String(output[pointer].dropFirst(#"read_tool_output(id: ""#.count).dropLast())
        XCTAssertTrue(output.hasSuffix("s]"), "the verdict at the bottom is still last")
        let saved = try XCTUnwrap(outputs.load(id: id))
        XCTAssertTrue(saved.contains("\n10000\n") && saved.hasSuffix("20000\n"))

        let reader = ReadToolOutputTool(store: outputs)
        let found = await reader.execute(argumentsJSON: #"{"id":"\#(id)","pattern":"^10000$"}"#, context: ctx)
        XCTAssertTrue(found.text.contains("1 matching lines of 20000") && found.text.contains("10000\t10000"))
    }

    func testEmptyCommandsAreRejectedAndALaunchFailureIsAnError() async throws {
        let tool = IDERunCommandTool(support: support())
        let empty = await tool.execute(argumentsJSON: #"{"command":"  ","reason":"r"}"#, context: context())
        XCTAssertEqual(empty, .error("The command is empty."))
        try FileManager.default.removeItem(at: project)
        let missing = await tool.execute(argumentsJSON: #"{"command":"ls","reason":"r"}"#, context: context())
        XCTAssertTrue(missing.isError)
    }

    func testRunTestsBuildsTheGradleTaskAndFilters() async throws {
        host.gradleOutcome = .finished(GradleCommandResult(exitCode: 0, stdout: "BUILD SUCCESSFUL", stderr: ""))
        let tool = IDERunTestsTool(support: support())
        let arguments = try ToolArguments(json: #"{"tests":["demo.CalcTest","FooTest.bar"],"module":":app","reason":"r"}"#)

        let request = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertEqual(request?.command, "gradle :app:test --tests demo.CalcTest --tests FooTest.bar")
        XCTAssertNil(request?.editableArgument)

        let output = try await tool.run(arguments, context: context())
        XCTAssertEqual(host.gradleRequests.first?.tasks, [":app:test"])
        XCTAssertEqual(host.gradleRequests.first?.options, ["--tests", "demo.CalcTest", "--tests", "FooTest.bar"])
        XCTAssertTrue(output.contains("succeeded"))

        let plain = try ToolArguments(json: #"{"tests":null,"module":null,"reason":"r"}"#)
        _ = try await tool.run(plain, context: context())
        XCTAssertEqual(host.gradleRequests.last?.tasks, ["test"])
        XCTAssertEqual(host.revealedGradle, 2)
    }

    func testGradleRefusalsBecomeOutputsTheModelCanActOn() async throws {
        host.gradleOutcome = .notStarted("The project is not trusted, so its Gradle build scripts were not run.")
        let tool = IDEGradleTool(support: support())
        let output = await tool.execute(argumentsJSON: #"{"tasks":["classes"],"options":null,"reason":"r"}"#, context: context())
        XCTAssertEqual(output, .error("The project is not trusted, so its Gradle build scripts were not run."))
        XCTAssertEqual(host.revealedGradle, 1, "a run that will not start still opens the Gradle panels, where the reason is written")
        let none = await tool.execute(argumentsJSON: #"{"tasks":[],"reason":"r"}"#, context: context())
        XCTAssertTrue(none.isError)
        XCTAssertEqual(host.revealedGradle, 1, "a call with no task never reaches the runner")
    }

    func testGradleSummarizesACompileFailureForTheModel() async throws {
        host.gradleOutcome = .finished(GradleCommandResult(exitCode: 1, stdout: GradleFixture.compileError, stderr: ""))
        let output = try await IDEGradleTool(support: support()).run(
            try ToolArguments(json: #"{"tasks":["classes"],"reason":"r"}"#), context: context())
        XCTAssertTrue(output.contains("`gradle classes` failed (exit code 1)"))
        XCTAssertTrue(output.contains("Compiler errors (1):"))
    }

    func testOnlyAPlainGradleCommandLineIsParsed() {
        XCTAssertEqual(IDEGradleCommandLine.parse("gradle build"), .init(tasks: ["build"], options: []))
        XCTAssertEqual(
            IDEGradleCommandLine.parse("./gradlew :app:test --tests FooTest.bar --info"),
            .init(tasks: [":app:test"], options: ["--tests", "FooTest.bar", "--info"]))
        XCTAssertEqual(IDEGradleCommandLine.parse("gradlew clean build"), .init(tasks: ["clean", "build"], options: []))
        XCTAssertEqual(IDEGradleCommandLine.parse("  gradle   build  ")?.line, "gradle build")
        XCTAssertEqual(IDEGradleCommandLine.parse("./gradlew build")?.line, "gradle build", "the permission rule sees one spelling")

        for notPlain in [
            "gradle build | tail", "gradle build && ls", "cd x && gradle build", "gradle \"$X\"", "gradle $TASK",
            "gradle build > out.txt", "gradle build; echo", "gradlewrapper build", "gradle", "./gradlew", "gradle --info build",
            "echo gradle build", "sudo gradle build",
        ] {
            XCTAssertNil(IDEGradleCommandLine.parse(notPlain), notPlain)
        }
    }

    func testRunCommandSendsAPlainGradleCommandToTheGradleRunnerInAGradleProject() async throws {
        host.gradleOutcome = .finished(GradleCommandResult(exitCode: 0, stdout: "BUILD SUCCESSFUL", stderr: ""))
        let tool = IDERunCommandTool(support: support(), isGradleProject: true)
        let arguments = try ToolArguments(json: #"{"command":"./gradlew build","reason":"compile"}"#)

        let request = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertEqual(request?.title, "Run Gradle")
        XCTAssertEqual(request?.command, "gradle build")
        XCTAssertNil(request?.editableArgument)
        XCTAssertEqual(tool.permissionSubject(for: arguments), .command("gradle build"))

        let output = try await tool.run(arguments, context: context())
        XCTAssertEqual(host.gradleRequests.first?.tasks, ["build"])
        XCTAssertEqual(host.revealedGradle, 1)
        XCTAssertTrue(output.contains("succeeded"))
        XCTAssertTrue(output.hasSuffix("[Ran through the gradle tool; call it directly next time.]"))
        XCTAssertTrue(host.commandLines.isEmpty, "no terminal tab: it ran in the Gradle console")
    }

    func testRunCommandKeepsEverythingElseAsAShellCommand() async throws {
        let piped = try ToolArguments(json: #"{"command":"gradle build | tail -1","reason":"r"}"#)
        let gradleTool = IDERunCommandTool(support: support(), isGradleProject: true)
        let request = await gradleTool.approvalRequest(for: piped, context: context())
        XCTAssertEqual(request?.title, "Run command")
        XCTAssertEqual(gradleTool.permissionSubject(for: piped), .command("gradle build | tail -1"))

        // Not a Gradle project: even a plain `gradle build` is the shell's business.
        let plain = try ToolArguments(json: #"{"command":"echo gradle build","reason":"r"}"#)
        _ = try await IDERunCommandTool(support: support(), isGradleProject: true).run(plain, context: context())
        let tool = IDERunCommandTool(support: support())
        let direct = try ToolArguments(json: #"{"command":"gradle build","reason":"r"}"#)
        let output = try await tool.run(direct, context: context())
        XCTAssertTrue(host.gradleRequests.isEmpty)
        XCTAssertTrue(output.hasPrefix("$ gradle build\n"))
    }

    func testOnlyAPlainMavenCommandLineIsParsed() {
        XCTAssertEqual(IDEMavenCommandLine.parse("mvn clean package -DskipTests")?.line, "mvn clean package -DskipTests")
        XCTAssertEqual(IDEMavenCommandLine.parse("./mvnw test -Dtest=FooTest#bar")?.options, ["-Dtest=FooTest#bar"])
        XCTAssertEqual(IDEMavenCommandLine.parse("mvnw compile")?.goals, ["compile"])
        for notPlain in ["mvn test | tail", "mvn -q test", "mvn", "mvn test # note", "mvn ~/x", "gradle build", "mvn test && mvn verify"] {
            XCTAssertNil(IDEMavenCommandLine.parse(notPlain), notPlain)
        }
    }

    func testTheMavenToolRunsGoalsAndSummarizesACompileError() async throws {
        host.mavenOutcome = .finished(GradleCommandResult(exitCode: 1, stdout: """
            [INFO] Compiling 3 source files
            [ERROR] COMPILATION ERROR :
            [ERROR] \(project.path)/src/main/java/demo/Calc.java:[12,5] cannot find symbol
            [ERROR] Failed to execute goal org.apache.maven.plugins:maven-compiler-plugin:3.11.0:compile (default-compile) on project demo: Compilation failure
            [ERROR] \(project.path)/src/main/java/demo/Calc.java:[12,5] cannot find symbol
            """, stderr: ""))
        let tool = IDEMavenTool(support: support())
        let arguments = try ToolArguments(json: #"{"goals":["compile"],"options":["-q"],"reason":"r"}"#)

        let request = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertEqual(request?.title, "Run Maven")
        XCTAssertEqual(request?.command, "mvn compile -q")
        XCTAssertEqual(tool.permissionSubject(for: arguments), .command("mvn compile -q"))

        let output = try await tool.run(arguments, context: context())
        XCTAssertEqual(host.mavenRequests.first?.goals, ["compile"])
        XCTAssertEqual(host.mavenRequests.first?.options, ["-q"])
        XCTAssertEqual(host.revealedMaven, 1)
        XCTAssertTrue(output.contains("`mvn compile -q` failed (exit code 1)"))
        XCTAssertTrue(output.contains("Compiler errors (1):"), "the repeated error is listed once")
        XCTAssertTrue(output.contains("src/main/java/demo/Calc.java:12: cannot find symbol"))
        XCTAssertFalse(output.contains("Maven reports:"), "a compile error is the reason")
    }

    func testAMavenRefusalBecomesAnOutputTheModelCanActOn() async {
        host.mavenOutcome = .notStarted("The project is not trusted, so Maven was not run.")
        let output = await IDEMavenTool(support: support()).execute(
            argumentsJSON: #"{"goals":["test"],"reason":"r"}"#, context: context())
        XCTAssertEqual(output, .error("The project is not trusted, so Maven was not run."))
        XCTAssertEqual(host.revealedMaven, 1)
    }

    func testMavenTestFailuresComeFromTheFreshSurefireReports() async throws {
        let reports = project.appendingPathComponent("target/surefire-reports", isDirectory: true)
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuite name="demo.CalcTest" tests="2" failures="1" errors="0" skipped="0">
              <testcase name="adds" classname="demo.CalcTest" time="0.01"/>
              <testcase name="divides" classname="demo.CalcTest" time="0.01">
                <failure message="expected: &lt;2&gt; but was: &lt;3&gt;" type="org.opentest4j.AssertionFailedError">org.opentest4j.AssertionFailedError: expected: &lt;2&gt; but was: &lt;3&gt;
            \tat demo.CalcTest.divides(CalcTest.java:14)</failure>
              </testcase>
            </testsuite>
            """
        try xml.write(to: reports.appendingPathComponent("TEST-demo.CalcTest.xml"), atomically: true, encoding: .utf8)
        host.mavenOutcome = .finished(GradleCommandResult(exitCode: 1, stdout: """
            [INFO] Tests run: 2, Failures: 1, Errors: 0, Skipped: 0
            [ERROR] Failed to execute goal org.apache.maven.plugins:maven-surefire-plugin:3.1.2:test (default-test) on project demo: There are test failures.
            """, stderr: ""))

        let output = try await IDERunTestsTool(support: support(), isMaven: true).run(
            try ToolArguments(json: #"{"tests":["CalcTest#divides"],"module":"app","reason":"r"}"#), context: context())
        XCTAssertEqual(host.mavenRequests.last?.goals, ["test"])
        XCTAssertEqual(host.mavenRequests.last?.options, [
            "-pl", "app", "-am", "-Dtest=CalcTest#divides", "-Dsurefire.failIfNoSpecifiedTests=false"])
        XCTAssertTrue(output.contains("Tests: 2 run, 1 failed, 0 skipped."), output)
        XCTAssertTrue(output.contains("FAILED demo.CalcTest > divides"), output)
        XCTAssertFalse(output.contains("Maven reports:"), "the failed test is the reason")
    }

    func testRunCommandSendsAPlainMvnCommandToTheMavenRunnerInAMavenProject() async throws {
        host.mavenOutcome = .finished(GradleCommandResult(exitCode: 0, stdout: "[INFO] BUILD SUCCESS", stderr: ""))
        let tool = IDERunCommandTool(support: support(), isMavenProject: true)
        let arguments = try ToolArguments(json: #"{"command":"./mvnw -v","reason":"r"}"#)
        XCTAssertEqual(tool.permissionSubject(for: arguments), .command("./mvnw -v"), "an option first stays a shell command")

        let build = try ToolArguments(json: #"{"command":"./mvnw clean test","reason":"r"}"#)
        let request = await tool.approvalRequest(for: build, context: context())
        XCTAssertEqual(request?.title, "Run Maven")
        XCTAssertEqual(request?.command, "mvn clean test")
        let output = try await tool.run(build, context: context())
        XCTAssertEqual(host.mavenRequests.first?.goals, ["clean", "test"])
        XCTAssertTrue(output.hasSuffix("[Ran through the maven tool; call it directly next time.]"))
    }

    func testLoginPathEntriesGoAfterTheJDKAndBeforeTheSystemDirectories() {
        let environment = AgentCommandEnvironment.make(
            javaHome: URL(fileURLWithPath: "/jdks/21"), loginPath: ["/sdk/gradle/bin", "/usr/bin", "/jdks/21/bin"],
            extras: ["PATH": "/extra/bin"], home: "/home/x", temporaryDirectory: "/tmp/x/")
        XCTAssertEqual(
            environment["PATH"],
            "/extra/bin:/jdks/21/bin:/sdk/gradle/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
    }

    func testTheLoginShellPathIsParsedReadOnceAndAFailureMeansNoEntries() async {
        let raw = "last login noise\n__UMBRA_PATH__/a/bin:relative:/a/bin:/gone:/b/bin"
        XCTAssertEqual(IDELoginShellPath.parse(raw, directoryExists: { $0 != "/gone" }), ["/a/bin", "/b/bin"])
        XCTAssertEqual(IDELoginShellPath.parse(nil), [])

        let counter = LockedStrings()
        let found = IDELoginShellPath(reader: { counter.append("x"); return "__UMBRA_PATH__/usr/bin" })
        let first = await found.entries()
        let second = await found.entries()
        XCTAssertEqual(first, ["/usr/bin"])
        XCTAssertEqual(second, first)
        XCTAssertEqual(counter.joined, "x", "asked once")

        let failing = IDELoginShellPath(reader: { counter.append("y"); return nil })
        let none = await failing.entries()
        _ = await failing.entries()
        XCTAssertEqual(none, [])
        XCTAssertEqual(counter.joined, "xy", "a failure is not retried either")
    }

    func testTheRealLoginShellAnswersWithAbsoluteDirectories() async throws {
        let entries = await IDELoginShellPath.parse(IDELoginShellPath.readFromZsh())
        XCTAssertTrue(entries.contains("/usr/bin"), "a login shell always has /usr/bin")
        XCTAssertTrue(entries.allSatisfy { $0.hasPrefix("/") })
    }

    func testDiagnosticsAddsFreshCompilerResultsForTheFilesTheRunChanged() async throws {
        let log = CheckpointLog()
        let run = await log.beginRun(label: "x")
        await log.willChange(run: run, path: "src/A.java", original: "old")
        await log.didChange(run: run, path: "src/A.java", written: "new")
        host.problems = [
            IDEAgentProblem(path: "src/A.java", line: 1, severity: "error", source: "javac", message: "STALE: from the text before the edit"),
            IDEAgentProblem(path: "src/B.java", line: 4, severity: "warning", source: "java-inspection", message: "unused"),
        ]
        host.fresh = IDEAgentFreshProblems(problems: [
            IDEAgentProblem(path: "src/A.java", line: 7, severity: "error", source: "javac", message: "cannot find symbol")
        ])
        let box = IDEAgentHostBox(host)
        let tool = IDEDiagnosticsTool(
            problems: { await box.read(default: []) { $0.agentProblems() } },
            fresh: { await box.freshProblems(relativePaths: $0) })

        let output = await tool.execute(argumentsJSON: "{}", context: context(scope: CheckpointScope(log: log, run: run)))
        XCTAssertEqual(host.freshRequests, [["src/A.java"]])
        XCTAssertTrue(output.text.contains("src/A.java:7: error [javac]: cannot find symbol"))
        XCTAssertFalse(output.text.contains("STALE"), "the compiler's answer for the current text replaces its older rows")
        XCTAssertTrue(output.text.contains("src/B.java:4: warning"), "other files keep what the editor knows")
        XCTAssertLessThan(output.text.range(of: "error")!.lowerBound, output.text.range(of: "warning")!.lowerBound, "errors first")
    }

    func testDiagnosticsSaysWhenTheCompilerCouldNotRunInsteadOfClaimingAllClear() async throws {
        host.fresh = IDEAgentFreshProblems(unavailable: "no JDK is configured for this project")
        let box = IDEAgentHostBox(host)
        let tool = IDEDiagnosticsTool(problems: { [] }, fresh: { await box.freshProblems(relativePaths: $0) })
        let output = await tool.execute(argumentsJSON: #"{"path":"src/A.java"}"#, context: context())
        XCTAssertTrue(output.text.contains("No problems reported for src/A.java"))
        XCTAssertTrue(output.text.contains("the compiler could not be run for fresh results (no JDK is configured"))
    }

    func testToolSummariesNameWhatTheCommandsDo() {
        XCTAssertEqual(IDEAgentToolSummary.title(name: "run_command", arguments: #"{"command":"git status"}"#), "run_command  git status")
        XCTAssertEqual(IDEAgentToolSummary.title(name: "gradle", arguments: #"{"tasks":["clean","build"]}"#), "gradle  clean build")
        XCTAssertEqual(IDEAgentToolSummary.title(name: "run_tests", arguments: #"{"module":":app","tests":["FooTest"]}"#), "run_tests  :app FooTest")
        XCTAssertEqual(IDEAgentToolSummary.title(name: "show_file", arguments: #"{"path":"src/A.java","line":4}"#), "show_file  src/A.java:4")
    }

    func testShowFileOpensThePathAndRefusesWhatIsMissingOrOutside() async throws {
        let file = project.appendingPathComponent("src/A.java")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "class A {}\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("dir"), withIntermediateDirectories: true)
        let tool = IDEShowFileTool(root: project, box: IDEAgentHostBox(host))
        XCTAssertTrue(tool.isOffered(in: .plan))
        XCTAssertTrue(tool.isOffered(in: .acceptEdits))

        let output = try await tool.run(try ToolArguments(json: #"{"path":"src/A.java","line":1,"column":1}"#), context: context())
        XCTAssertEqual(output, "Opened src/A.java at line 1.")
        XCTAssertEqual(host.shownFiles.first?.path, "src/A.java")
        XCTAssertEqual(host.shownFiles.first?.line, 1)
        XCTAssertEqual(host.shownFiles.first?.column, 1)

        let missing = await tool.execute(argumentsJSON: #"{"path":"nope.java"}"#, context: context())
        XCTAssertTrue(missing.isError)
        let outside = await tool.execute(argumentsJSON: #"{"path":"/etc/passwd"}"#, context: context())
        XCTAssertTrue(outside.isError)
        let escape = await tool.execute(argumentsJSON: #"{"path":"../secret"}"#, context: context())
        XCTAssertTrue(escape.isError)
        let directory = await tool.execute(argumentsJSON: #"{"path":"dir"}"#, context: context())
        XCTAssertTrue(directory.isError)
        let badLine = await tool.execute(argumentsJSON: #"{"path":"src/A.java","line":0}"#, context: context())
        XCTAssertTrue(badLine.isError)
        XCTAssertEqual(host.shownFiles.count, 1)
    }

    // MARK: - Workspace sandbox (Seatbelt, direct builds only)

    func testSandboxWrapsArgv() {
        let direct = AgentCommandSpec(command: "git status", workingDirectory: project, environment: [:], timeout: 10)
        XCTAssertEqual(direct.request().executable, "/bin/zsh")
        XCTAssertEqual(direct.request().arguments, ["-c", "git status"])
        var sandboxed = direct
        sandboxed.sandboxProfile = "(version 1)"
        let wrapped = sandboxed.request()
        XCTAssertEqual(wrapped.executable, "/usr/bin/sandbox-exec")
        XCTAssertEqual(wrapped.arguments, ["-p", "(version 1)", "/bin/zsh", "-c", "git status"])
    }

    func testSandboxProfileConfinesWritesAndDeniesCredentials() {
        let profile = IDEAgentSandboxProfile.make(
            projectRoot: "/proj", home: "/Users/t", tmpdir: "/tmp/x",
            secretGlobs: ["*.key", "# comment", ""], blockNetwork: false)
        XCTAssertTrue(profile.contains(#"(subpath "/proj")"#))
        XCTAssertTrue(profile.contains(#"(subpath "/Users/t/.gradle")"#))
        XCTAssertTrue(profile.contains(#"(subpath "/Users/t/.m2")"#))
        XCTAssertTrue(profile.contains(".ssh"), "credential dirs are denied")
        XCTAssertTrue(profile.contains("(allow network*)"))
        XCTAssertFalse(profile.contains("(deny network*)"))
        XCTAssertTrue(profile.contains(#".git(/|$)"#), ".git writes are denied")
        XCTAssertFalse(
            profile.split(separator: "\n").contains { $0.hasPrefix("(deny file-read*") && $0.contains(".git") },
            ".git stays readable")
        XCTAssertTrue(profile.contains(#"[^/]*\.key"#), "user globs convert to regex")
        let blocked = IDEAgentSandboxProfile.make(projectRoot: "/proj", blockNetwork: true)
        XCTAssertTrue(blocked.contains("(deny network*)"))
        XCTAssertFalse(blocked.contains("(allow network*)"))
    }

    func testSandboxDenialDetection() {
        XCTAssertTrue(IDEAgentSandboxProfile.denialDetected(exitCode: 1, output: "touch: x: Operation not permitted"))
        XCTAssertTrue(IDEAgentSandboxProfile.denialDetected(exitCode: 1, output: "zsh:1: operation not permitted: .git/x"))
        XCTAssertTrue(IDEAgentSandboxProfile.denialDetected(exitCode: 1, output: "deny(1) file-write* /x"))
        XCTAssertFalse(IDEAgentSandboxProfile.denialDetected(exitCode: 0, output: "Operation not permitted"))
        XCTAssertFalse(IDEAgentSandboxProfile.denialDetected(exitCode: 1, output: "all good"))
        XCTAssertFalse(IDEAgentSandboxProfile.denialDetected(exitCode: nil, output: "Operation not permitted"))
    }

    func testSandboxApprovalNotesNameTheSandbox() async throws {
        let arguments = try ToolArguments(json: #"{"command":"git status"}"#)
        var tool = IDERunCommandTool(support: support())
        let plain = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertFalse(plain?.notes.joined(separator: "\n").contains("sandbox") ?? true)
        tool.sandbox = IDEAgentSandboxChoice(profile: "(version 1)")
        let first = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertTrue(first?.notes.joined(separator: "\n").contains("First sandboxed run") ?? false)
        tool.sandbox?.grant()
        let later = await tool.approvalRequest(for: arguments, context: context())
        XCTAssertTrue(later?.notes.joined(separator: "\n").contains("Runs sandboxed") ?? false)
    }

    private func sandboxContext(
        ask: (@Sendable (UserQuestion) async -> String?)? = nil, preapproved: Bool = false
    ) -> ToolContext {
        ToolContext(
            workspace: DiskAgentWorkspace(root: project), ledger: ReadLedger(), callID: "c",
            ask: ask, preapproved: preapproved)
    }

    private func sandboxTool() throws -> IDERunCommandTool {
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let profile = IDEAgentSandboxProfile.make(projectRoot: project.path)
        return IDERunCommandTool(support: support(), sandbox: IDEAgentSandboxChoice(profile: profile))
    }

    private func denialCommand() throws -> ToolArguments {
        try ToolArguments(json: #"{"command":"echo probe > .git/sb-retry"}"#)
    }

    func testSandboxDenialAsksAndRetriesOutside() async throws {
        try XCTSkipUnless(IDEAgentSandbox.isAvailable, "needs sandbox-exec outside the App Sandbox")
        let asked = LockedStrings()
        let tool = try sandboxTool()
        let output = try await tool.run(try denialCommand(), context: sandboxContext(ask: { question in
            asked.append(question.question)
            return IDERunCommandTool.retryOutsideOption
        }))
        XCTAssertEqual(asked.joined, "Run outside the sandbox?")
        XCTAssertTrue(output.lowercased().contains("operation not permitted"), "the output says the sandbox blocked it")
        XCTAssertTrue(output.contains("Retried outside the sandbox"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent(".git/sb-retry").path))
    }

    func testSandboxDenialKeptWhenDeclined() async throws {
        try XCTSkipUnless(IDEAgentSandbox.isAvailable, "needs sandbox-exec outside the App Sandbox")
        let tool = try sandboxTool()
        let output = try await tool.run(try denialCommand(), context: sandboxContext(ask: { _ in
            IDERunCommandTool.keepSandboxedOption
        }))
        XCTAssertTrue(output.contains("Kept the sandboxed result"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".git/sb-retry").path))
    }

    func testSandboxDenialRetriesWithoutAskingWhenPreallowed() async throws {
        try XCTSkipUnless(IDEAgentSandbox.isAvailable, "needs sandbox-exec outside the App Sandbox")
        let tool = try sandboxTool()
        let output = try await tool.run(try denialCommand(), context: sandboxContext(
            ask: { _ in XCTFail("rules pre-allowed this command"); return nil }, preapproved: true))
        XCTAssertTrue(output.contains("Retried outside the sandbox"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent(".git/sb-retry").path))
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ text: String) { lock.withLock { items.append(text) } }
    var joined: String { lock.withLock { items.joined() } }
}
