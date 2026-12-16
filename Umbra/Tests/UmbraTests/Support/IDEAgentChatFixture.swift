import AgentKit
import Foundation

@testable import Umbra

/// One deterministic conversation, reused by the chat-UX snapshots and behaviour tests
/// (`docs/AGENT_CHAT_UX_PLAN.md`, phase 1). Checkpoints are cumulative: each one adds to the chat the
/// previous one built, so a test renders them in order on one conversation.
///
/// `queued` and `finished` need a real run (`isRunning` and the "files changed" card come only from one),
/// so they are built by the tests that own a mock client; see `IDEAIModeSnapshotTests.testConversationBaseline`.
@MainActor
enum IDEAgentChatFixture {
    enum Checkpoint: String, CaseIterable {
        /// A long prompt, three file reads and an answer with a fence and a wide table.
        case streaming
        /// A failed test run.
        case failed
        /// A command waiting for approval.
        case approval
    }

    static let longPrompt = """
        The price column in the invoice export is wrong for orders that mix currencies, and the rounding \
        in `InvoiceTotals.sum` drifts by a cent on large baskets. Find out why, fix it without changing \
        the public API, and add a regression test next to the existing ones. Please also tell me whether \
        anything else calls `sum` with a currency it does not expect, and compare the options for the \
        rounding mode in a table so I can pick one.
        """

    /// Eight columns, long paths, empty cells, right-aligned numbers, an escaped pipe, emoji and CJK.
    static let wideTable = """
        | Option | Mode | Path | Owner | Cents | Drift | Risk | Notes |
        |:--|:-:|:--|:--|--:|--:|:--|:--|
        | A | HALF_UP | src/main/java/com/example/billing/InvoiceTotals.java | billing | 1 | 0.4 | low | Matches the spreadsheet |
        | B | HALF_EVEN | src/main/java/com/example/billing/rounding/BankersRounding.java | | 12 | 0.0 | medium | Needs a migration ✅ |
        | C | DOWN | src/main/java/com/example/billing/Legacy.java | 经理 | 130 | 2.5 | high | Splits a \\| b in the legacy feed |
        """

    static let answer = """
        The drift comes from rounding each line before summing. Summing first and rounding once fixes it:

        ```swift
        func sum(_ lines: [Line]) -> Decimal {
            lines.reduce(0) { $0 + $1.amount }
        }
        ```

        Options for the rounding mode:

        \(wideTable)

        `HALF_EVEN` is the safest choice.
        """

    /// Builds the chat up to and including `checkpoint`. Call once per checkpoint, in order.
    static func apply(_ checkpoint: Checkpoint, to chat: IDEAgentConversation) {
        switch checkpoint {
        case .streaming:
            chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: longPrompt))
            for (index, path) in ["InvoiceTotals.java", "Line.java", "InvoiceTotalsTest.java"].enumerated() {
                let id = "read-\(index)"
                chat.handle(.toolCallStarted(id: id, name: "read_file"))
                chat.handle(.toolCallArguments(id: id, name: "read_file", arguments: #"{"path":"src/\#(path)"}"#))
                chat.handle(.toolCallFinished(id: id, name: "read_file", output: ToolOutput("// \(path)")))
            }
            chat.handle(.assistantMessage(answer))
            // The next answer is still arriving: only the first half of its table has been sent.
            chat.handle(.textDelta("Checking the other callers now.\n\n| Caller | Currency |\n|---|---|\n| Export"))
        case .failed:
            chat.handle(.assistantMessage("Running the new test."))
            chat.handle(.toolCallStarted(id: "t", name: "run_tests"))
            chat.handle(.toolCallArguments(id: "t", name: "run_tests", arguments: #"{"tests":["InvoiceTotalsTest"]}"#))
            chat.handle(.toolCallFinished(
                id: "t", name: "run_tests",
                output: ToolOutput.error("InvoiceTotalsTest.mixedCurrencies failed: expected 10.01 but was 10.00")))
        case .approval:
            chat.handle(.toolCallStarted(id: "a", name: "run_command"))
            chat.handle(.toolCallArguments(id: "a", name: "run_command", arguments: #"{"command":"./gradlew test --tests InvoiceTotalsTest"}"#))
            chat.handle(.approvalRequested(ApprovalRequest(
                title: "Run a command", command: "./gradlew test --tests InvoiceTotalsTest", callID: "a", toolName: "run_command")))
        }
    }
}
