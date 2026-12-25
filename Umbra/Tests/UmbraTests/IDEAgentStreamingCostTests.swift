import AgentKit
import AppKit
import Observation
import SwiftUI
import XCTest

@testable import Umbra

/// What streaming a long answer costs the chat (UX plan phase 7): the Markdown parse each flush repeats, and the
/// message box, which must not redraw for every streamed chunk. Bounds are generous on purpose, since these run in
/// Debug: they catch a parse that turns quadratic or a view that starts following the transcript, not a few percent.
@MainActor
final class IDEAgentStreamingCostTests: XCTestCase {
    /// About `kilobytes` KB of an answer in the shape the chat sees: prose, lists, fenced code and wide tables.
    private func answer(kilobytes: Int) -> String {
        let table = "| Option | Mode | Path | Owner | Cents | Drift |\n|---|:-:|---|---|--:|--:|\n"
            + (1...6).map { index in
                "| \(index) | HALF_UP | src/main/java/com/example/billing/File\(index).java | "
                    + "`billing` | \(index * 130) | 0.\(index) |"
            }.joined(separator: "\n")
        let code = "```swift\nfunc sum(_ lines: [Line]) -> Decimal {\n    lines.reduce(0) { $0 + $1.amount }\n}\n```"
        let prose = "The drift comes from rounding each line before summing. **Summing first** and rounding once fixes it, "
            + "see [Plan](docs/PLAN.md#L12) for the details of the change.\n\n- first point about the rounding mode\n"
            + "- second point with `inline code`"
        var text = ""
        var index = 0
        while text.utf8.count < kilobytes * 1_024 {
            text += [prose, table, code][index % 3] + "\n\n"
            index += 1
        }
        return text
    }

