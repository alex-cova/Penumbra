import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

/// What the agent is told after a Maven run. A wrong verdict here sends it after the wrong problem.
final class IDEMavenSummaryTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/work/shop")

    private func summary(
        exit: Int32? = 1, _ stdout: String = "", stderr: String = "", timedOut: Bool = false, cancelled: Bool = false,
        tests: [JavaTestCaseResult]? = nil
    ) -> String {
        IDEMavenSummary.make(.init(
            commandLine: "mvn -q test", projectRoot: root, exitCode: exit, stdout: stdout, stderr: stderr, duration: 1.25,
            timedOut: timedOut, cancelled: cancelled, tests: tests.map(JavaTestRunResult.init(cases:))
        ))
    }

    private func test(_ name: String, _ status: JavaTestCaseResult.Status, message: String? = nil) -> JavaTestCaseResult {
        JavaTestCaseResult(className: "shop.CartTest", name: name, status: status, duration: 0, message: message)
    }

    func testARunThatWasStoppedIsNotCalledAFailure() {
        XCTAssertTrue(summary(exit: 143, timedOut: true).hasPrefix("`mvn -q test` timed out after 1.2 s and was stopped."))
        XCTAssertTrue(summary(exit: 143, cancelled: true).hasPrefix("`mvn -q test` was cancelled after 1.2 s."))
    }

    func testCompilerErrorsAreListedOnceWithTheirPlaceInTheProject() {
        let error = "[ERROR] /work/shop/src/main/java/shop/Cart.java:[12,5] cannot find symbol"
        let text = summary("""
        \(error)
        [INFO] 1 error
        \(error)
        [ERROR] /elsewhere/Other.java:[3,1] ';' expected
        [ERROR] Failed to execute goal org.apache.maven.plugins:maven-compiler-plugin:3.11:compile
        """)
        XCTAssertEqual(text.split(separator: "\n").map(String.init), [
            "`mvn -q test` failed (exit code 1) in 1.2 s.",
            "Compiler errors (2):",
            "  src/main/java/shop/Cart.java:12: cannot find symbol",
            "  /elsewhere/Other.java:3: ';' expected",
        ])
    }

    func testTheSameMessageOnTwoLinesIsTwoErrors() {
        let output = "[ERROR] /work/shop/A.java:[1,1] bad\n[ERROR] /work/shop/A.java:[2,1] bad"
        XCTAssertEqual(IDEMavenSummary.compilerErrors(in: output, root: root), ["A.java:1: bad", "A.java:2: bad"])
    }

    func testALongListSaysHowManyAreLeftOut() {
        let output = (1...20).map { "[ERROR] /work/shop/A.java:[\($0),1] bad" }.joined(separator: "\n")
        let text = summary(output)
        XCTAssertTrue(text.contains("Compiler errors (20):"))
        XCTAssertTrue(text.contains("[5 more not shown]"))
        XCTAssertFalse(text.contains("A.java:16:"))
    }

    func testFailedTestsReplaceMavensGenericLine() {
        let text = summary(
            "[ERROR] Failed to execute goal surefire:test: There are test failures.",
            tests: [test("adds", .passed), test("removes", .failed, message: "expected 1\nbut was 2"), test("later", .skipped)]
        )
        XCTAssertTrue(text.contains("Tests: 3 run, 1 failed, 1 skipped."), text)
        XCTAssertTrue(text.contains("FAILED shop.CartTest > removes\n    expected 1"), text)
        XCTAssertFalse(text.contains("Maven reports"), text)
    }

    func testAFailureOutsideTheCompilerAndTestsGivesMavensReason() {
        let text = summary(
            "[INFO] x\n[ERROR] Failed to execute goal on project shop: Could not resolve dependencies",
            tests: [test("adds", .passed)]
        )
        XCTAssertTrue(text.hasSuffix("Maven reports: Failed to execute goal on project shop: Could not resolve dependencies"), text)
    }

    func testAnUnexplainedFailureShowsTheEndOfTheOutputOnly() {
        let text = summary((1...100).map { "line \($0)" }.joined(separator: "\n"), stderr: "mvn: bad option")
        XCTAssertTrue(text.contains("Last lines of output:\n  line 61\n"), text)
        XCTAssertTrue(text.hasSuffix("  line 100"))
    }

    func testASuccessfulRunWithSkippedTestsSaysSo() {
        let text = summary(exit: 0, "[INFO] Tests are skipped.")
        XCTAssertTrue(text.hasPrefix("`mvn -q test` succeeded in"))
        XCTAssertTrue(text.contains("Maven skipped the tests"))
        XCTAssertFalse(text.contains("Last lines"))
    }

    // MARK: Reports

    /// A module that did not run keeps its old reports. They must not be told as this run's results.
    func testOnlyReportsWrittenDuringTheRunAreRead() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("maven-reports-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: project) }
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        func report(_ folder: String, _ name: String, age: TimeInterval) throws {
            let directory = project.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(name)
            try Data("<testsuite/>".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: started.addingTimeInterval(age)], ofItemAtPath: file.path)
        }
        try report("fresh/target/surefire-reports", "TEST-a.xml", age: 5)
        try report("both/target/failsafe-reports", "TEST-old.xml", age: -500)
        try report("both/target/failsafe-reports", "TEST-new.xml", age: 5)
        try report("stale/target/surefire-reports", "TEST-a.xml", age: -500)
        try report("text/target/surefire-reports", "a.txt", age: 5)
        try report("app/src/target/surefire-reports", "TEST-fixture.xml", age: 5)
        try report("elsewhere/surefire-reports", "TEST-a.xml", age: 5)

        let found = IDEMavenSummary.freshTestReportDirectories(under: project, since: started)
        XCTAssertEqual(found.map { $0.pathComponents.suffix(3).joined(separator: "/") }.sorted(),
                       ["both/target/failsafe-reports", "fresh/target/surefire-reports"])
    }
}
