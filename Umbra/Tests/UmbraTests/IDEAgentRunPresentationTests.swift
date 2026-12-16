import AgentKit
import Foundation
import Testing
@testable import Umbra

@Suite struct IDEAgentRunPresentationTests {
    private typealias Inputs = IDEAgentRunPresentation.Inputs

    private func approval() -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: .toolCall(name: "run_command"), text: "{}")
        entry.approval = ApprovalRequest(title: "Run", command: "ls", callID: "a", toolName: "run_command")
        return entry
    }

    private func failure(canRetry: Bool = false, canResume: Bool = false) -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: .error, text: "The provider answered 500.\nMore detail.")
        entry.canRetry = canRetry
        entry.canResume = canResume
        return entry
    }

    private let retry = IDEAgentRetryState(attempt: 2, nextAttemptAt: Date(timeIntervalSince1970: 100), exhaustedLimit: nil)

    @Test func aDecisionOutOfViewWinsOverEverythingElse() {
        let inputs = Inputs(
            pendingDecision: approval(), isPendingCardVisible: false, retry: retry, isRunning: true, status: "Running…",
            lingeringCount: 2, queueCount: 3)
        let presentation = IDEAgentRunPresentation.make(inputs)
        guard case .decision = presentation.lane else {
            Issue.record("expected the decision")
            return
        }
        #expect(presentation.queueCount == 3)
        #expect(!presentation.allowsToast)
    }

    @Test func aDecisionOnScreenLeavesTheStripEmptyAndNeverClaimsToBeWorking() {
        let presentation = IDEAgentRunPresentation.make(
            Inputs(pendingDecision: approval(), isPendingCardVisible: true, isRunning: true, status: "Waiting for your approval…"))
        #expect(presentation.lane == .absent)
        #expect(!presentation.allowsToast)
    }

    @Test func aWaitingRetryComesBeforeProgress() {
        let presentation = IDEAgentRunPresentation.make(Inputs(retry: retry, isRunning: true, status: "Retrying in 3 s"))
        #expect(presentation.lane == .retry(retry))
        #expect(presentation.allowsToast)
    }

    @Test func aRunningChatShowsWhatItIsDoing() {
        #expect(IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "Reading 3 files…")).lane == .working("Reading 3 files…"))
        #expect(IDEAgentRunPresentation.make(Inputs(isRunning: true, status: nil)).lane == .working("Working…"))
        #expect(IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "")).lane == .working("Working…"))
    }

    @Test func aFailedRunOffersRetryOnlyWhenThatIsPossible() {
        let retryable = failure(canRetry: true)
        let lane = IDEAgentRunPresentation.make(Inputs(finalEntry: retryable)).lane
        #expect(lane == .failed(entryID: retryable.id, text: retryable.text, canRetry: true, canResume: false))

        let plain = failure()
        guard case let .failed(_, _, canRetry, canResume) = IDEAgentRunPresentation.make(Inputs(finalEntry: plain)).lane else {
            Issue.record("expected the failure"); return
        }
        #expect(!canRetry && !canResume)

        let interrupted = failure(canResume: true)
        guard case .failed(_, _, _, let resumes) = IDEAgentRunPresentation.make(Inputs(finalEntry: interrupted)).lane else {
            Issue.record("expected the failure"); return
        }
        #expect(resumes)
    }

    @Test func anOldErrorIsNotAFailureOnceSomethingFollowsIt() {
        let lane = IDEAgentRunPresentation.make(Inputs(finalEntry: IDEAgentEntry(kind: .user, text: "try again"))).lane
        #expect(lane == .absent)
    }

    @Test func aStopWithChangesSaysTheyAreKept() {
        let notice = IDEAgentEntry(kind: .notice, text: "Stopped.")
        #expect(IDEAgentRunPresentation.make(Inputs(finalEntry: notice, endedByStop: true, changedFilesInLastTurn: 2)).lane
            == .stopped(changedFiles: 2))
        // Nothing was changed: the transcript's own "Stopped." is enough.
        #expect(IDEAgentRunPresentation.make(Inputs(finalEntry: notice, endedByStop: true)).lane == .absent)
        // The user has moved on.
        let next = IDEAgentEntry(kind: .user, text: "go on")
        #expect(IDEAgentRunPresentation.make(Inputs(finalEntry: next, endedByStop: true, changedFilesInLastTurn: 2)).lane == .absent)
    }

    @Test func staleProgressIsGoneTheMomentTheRunEnds() {
        // The status text may still be set for an instant; with no run it is not shown.
        let presentation = IDEAgentRunPresentation.make(Inputs(isRunning: false, status: "Running ./gradlew test…"))
        #expect(presentation.lane == .absent)
    }

    @Test func helpersThatOutliveTheReplyAreShown() {
        let lane = IDEAgentRunPresentation.make(Inputs(lingeringCount: 2, isStoppingSubagents: true)).lane
        #expect(lane == .lingering(count: 2, isStopping: true))
    }

    @Test func aToastWaitsOnlyForADecision() {
        #expect(IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "x")).allowsToast)
        #expect(IDEAgentRunPresentation.make(Inputs(pendingDecision: approval(), isPendingCardVisible: false)).allowsToast == false)
    }

    @Test func voiceOverHearsAChangeOfLaneAndNeverProgress() {
        #expect(IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "Reading…")).announcement == nil)
        #expect(IDEAgentRunPresentation.make(Inputs()).announcement == nil)
        let decision = IDEAgentRunPresentation.make(Inputs(pendingDecision: approval(), isPendingCardVisible: false))
        #expect(decision.announcement == "The agent asks to Run")
        let failed = IDEAgentRunPresentation.make(Inputs(finalEntry: failure()))
        #expect(failed.announcement == "The run failed. The provider answered 500.")
        #expect(IDEAgentRunPresentation.make(Inputs(retry: retry)).announcement == retry.title)
    }

    @Test func theKindChangesOnlyWhenTheLaneDoes() {
        let a = IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "Reading 1 file…"))
        let b = IDEAgentRunPresentation.make(Inputs(isRunning: true, status: "Editing Calc.java…"))
        #expect(a.lane != b.lane)
        #expect(a.kind == b.kind)
        let first = failure()
        let second = failure()
        #expect(IDEAgentRunPresentation.make(Inputs(finalEntry: first)).kind
            != IDEAgentRunPresentation.make(Inputs(finalEntry: second)).kind)
    }
}