    private func seconds(_ block: () -> Void) -> Double {
        let start = ContinuousClock.now
        block()
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    func testParsingGrowsAboutLinearlyWithTheMessage() {
        let small = answer(kilobytes: 10)
        let large = answer(kilobytes: 50)
        // Warm up, then take the best of a few runs so a scheduler hiccup does not decide.
        _ = IDEAgentStreamingMarkdown.parse(small)
        let smallTime = (0..<5).map { _ in seconds { _ = IDEAgentStreamingMarkdown.parse(small) } }.min() ?? 0
        let largeTime = (0..<5).map { _ in seconds { _ = IDEAgentStreamingMarkdown.parse(large) } }.min() ?? 0
        print("STREAMCOST parse 10 KB \(Int(smallTime * 1_000)) ms, 50 KB \(Int(largeTime * 1_000)) ms")
        XCTAssertLessThan(largeTime, 0.5, "one flush of a 50 KB answer must stay well under half a second even in Debug")
        // Five times the text may cost about five times, with room for noise; quadratic would be twenty-five.
        XCTAssertLessThan(largeTime, max(smallTime, 0.001) * 14)
    }

    func testReplayingAFiftyKilobyteStreamStaysBounded() {
        let text = answer(kilobytes: 50)
        // The chat coalesces about every 50 ms, so a 50 KB answer arrives as a few hundred flushes.
        let steps = 200
        let step = max(1, text.count / steps)
        var total = 0.0
        var worst = 0.0
        var cursor = text.startIndex
        for _ in 0..<steps {
            cursor = text.index(cursor, offsetBy: step, limitedBy: text.endIndex) ?? text.endIndex
            let prefix = String(text[..<cursor])
            let time = seconds { _ = IDEAgentStreamingMarkdown.parse(prefix) }
            total += time
            worst = max(worst, time)
        }
        print("STREAMCOST replay \(steps) flushes: total \(Int(total * 1_000)) ms, worst \(Int(worst * 1_000)) ms")
        XCTAssertLessThan(worst, 0.5)
        // Spent across a stream that lasts tens of seconds; Debug still has to finish well inside one.
        XCTAssertLessThan(total, 30)
    }

    /// Streamed text grows the newest entry on every flush. Only the transcript pane reads it, so the message box
    /// and the panel around the pane (header, tabs, checklist, Changes line, find bar) are left alone.
    func testTheMessageBoxAndPanelDoNotRedrawForEveryStreamedChunk() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let workspace = IDEWorkspace()
        workspace.bootstrap()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stream-cost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.openProjectFolder(root)
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Explain the rounding."))
        chat.setRunningForTesting(true)

        let host = NSHostingView(rootView: IDEAgentPanel(agent: workspace.agent).environment(workspace).frame(width: 400, height: 700))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))

        let before = IDEBodyDiagnostics.count("IDEAgentComposerView")
        let panelBefore = IDEBodyDiagnostics.count("IDEAgentPanel")
        let paneBefore = IDEBodyDiagnostics.count("IDEAgentTranscriptPane")
        let counts = await streamChunks(answer(kilobytes: 20), to: chat, composerBefore: before, panelBefore: panelBefore, paneBefore: paneBefore)
        let during = counts.composer
        let panelDuring = counts.panel
        let paneDuring = counts.pane
        let pieces = counts.pieces
        print("STREAMCOST panel body evaluations: \(panelDuring), transcript pane: \(paneDuring)")
        print("STREAMCOST composer body evaluations during \(pieces) chunks: \(during)")
        XCTAssertLessThanOrEqual(during, 6, "the message box must not follow the streamed text")
        XCTAssertLessThanOrEqual(panelDuring, 6, "the panel must not follow the streamed text; only the transcript pane does")
        XCTAssertGreaterThan(paneDuring, 0, "the transcript must still follow the streamed text")

        // Staying still while text streams must not make it deaf: a run that ends in a failure redraws it.
        let beforeFailure = IDEBodyDiagnostics.count("IDEAgentComposerView")
        chat.setRunningForTesting(false)
        var failure = IDEAgentEntry(kind: .error, text: "The provider could not be reached.")
        failure.canRetry = true
        chat.appendEntryForTesting(failure)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(IDEBodyDiagnostics.count("IDEAgentComposerView"), beforeFailure, "the message box must still follow the run's state")
        XCTAssertEqual(chat.runPresentation(isPendingCardVisible: true).kind, .failed(failure.id))
        window.contentView = nil
        workspace.teardown()
    }

    /// Only the block being written changes, so the blocks above it are not drawn again: each looks up the files
    /// its prose names on disk and builds its attributed text.
    func testSettledMarkdownBlocksAreNotDrawnAgainWhileTheLastOneGrows() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let workspace = IDEWorkspace()
        let message = StreamedMessage()
        message.text = (0..<30).map { "Paragraph \($0) names src/File\($0).swift.\n\n" }.joined() + "The last one"
        let host = NSHostingView(rootView: StreamedMessageView(message: message).environment(workspace).frame(width: 400))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 2_000)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(200))

        let before = IDEBodyDiagnostics.count("IDEAgentMarkdownBlockView")
        XCTAssertGreaterThanOrEqual(before, 31, "every block is drawn once")
        for index in 0..<20 {
            message.text += " and word \(index)"
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
        let during = IDEBodyDiagnostics.count("IDEAgentMarkdownBlockView") - before
        print("STREAMCOST Markdown blocks drawn during 20 flushes of a 31-block message: \(during)")
        XCTAssertGreaterThan(during, 0, "the last block must follow the text")
        XCTAssertLessThanOrEqual(during, 40, "31 blocks were drawn again for each flush")

        // A finished message is drawn once more in full: a file it names may have been written meanwhile.
        message.isStreaming = false
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThanOrEqual(IDEBodyDiagnostics.count("IDEAgentMarkdownBlockView") - before - during, 31)
        window.contentView = nil
        workspace.teardown()
    }

    /// The Changes tab, the inspector's badges and the chat tabs sit beside a streaming answer; what they read
    /// of the chat must not change with it, and must still change with the files.
    func testWhatTheViewsBesideTheTranscriptReadDoesNotFollowTheText() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        let chat = workspace.agent.selected
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Explain the rounding."))
        chat.handle(.textDelta("One.\nTwo.\nThree.\nFour."))
        await waitFor("the first text to reach the transcript") { chat.entries.last?.kind == .assistant }
        XCTAssertEqual(chat.transcriptChanges.replyExcerpt, "One. Two. Three.")

        final class Flag: @unchecked Sendable { var changes = 0 }
        let flag = Flag()
        func track() {
            withObservationTracking {
                _ = chat.transcriptChanges
                _ = (chat.isEmpty, chat.title, chat.entryCount, chat.lastEntryID)
                _ = IDEAgentTabPreview.text(for: chat, saved: nil)
            } onChange: { flag.changes += 1 }
        }
        track()
        let length = chat.entries.last?.text.count ?? 0
        for _ in 0..<5 {
            chat.handle(.textDelta(" More text."))
            try? await Task.sleep(for: .milliseconds(80))
        }
        await waitFor("the rest of the text to reach the transcript") {
            chat.entries.last?.text.hasSuffix(String(repeating: " More text.", count: 5)) == true
        }
        XCTAssertGreaterThan(chat.entries.last?.text.count ?? 0, length, "the text did stream")
        XCTAssertEqual(flag.changes, 0)

        var card = IDEAgentEntry(kind: .changes, text: "")
        card.fileChanges = [IDEAgentFileChange(path: "A.swift", original: nil)]
        chat.appendEntryForTesting(card)
        XCTAssertEqual(flag.changes, 1)
        XCTAssertEqual(IDEAIChangedFiles.summarize(chat.transcriptChanges.cards).map(\.path), ["A.swift"])
    }

    /// Streamed text reaches the transcript in a flush that is only scheduled when it arrives, and a busy machine
    /// can run it later than any fixed pause.
    private func waitFor(_ message: String, timeout: Double = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out waiting for \(message)")
    }

    private func streamChunks(
        _ text: String, to chat: IDEAgentConversation, composerBefore: Int, panelBefore: Int, paneBefore: Int
    ) async -> StreamCounts {
        let pieces = stride(from: 0, to: text.count, by: 200).map { offset -> String in
            let start = text.index(text.startIndex, offsetBy: offset)
            let end = text.index(start, offsetBy: 200, limitedBy: text.endIndex) ?? text.endIndex
            return String(text[start..<end])
        }
        for (index, piece) in pieces.enumerated() {
            chat.handle(.textDelta(piece))
            // A pause every few chunks lets the coalesced flush run, as it does while a model streams.
            if index % 4 == 3 { try? await Task.sleep(for: .milliseconds(60)) }
        }
        try? await Task.sleep(for: .milliseconds(200))
        return StreamCounts(
            composer: IDEBodyDiagnostics.count("IDEAgentComposerView") - composerBefore,
            panel: IDEBodyDiagnostics.count("IDEAgentPanel") - panelBefore,
            pane: IDEBodyDiagnostics.count("IDEAgentTranscriptPane") - paneBefore,
            pieces: pieces.count)
    }
}

@MainActor @Observable
private final class StreamedMessage {
    var text = ""
    var isStreaming = true
}

private struct StreamedMessageView: View {
    let message: StreamedMessage
    var body: some View { IDEAgentMarkdownView(text: message.text, isStreaming: message.isStreaming) }
}

private struct StreamCounts {
    let composer: Int
    let panel: Int
    let pane: Int
    let pieces: Int
}
