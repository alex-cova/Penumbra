import AppKit
import XCTest
@testable import Penumbra

/// The editor as assistive apps see it (audit:
/// `docs/audit/core-editor/evidence/editor-accessibility-fixture.swift`: `AXUnknown`, no value, no
/// children). These read the AppKit accessibility protocol of the views; a VoiceOver session and
/// the full app's tree are verified separately.
@MainActor
final class EditorAccessibilityTests: XCTestCase {
    private var window: NSWindow!

    override func tearDown() {
        window?.close()
        window = nil
    }

    private func makeTextView(_ text: String) -> TextView {
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = TextView(frame: window.contentView!.bounds)
        view.text = text
        window.contentView = view
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.focusTextInput())
        return view
    }

    private func input(of view: TextView) -> TextInputView { view.accessibilityTextArea }

    func testTheEditorIsAScrollAreaHoldingATextAreaWithTheText() throws {
        let view = makeTextView("alpha beta")
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .scrollArea)
        let children = try XCTUnwrap(view.accessibilityChildren())
        XCTAssertTrue(children.contains { ($0 as AnyObject) === input(of: view) })
        let text = input(of: view)
        XCTAssertTrue(text.isAccessibilityElement())
        XCTAssertEqual(text.accessibilityRole(), .textArea)
        XCTAssertEqual(text.accessibilityValue() as? String, "alpha beta")
        XCTAssertEqual(text.accessibilityNumberOfCharacters(), 10)
        XCTAssertEqual(text.accessibilityLabel(), "Editor")
        view.accessibilityEditorLabel = "main.swift"
        XCTAssertEqual(text.accessibilityLabel(), "main.swift")
        XCTAssertTrue(text.isAccessibilityFocused())
    }

    func testSelectionCanBeReadAndSetLikeAnNSTextView() {
        let view = makeTextView("alpha beta")
        let text = input(of: view)
        view.selectedRange = NSRange(location: 6, length: 4)
        XCTAssertEqual(text.accessibilitySelectedTextRange(), NSRange(location: 6, length: 4))
        XCTAssertEqual(text.accessibilitySelectedText(), "beta")

        text.setAccessibilitySelectedTextRange(NSRange(location: 0, length: 5))
        XCTAssertEqual(view.selectedRange, NSRange(location: 0, length: 5))
        text.setAccessibilitySelectedTextRange(NSRange(location: 8, length: 100))
        XCTAssertEqual(view.selectedRange, NSRange(location: 8, length: 2), "clamped to the text")

        text.setAccessibilitySelectedTextRanges([NSValue(range: NSRange(location: 0, length: 0)), NSValue(range: NSRange(location: 6, length: 0))])
        XCTAssertEqual(view.selectedRanges, [NSRange(location: 0, length: 0), NSRange(location: 6, length: 0)])
        XCTAssertEqual(text.accessibilitySelectedTextRanges()?.map(\.rangeValue), view.selectedRanges)
    }

    func testLinesRangesAndStringsUseUTF16Offsets() {
        let view = makeTextView("one\n👩🏽‍💻 two\r\nthree")
        let text = input(of: view)
        XCTAssertEqual(text.accessibilityLine(for: 0), 0)
        XCTAssertEqual(text.accessibilityLine(for: 5), 1)
        XCTAssertEqual(text.accessibilityRange(forLine: 1), NSRange(location: 4, length: 13))
        XCTAssertEqual(text.accessibilityString(for: NSRange(location: 4, length: 7)), "👩🏽‍💻")
        XCTAssertEqual(text.accessibilityRange(for: 5), NSRange(location: 4, length: 7), "a composed character is one unit")
        XCTAssertEqual(text.accessibilityRange(forLine: 9).location, NSNotFound)
        view.selectedRange = NSRange(location: 17, length: 0)
        XCTAssertEqual(text.accessibilityInsertionPointLineNumber(), 2)
    }

    func testEditingThroughAccessibilityIsUndoable() {
        let view = makeTextView("alpha beta")
        let text = input(of: view)
        view.selectedRange = NSRange(location: 0, length: 5)
        text.setAccessibilitySelectedText("gamma")
        XCTAssertEqual(view.text, "gamma beta")
        text.setAccessibilityValue("replaced")
        XCTAssertEqual(view.text, "replaced")
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "gamma beta")
    }

    func testAReadOnlyEditorRefusesAccessibilityEdits() {
        let view = makeTextView("alpha")
        view.isEditable = false
        let text = input(of: view)
        XCTAssertFalse(text.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityValue(_:))))
        XCTAssertFalse(text.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilitySelectedText(_:))))
        text.setAccessibilityValue("changed")
        view.selectedRange = NSRange(location: 0, length: 5)
        text.setAccessibilitySelectedText("changed")
        XCTAssertEqual(view.text, "alpha")
        XCTAssertEqual(text.accessibilitySelectedText(), "alpha")
    }

    func testFramesAndPointsRoundTripThroughScreenCoordinates() {
        let view = makeTextView("alpha beta")
        let text = input(of: view)
        let frame = text.accessibilityFrame(for: NSRange(location: 6, length: 1))
        XCTAssertGreaterThan(frame.height, 0)
        let hit = text.accessibilityRange(for: NSPoint(x: frame.midX, y: frame.midY))
        XCTAssertEqual(hit.location, 6)
    }

    func testEditsAndSelectionMovesPostNotifications() {
        let view = makeTextView("alpha")
        let text = input(of: view)
        let values = text.accessibilityValueChangedPosts
        view.insertText("!")
        XCTAssertEqual(text.accessibilityValueChangedPosts, values + 1)
        let selections = text.accessibilitySelectionChangedPosts
        view.selectedRange = NSRange(location: 0, length: 0)
        let deadline = Date().addingTimeInterval(1)
        while text.accessibilitySelectionChangedPosts == selections, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThan(text.accessibilitySelectionChangedPosts, selections)
    }
}
