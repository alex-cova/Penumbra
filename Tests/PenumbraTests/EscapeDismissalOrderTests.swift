@preconcurrency import AppKit
import EditorIntelligence
import XCTest
@testable import Penumbra

/// What Escape closes first when several things are open at once.
///
/// The order is split over two owners: the intelligence controller's key interceptor takes the
/// popups and suggestions (completion, inline suggestion, edit prediction, inline assist, code
/// actions, hints, search, hover), and only an Escape it leaves alone reaches the text view, which
/// ends a column selection, then extra carets, then a snippet session, and finally offers it to the
/// host. Each press closes one layer and nothing else: carets and the snippet session survive a
/// press that closed a popup.
@MainActor
final class EscapeDismissalOrderTests: XCTestCase {
    private struct MemberProvider: CompletionProvider {
        let name = "Members"
        func provide(context: CompletionContext) async -> [CompletionItem] {
            guard context.isMemberAccess else { return [] }
            return ["bar", "baz"].map {
                CompletionItem(label: $0, insertText: $0, kind: .function, range: context.range, source: "Members")
            }
        }
    }

    private struct GhostModel: InlineCompletionModel {
        func complete(_ request: InlineCompletionRequest) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield("get(0);")
                continuation.finish()
            }
        }
    }

    private func makeEditor(
        text: String = "",
        completion: Bool = false,
        inline: Bool = false
    ) async throws -> (TextView, EditorIntelligenceController) {
        let textView = makeFocusedTextView(text: text)
        let controller = EditorIntelligenceController(
            textView: textView,
            completionEngine: CompletionEngine(providers: completion ? [MemberProvider()] : [], debounceInterval: 0),
            hoverEngine: HoverEngine(providers: []),
            diagnosticEngine: DiagnosticEngine(providers: []),
            services: inline
                ? EditorIntelligenceServices(inlineCompletionEngine: InlineCompletionEngine(model: GhostModel(), debounceInterval: 0))
                : EditorIntelligenceServices()
        )
        if inline {
            var settings = InlineCompletionSettings()
            settings.isEnabled = true
            settings.otherLanguagesEnabled = true
            controller.inlineCompletionSettings = settings
        }
        // The default adapter captures its first snapshot asynchronously.
        try await Task.sleep(nanoseconds: 50_000_000)
        return (textView, controller)
    }

    private func pressEscape(in textView: TextView) {
        send(keyEvent(keyCode: TestKeyCode.escape), to: textView)
    }

    private func startSnippet(in textView: TextView) {
        let expansion = SnippetEngine().expand(body: "x${1:a}$0", context: SnippetExpansionContext())
        textView.insertSnippet(expansion, replacing: NSRange(location: 0, length: 0))
        XCTAssertTrue(textView.hasActiveSnippetSession)
    }

    // MARK: - Completion popup over a snippet session

    func testEscapeClosesThePopupFirstThenTheSnippetThenOffersItToTheHost() async throws {
        let (textView, controller) = try await makeEditor(completion: true)
        var offered = 0
        textView.onUnhandledEscape = { offered += 1; return true }
        startSnippet(in: textView)

        textView.insertText(".")
        await waitForCondition("the completion popup") { controller.isShowingCompletion }
        XCTAssertTrue(textView.hasActiveSnippetSession, "typing into a placeholder keeps the session")
        let typed = textView.text

        pressEscape(in: textView)
        XCTAssertFalse(controller.isShowingCompletion, "the first Escape closes the popup")
        XCTAssertTrue(textView.hasActiveSnippetSession, "and leaves the snippet session")
        XCTAssertEqual(offered, 0)
        XCTAssertEqual(textView.text, typed, "Escape never edits the text")

        pressEscape(in: textView)
        XCTAssertFalse(textView.hasActiveSnippetSession, "the second Escape ends the snippet")
        XCTAssertEqual(offered, 0)

        pressEscape(in: textView)
        XCTAssertEqual(offered, 1, "with nothing left to close the host is offered the third")
        XCTAssertEqual(textView.text, typed)
    }

    // MARK: - All three at once

    /// The popup, the ghost text and the snippet session are all open: Escape takes them one at a time,
    /// in that order, and only then is the host offered one.
    func testEscapeTakesThePopupThenTheSuggestionThenTheSnippetThenTheHost() async throws {
        let (textView, controller) = try await makeEditor(completion: true, inline: true)
        var offered = 0
        textView.onUnhandledEscape = { offered += 1; return true }
        startSnippet(in: textView)

        textView.insertText(".")
        await waitForCondition("the completion popup") { controller.isShowingCompletion }
        await waitForCondition("the inline suggestion") { controller.hasInlineSuggestion }
        XCTAssertTrue(textView.hasActiveSnippetSession)
        let typed = textView.text

        pressEscape(in: textView)
        XCTAssertFalse(controller.isShowingCompletion, "1: the popup")
        XCTAssertTrue(controller.hasInlineSuggestion)
        XCTAssertTrue(textView.hasActiveSnippetSession)

        pressEscape(in: textView)
        XCTAssertFalse(controller.hasInlineSuggestion, "2: the ghost text")
        XCTAssertNil(textView.inlineCompletion)
        XCTAssertTrue(textView.hasActiveSnippetSession)

        pressEscape(in: textView)
        XCTAssertFalse(textView.hasActiveSnippetSession, "3: the snippet session")
        XCTAssertEqual(offered, 0)

        pressEscape(in: textView)
        XCTAssertEqual(offered, 1, "4: the host")
        XCTAssertEqual(textView.text, typed, "no Escape edited the text or inserted the suggestion")
    }

    // MARK: - Inline suggestion over a snippet session

    func testEscapeDismissesTheInlineSuggestionBeforeTheSnippet() async throws {
        let (textView, controller) = try await makeEditor(inline: true)
        var offered = 0
        textView.onUnhandledEscape = { offered += 1; return true }
        startSnippet(in: textView)

        textView.insertText(".")
        await waitForCondition("the inline suggestion") { controller.hasInlineSuggestion }
        // The built-in action list may open a popup too; this case is about the layers below it.
        controller.dismissCompletion()
        XCTAssertFalse(controller.isShowingCompletion)
        guard controller.hasInlineSuggestion else { throw TestFailure("closing the popup also closed the suggestion") }
        let typed = textView.text

        pressEscape(in: textView)
        XCTAssertFalse(controller.hasInlineSuggestion, "the first Escape dismisses the ghost text")
        XCTAssertNil(textView.inlineCompletion)
        XCTAssertTrue(textView.hasActiveSnippetSession, "the snippet session is still running")
        XCTAssertEqual(textView.text, typed, "dismissing a suggestion inserts none of it")

        pressEscape(in: textView)
        XCTAssertFalse(textView.hasActiveSnippetSession)
        XCTAssertEqual(offered, 0)
    }

    // MARK: - Extra carets under a popup

    func testEscapeClosesThePopupWithoutLosingTheExtraCarets() async throws {
        let (textView, controller) = try await makeEditor(text: "x\nx\nx", completion: true)
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)]
        XCTAssertEqual(textView.selectedRanges.count, 2)

        // A popup is opened for the primary caret; with several carets some hosts decline, so the
        // popup is requested explicitly and the test stops if the editor does not offer one.
        textView.insertText(".")
        await waitForCondition("the completion popup", timeout: 1.5) { controller.isShowingCompletion }
        guard controller.isShowingCompletion else { throw TestFailure("the editor shows no popup with several carets") }
        let carets = textView.selectedRanges.count
        XCTAssertGreaterThan(carets, 1)

        pressEscape(in: textView)
        XCTAssertFalse(controller.isShowingCompletion)
        XCTAssertEqual(textView.selectedRanges.count, carets, "closing the popup keeps every caret")

        pressEscape(in: textView)
        XCTAssertEqual(textView.selectedRanges.count, 1, "the next Escape collapses to the primary caret")
    }
}
