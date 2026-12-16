import AgentKit
import Foundation
import Testing
@testable import Umbra

@Suite struct IDEAgentRunVerificationTests {
    private func call(_ name: String, _ arguments: String, output: ToolOutput?) -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: .toolCall(name: name), text: arguments)
        entry.output = output
        return entry
    }

    private let edit = #"{"path":"Calc.java"}"#

    @Test func aRunWithNoTestCallWasNotChecked() {
        let entries = [call("edit_file", #"{"path":"Calc.java"}"#, output: ToolOutput("ok")), call("read_file", "{}", output: ToolOutput("x"))]
        #expect(IDEAgentRunVerification.make(entries: entries) == .notRun)
        #expect(IDEAgentRunVerification.make(entries: []) == .notRun)
    }

    @Test func aPassingTestRunNamesTheCommandAndCount() {
        let output = ToolOutput("`gradle :app:test` succeeded in 4.2 s.\nTests: 12 run, 0 failed, 1 skipped.")
        let result = IDEAgentRunVerification.make(entries: [call("run_tests", #"{"module":":app"}"#, output: output)])
        #expect(result == .passed(command: "gradle :app:test", testsRun: 12))
        #expect(result.summary == "Tests passed · gradle :app:test (12 run)")
    }

    @Test func aFailingRunKeepsItsSummaryLine() {
        let output = ToolOutput.error("`gradle :app:test` failed (exit code 1) in 3.0 s.\nTests: 12 run, 2 failed, 0 skipped.\n  Calc.add failed")
        let result = IDEAgentRunVerification.make(entries: [call("run_tests", #"{"module":":app"}"#, output: output)])
        #expect(result == .failed(command: "gradle :app:test", detail: "Tests: 12 run, 2 failed, 0 skipped."))
        #expect(result.isFailure)
    }

    @Test func aTestSummaryWithFailuresFailsEvenWhenTheToolDidNotSayError() {
        let output = ToolOutput("Tests: 3 run, 1 failed, 0 skipped.")
        let result = IDEAgentRunVerification.make(entries: [call("run_tests", "{}", output: output)])
        #expect(result.isFailure)
    }

    @Test func mavenThatSkippedTheTestsIsSaidSo() {
        let output = ToolOutput("`mvn test` succeeded in 2.0 s.\nMaven skipped the tests (-DskipTests is set, in the Maven panel or the project).")
        let result = IDEAgentRunVerification.make(entries: [call("maven", #"{"goals":["test"]}"#, output: output)])
        guard case .skipped = result else {
            Issue.record("expected skipped, got \(result)")
            return
        }
        #expect(result.summary.hasPrefix("Tests skipped"))
    }

    @Test func theLastVerifyingCallDecidesNotTheFirst() {
        let failing = call("run_tests", "{}", output: ToolOutput.error("failed"))
        let passing = call("run_tests", "{}", output: ToolOutput("`gradle test` succeeded in 1 s."))
        #expect(IDEAgentRunVerification.make(entries: [failing, passing]).isFailure == false)
        #expect(IDEAgentRunVerification.make(entries: [passing, failing]).isFailure)
    }

    @Test func aBuildToolInAShellCountsAndAnEchoDoesNot() {
        let gradle = call("run_command", #"{"command":"./gradlew test --tests Foo"}"#, output: ToolOutput("BUILD SUCCESSFUL\n[exit code 0]"))
        #expect(IDEAgentRunVerification.make(entries: [gradle]) == .passed(command: "./gradlew test --tests Foo", testsRun: nil))
        let echo = call("run_command", #"{"command":"echo test"}"#, output: ToolOutput("test"))
        #expect(IDEAgentRunVerification.make(entries: [echo]) == .notRun)
        let failed = call("run_command", #"{"command":"mvn verify"}"#, output: ToolOutput("[ERROR] boom\n[exit code 1]"))
        #expect(IDEAgentRunVerification.make(entries: [failed]).isFailure)
    }

    @Test func aCallThatHasNotFinishedIsNotAResult() {
        #expect(IDEAgentRunVerification.make(entries: [call("run_tests", "{}", output: nil)]) == .notRun)
    }
}
