import AppKit
import EditorIntelligence
import XCTest
@testable import Penumbra

/// Tab precedence (audit item D12). Order the editor must follow:
/// completion popup, active snippet placeholder, inline ghost text, indent / literal tab.
/// The popup case lives in `EditorIntelligenceController.handleKeyDown`; this file covers the
/// ghost against the snippet and Shift-Tab.
@MainActor
final class TabPrecedenceTests: XCTestCase {
    private func makeController(for textView: TextView) -> InlineCompletionController {
        let controller = InlineCompletionController(host: InlineCompletionController.Host(
            textView: { [weak textView] in textView },
            document: { nil },
            popupVisible: { false }
        ))
        controller.settings.acceptKey = .tab
        return controller
    }

    func testTabAcceptsTheGhostWhenNoSnippetIsActive() {
        let textView = makeFocusedTextView(text: "foo")
        textView.selectedRange = NSRange(location: 3, length: 0)
        let controller = makeController(for: textView)
        controller.show(InlineSuggestion(text: "Bar"), at: 3)
        XCTAssertTrue(controller.isVisible)

        XCTAssertTrue(controller.handleKeyDown(keyEvent(keyCode: TestKeyCode.tab, characters: "\t")))
        XCTAssertEqual(textView.text, "fooBar")
    }

    func testAnActiveSnippetKeepsTabAndTheGhostStaysUntouched() {
        let textView = makeFocusedTextView(text: "")
        let expansion = SnippetEngine().expand(body: "${1:one}${2:two}$0", context: SnippetExpansionContext())
        textView.insertSnippet(expansion, replacing: NSRange(location: 0, length: 0))
        XCTAssertTrue(textView.hasActiveSnippetSession)
        let controller = makeController(for: textView)
        controller.show(InlineSuggestion(text: "ghost"), at: textView.selectedRange.location)
        // The ghost only shows at a caret; a placeholder is a selection, so put a caret on the stop.
        textView.selectedRange = NSRange(location: 0, length: 0)
        controller.show(InlineSuggestion(text: "ghost"), at: 0)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(textView.hasActiveSnippetSession)

        XCTAssertFalse(controller.handleKeyDown(keyEvent(keyCode: TestKeyCode.tab, characters: "\t")),
                       "the snippet owns Tab, so the ghost handler must not consume it")
        XCTAssertEqual(textView.text, "onetwo")
    }

    func testShiftTabNeverAcceptsTheGhost() {
        let textView = makeFocusedTextView(text: "foo")
        textView.selectedRange = NSRange(location: 3, length: 0)
        let controller = makeController(for: textView)
        controller.show(InlineSuggestion(text: "Bar"), at: 3)

        XCTAssertFalse(controller.handleKeyDown(keyEvent(keyCode: TestKeyCode.tab, characters: "\u{19}", flags: .shift)))
        XCTAssertEqual(textView.text, "foo")
    }
}
