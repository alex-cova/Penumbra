import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

/// What the "Gradle sync failed" notification says: the cause, not Gradle's closing "Run with --stacktrace" lines.
@MainActor
final class IDEGradleSyncFailureSummaryTests: XCTestCase {
    private let boilerplate = """

        * Try:
        > Run with --stacktrace option to get the stack trace.
        > Run with --info or --debug option to get more log output.
        > Run with --scan to get full insights from a Build Scan (powered by Develocity).
        > Get more help at https://help.gradle.org.

        BUILD FAILED in 15s
        """

    func testAJDKTooNewForGradleIsNamed() {
        let stderr = """

            FAILURE: Build failed with an exception.

            * What went wrong:
            BUG! exception in phase 'semantic analysis' in source unit '_BuildScript_' Unsupported class file major version 71
            > Unsupported class file major version 71
            """ + boilerplate
        let summary = IDEGradleProjectSystem.syncFailedSummary(result: GradleCommandResult(exitCode: 1, stdout: "", stderr: stderr))
        XCTAssertTrue(summary.hasPrefix("Gradle exited 1: this Gradle cannot run on JDK 27"), summary)
        XCTAssertTrue(summary.contains("Choose an older JDK in Settings"), summary)
        XCTAssertFalse(summary.contains("--stacktrace"), summary)
    }

    func testAnyOtherFailureShowsWhatWentWrongInsteadOfTheBoilerplate() {
        let stderr = """

            FAILURE: Build failed with an exception.

            * Where:
            Build file 'build.gradle.kts' line: 3

            * What went wrong:
            Plugin [id: 'nope'] was not found
            """ + boilerplate
        let summary = IDEGradleProjectSystem.syncFailedSummary(result: GradleCommandResult(exitCode: 1, stdout: "", stderr: stderr))
        XCTAssertEqual(summary, "Gradle exited 1\nPlugin [id: 'nope'] was not found")
    }

    func testOutputWithoutThatBlockStillKeepsItsLastLines() {
        let summary = IDEGradleProjectSystem.syncFailedSummary(result: GradleCommandResult(exitCode: 2, stdout: "", stderr: "a\nb"))
        XCTAssertEqual(summary, "Gradle exited 2\na\nb")
    }
}
