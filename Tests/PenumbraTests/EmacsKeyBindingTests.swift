@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// The Cocoa text bindings every NSTextView answers (⌃A ⌃E ⌃K ⌃Y ⌃F ⌃B ⌃T), at one caret and
/// at several.
@MainActor
final class EmacsKeyBindingTests: XCTestCase {
    private let line = "hello world\nsecond line"

    override func setUp() async throws {
        TextInputView.killBuffer = []
    }

    private func makeTextView(_ text: String) -> (TextView, TextInputView) {
        let textView = makeFocusedTextView(text: text)
        return (textView, textView.minimapViewForTesting.lineDataSource!)
    }

    private func pressControl(_ letter: String, keyCode: UInt16, in textView: TextView) {
        let control = String(UnicodeScalar(letter.unicodeScalars.first!.value - 0x60)!)
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
            windowNumber: textView.window?.windowNumber ?? 0, context: nil,
            characters: control, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: keyCode
        )!
        textView.window?.sendEvent(event)
    }

    func testControlKeysGoThroughTheStandardKeyBindings() {
        let cases: [(letter: String, keyCode: UInt16, text: String, caret: Int, expectedText: String, expectedCaret: Int)] = [
            ("a", 0x00, line, 5, line, 0),
            ("e", 0x0E, line, 5, line, 11),
            ("k", 0x28, line, 5, "hello\nsecond line", 5),
            ("f", 0x03, line, 5, line, 6),
            ("b", 0x0B, line, 5, line, 4),
            ("t", 0x11, "ab", 1, "ba", 2),
        ]
        for testCase in cases {
            let (textView, _) = makeTextView(testCase.text)
            textView.selectedRange = NSRange(location: testCase.caret, length: 0)
            pressControl(testCase.letter, keyCode: testCase.keyCode, in: textView)
            XCTAssertEqual(textView.text, testCase.expectedText, "⌃\(testCase.letter.uppercased())")
            XCTAssertEqual(textView.selectedRange, NSRange(location: testCase.expectedCaret, length: 0), "⌃\(testCase.letter.uppercased())")
            textView.window?.orderOut(nil)
        }
    }

    func testControlAGoesToColumnZeroPastTheIndentation() {
        let (textView, textInputView) = makeTextView("    indented")
        textView.selectedRange = NSRange(location: 8, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.moveToBeginningOfParagraph(_:)))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 0))
        textInputView.doCommand(by: #selector(NSResponder.moveToEndOfParagraphAndModifySelection(_:)))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 12))
    }

    func testKillsInARowYankBackTogether() {
        let (textView, textInputView) = makeTextView("one\ntwo")
        textView.selectedRange = NSRange(location: 0, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        XCTAssertEqual(textView.text, "\ntwo")
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        XCTAssertEqual(textView.text, "two")
        XCTAssertEqual(TextInputView.killBuffer, ["one\n"])

        textView.selectedRange = NSRange(location: 3, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.yank(_:)))
        XCTAssertEqual(textView.text, "twoone\n")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 7, length: 0))
    }

    func testAKillAfterMovingStartsAFreshBuffer() {
        let (textView, textInputView) = makeTextView("one\ntwo")
        textView.selectedRange = NSRange(location: 0, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        textView.selectedRange = NSRange(location: 2, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        XCTAssertEqual(textView.text, "\nt")
        XCTAssertEqual(TextInputView.killBuffer, ["wo"])
    }

    func testKillAndYankAtEveryCaret() {
        let (textView, textInputView) = makeTextView("ab\ncd\nef")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 4, length: 0)]
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        XCTAssertEqual(textView.text, "a\nc\nef")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)])
        XCTAssertEqual(TextInputView.killBuffer, ["b", "d"])

        textInputView.doCommand(by: #selector(NSResponder.yank(_:)))
        XCTAssertEqual(textView.text, "ab\ncd\nef")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 5, length: 0)])

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a\nc\nef")
    }

    func testTwoCaretsOnOneLineKillOnce() {
        let (textView, textInputView) = makeTextView("abcdef\nx")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 4, length: 0)]
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        XCTAssertEqual(textView.text, "a\nx")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 0)])
    }

    func testTransposeKeepsGraphemeClustersWhole() {
        let thumbs = "\u{1F44D}\u{1F3FD}"
        let (textView, textInputView) = makeTextView("a\(thumbs)\nxy")
        textView.selectedRange = NSRange(location: 1 + (thumbs as NSString).length, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertEqual(textView.text, "\(thumbs)a\nxy")

        textView.selectedRange = NSRange(location: (textView.text as NSString).length - 2, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertEqual(textView.text, "\(thumbs)a\nxy", "nothing to swap at the start of a line")
    }

    func testTransposeAtEveryCaret() {
        let (textView, textInputView) = makeTextView("abc\nxyz")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 7, length: 0)]
        textInputView.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertEqual(textView.text, "bac\nxzy")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 7, length: 0)])
    }

    func testTransposeLeavesASelectionBesideACaretAlone() {
        let (textView, textInputView) = makeTextView("ab cde fg")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 3), NSRange(location: 8, length: 0)]
        textInputView.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertEqual(textView.text, "ba cde gf")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 3, length: 3), NSRange(location: 9, length: 0)])
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "ab cde fg")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 0), NSRange(location: 3, length: 3), NSRange(location: 8, length: 0)])
    }

    func testReadOnlyEditorIgnoresKillAndTranspose() {
        let (textView, textInputView) = makeTextView("abc")
        textView.isEditable = false
        textView.selectedRange = NSRange(location: 1, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.deleteToEndOfParagraph(_:)))
        textInputView.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertEqual(textView.text, "abc")
    }
}
