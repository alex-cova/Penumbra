@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// What typing does that pasting and composing do not, and where one undo step ends and the next begins.
@MainActor
final class TypingAndPasteScenarioTests: XCTestCase {
    private var savedPasteboard: String?
    private let notFound = NSRange(location: NSNotFound, length: 0)

    override func setUp() async throws {
        savedPasteboard = NSPasteboard.general.string(forType: .string)
    }

    override func tearDown() async throws {
        NSPasteboard.general.clearContents()
        if let savedPasteboard {
            NSPasteboard.general.setString(savedPasteboard, forType: .string)
        }
    }

    private func paste(_ text: String) -> (TextView) -> Void {
        { textView in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self.client(of: textView).paste(nil)
        }
    }

    private func client(of textView: TextView) -> TextInputView { textView.minimapViewForTesting.lineDataSource! }

    private func withPairs(_ textView: TextView) {
        textView.characterPairs = [
            BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket),
            BasicCharacterPair(leading: "\"", trailing: "\"", kind: .quote)
        ]
    }

    private func undo(_ textView: TextView) { textView.undoManager?.undo() }

    private func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], in textView: TextView) {
        send(keyEvent(keyCode: keyCode, flags: flags), to: textView)
    }

    // MARK: - Only typing completes pairs

    func testPastingABracketInsertsJustThatBracket() {
        assertScenario("a|", "a(|", configure: withPairs) { self.paste("(")($0) }
        assertScenario("a|)", "a)|)", configure: withPairs) { self.paste(")")($0) }
        assertScenario("«abc»", "(|", configure: withPairs) { self.paste("(")($0) }
        assertScenario("a|\nb|", "a(|\nb(|", configure: withPairs) { self.paste("(")($0) }
    }

    func testTypingABracketStillCompletesSkipsAndSurrounds() {
        assertScenario("a|", "a(|)", configure: withPairs) { $0.insertText("(") }
        assertScenario("a(|)", "a()|", configure: withPairs) { $0.insertText(")") }
        assertScenario("«abc»", "(«abc»)", configure: withPairs) { $0.insertText("(") }
    }

    func testADeadKeyQuoteIsInsertedOnce() {
        assertScenario("a |", "a \"|", configure: withPairs) { textView in
            let client = self.client(of: textView)
            client.setMarkedText("\"", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.notFound)
            client.insertText("\"", replacementRange: self.notFound)
        }
        assertScenario("a |", "a ä|", configure: withPairs) { textView in
            let client = self.client(of: textView)
            client.setMarkedText("\"", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.notFound)
            client.insertText("ä", replacementRange: self.notFound)
        }
    }

    func testAnAccentFromThePressAndHoldMenuReplacesTheLetterAtEveryCaret() {
        assertScenario("cafe|\nole|", "café|\nolé|", checkUndo: false) { textView in
            self.client(of: textView).insertText("é", replacementRange: NSRange(location: 3, length: 1))
        }
    }

    // MARK: - Pasting lines at several carets

    func testPastesOneLinePerCaretWhateverTheClipboardsLineEndings() {
        let crlf: (TextView) -> Void = { $0.lineEndings = .crlf }
        assertScenario("a|\r\nb|", "a1|\r\nb2|", configure: crlf) { self.paste("1\n2")($0) }
        assertScenario("a|\nb|", "a1|\nb2|") { self.paste("1\r\n2")($0) }
        assertScenario("a|\nb|", "a1|\nb2|") { self.paste("1\n2\n")($0) }
    }

    // MARK: - Undo steps

    func testAPasteBetweenTypingIsItsOwnStep() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("ab")
        paste("XY")(textView)
        textView.insertText("cd")
        XCTAssertEqual(textView.text, "abXYcd")
        undo(textView)
        XCTAssertEqual(textView.text, "abXY")
        undo(textView)
        XCTAssertEqual(textView.text, "ab")
        undo(textView)
        XCTAssertEqual(textView.text, "")
    }

    func testTypingAtSeveralCaretsUndoesAsOneStep() {
        assertScenario("a|\nb|", "ax|\nbx|") { textView in
            textView.insertText("x")
            textView.insertText("y")
            textView.deleteBackward()
        }
        assertScenario("«a»\n«b»", "x(yz|)\nx(yz|)", configure: withPairs) { textView in
            for character in ["x", "(", "y", "z"] { textView.insertText(character) }
        }
    }

    func testMovingTheCaretsEndsTheStep() {
        let textView = makeFocusedTextView(text: "aa\nbb")
        textView.selectedRanges = [NSRange(location: 2, length: 0), NSRange(location: 5, length: 0)]
        textView.insertText("x")
        press(TestKeyCode.leftArrow, in: textView)
        textView.insertText("y")
        XCTAssertEqual(textView.text, "aayx\nbbyx")
        undo(textView)
        XCTAssertEqual(textView.text, "aax\nbbx")
        undo(textView)
        XCTAssertEqual(textView.text, "aa\nbb")
    }

    func testTypingAtOneCaretAfterSeveralIsAnotherStep() {
        let textView = makeFocusedTextView(text: "a\nb")
        textView.insertText("1")
        textView.selectedRanges = [NSRange(location: 2, length: 0), NSRange(location: 4, length: 0)]
        textView.insertText("x")
        textView.collapseMultiSelectionToPrimary()
        textView.insertText("y")
        XCTAssertEqual(textView.text, "1axy\nbx")
        undo(textView)
        XCTAssertEqual(textView.text, "1ax\nbx")
        undo(textView)
        XCTAssertEqual(textView.text, "1a\nb")
        XCTAssertEqual(textView.selectedRanges.count, 2)
        undo(textView)
        XCTAssertEqual(textView.text, "a\nb")
        for _ in 0 ..< 3 { textView.undoManager?.redo() }
        XCTAssertEqual(textView.text, "1axy\nbx")
    }

    // MARK: - Replace All

    func testUndoingReplaceAllPutsTheSelectionBack() {
        let textView = makeFocusedTextView(text: "foo a foo\nfoo")
        let selections = [NSRange(location: 6, length: 3), NSRange(location: 12, length: 1)]
        textView.selectedRanges = selections
        textView.replaceText(in: BatchReplaceSet(replacements: [
            .init(range: NSRange(location: 0, length: 3), text: ""),
            .init(range: NSRange(location: 6, length: 3), text: ""),
            .init(range: NSRange(location: 10, length: 3), text: "")
        ]))
        undo(textView)
        XCTAssertEqual(textView.text, "foo a foo\nfoo")
        XCTAssertEqual(textView.selectedRanges, selections)
    }

    func testCaretUndoAfterTheTextIsReplacedDoesNothing() {
        let textView = makeFocusedTextView(text: "abc abc abc")
        textView.selectedRanges = [NSRange(location: 8, length: 3)]
        textView.selectNextOccurrence()
        textView.text = "a"
        textView.undoLastCaretChange()
        XCTAssertTrue(textView.selectedRanges.allSatisfy { $0.upperBound <= 1 }, "\(textView.selectedRanges)")
    }
}