@Suite struct IDEAgentActivityTextTests {
    private func call(_ name: String, _ arguments: String = "{}") -> IDEAgentActivityText.Call {
        IDEAgentActivityText.Call(name: name, arguments: arguments)
    }

    @Test func readingNamesTheFileOrCountsThem() {
        #expect(IDEAgentActivityText.current(calls: [call("read_file", #"{"path":"src/Calc.java"}"#)]) == "Reading Calc.java…")
        #expect(IDEAgentActivityText.current(calls: [
            call("read_file", #"{"path":"a.java"}"#), call("read_file", #"{"path":"b.java"}"#),
            call("read_file", #"{"path":"c.java"}"#)
        ]) == "Reading 3 files…")
    }

    @Test func searchingIsNotReading() {
        #expect(IDEAgentActivityText.current(calls: [call("grep", #"{"pattern":"x"}"#), call("glob")]) == "Searching the project…")
    }

    @Test func editingNamesTheFile() {
        #expect(IDEAgentActivityText.current(calls: [call("edit_file", #"{"path":"src/main/Calc.java"}"#)]) == "Editing Calc.java…")
        #expect(IDEAgentActivityText.current(calls: [
            call("edit_file", #"{"path":"a"}"#), call("write_file", #"{"path":"b"}"#)
        ]) == "Editing 2 files…")
    }

    @Test func aCommandShowsItsLine() {
        #expect(IDEAgentActivityText.current(calls: [call("run_command", #"{"command":"./gradlew test"}"#)])
            == "Running ./gradlew test…")
        #expect(IDEAgentActivityText.current(calls: [call("run_tests", #"{"module":":app"}"#)])
            == "Running gradle :app:test…")
    }

    @Test func mixedCallsShowTheTwoMostConsequential() {
        let text = IDEAgentActivityText.current(calls: [
            call("read_file", #"{"path":"a"}"#), call("edit_file", #"{"path":"Calc.java"}"#),
            call("run_command", #"{"command":"ls"}"#)
        ])
        #expect(text == "Running ls · Editing Calc.java…")
    }

    @Test func aLongCommandIsCutAndAnUnknownToolIsNamed() {
        let long = String(repeating: "x", count: 200)
        let text = IDEAgentActivityText.current(calls: [call("run_command", "{\"command\":\"\(long)\"}")])
        #expect((text?.count ?? 0) <= 70)
        #expect(text?.hasSuffix("…") == true)
        #expect(IDEAgentActivityText.current(calls: [call("mystery")]) == "Running mystery…")
        #expect(IDEAgentActivityText.current(calls: []) == nil)
    }
}
