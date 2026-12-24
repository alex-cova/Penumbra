import XCTest
@testable import Penumbra

/// Select Previous Occurrence mirrors Select Next Occurrence (Zed, VS Code, Sublime): it adds the closest
/// matching text before the earliest selected occurrence, and the added one becomes the primary selection.
@MainActor
final class OccurrenceScenarioTests: XCTestCase {
    func testWithACaretItSelectsTheWordFirst() {
        assertScenario("foo bar fo|o", "foo bar «foo»") { $0.selectPreviousOccurrence() }
    }

    func testAddsTheClosestOccurrenceBeforeTheSelection() {
        assertScenario("foo bar foo bar «foo»", "foo bar «foo» bar «foo»") { $0.selectPreviousOccurrence() }
    }

    func testKeepsGoingBackwardFromTheEarliestSelection() {
        assertScenario("foo foo foo «foo»", "foo «foo» «foo» «foo»") { textView in
            textView.selectPreviousOccurrence()
            textView.selectPreviousOccurrence()
        }
    }

    func testContinuesAroundTheEndOfTheDocumentUntilEveryMatchIsSelected() {
        assertScenario("«foo» bar foo", "«foo» bar «foo»") { $0.selectPreviousOccurrence() }
        assertScenario("foo «foo» foo", "«foo» «foo» «foo»") { textView in
            for _ in 0 ..< 5 { textView.selectNextOccurrence() }
        }
    }

    func testTheAddedOccurrenceIsPrimaryAndSkipReplacesIt() {
        let textView = makeFocusedTextView(text: "foo foo foo foo")
        textView.selectedRange = NSRange(location: 4, length: 3)
        textView.selectNextOccurrence()
        XCTAssertEqual(textView.selectedRange, NSRange(location: 8, length: 3))
        textView.skipCurrentOccurrence()
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 4, length: 3), NSRange(location: 12, length: 3)])
        textView.skipCurrentOccurrence()
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 0, length: 3), NSRange(location: 4, length: 3)], "around the end")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 3))
    }

    /// Select, skip one, replace the rest, undo, redo.
    func testARenameWithOneMatchLeftOut() {
        let textView = makeFocusedTextView(text: "foo foo foo foo")
        textView.selectedRange = NSRange(location: 0, length: 3)
        textView.selectNextOccurrence()
        textView.skipCurrentOccurrence()
        textView.selectNextOccurrence()
        let selected = textView.selectedRanges
        textView.insertText("longer")
        XCTAssertEqual(textView.text, "longer foo longer longer")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "foo foo foo foo")
        XCTAssertEqual(textView.selectedRanges, selected)
        textView.undoManager?.redo()
        XCTAssertEqual(textView.text, "longer foo longer longer")
    }

    func testMatchesAreExactNotPartOfALongerWord() {
        // Plain text search like Select Next Occurrence: "foo" inside "foobar" is a match too.
        assertScenario("foobar foo «foo»", "foobar «foo» «foo»") { $0.selectPreviousOccurrence() }
    }

    func testPreviousMatchWidensItsWindowOverALargePieceTreeBuffer() throws {
        var text = String(repeating: "x", count: 300_000)
        text.replaceSubrange(text.index(text.startIndex, offsetBy: 10) ..< text.index(text.startIndex, offsetBy: 16), with: "needle")
        text.replaceSubrange(text.index(text.startIndex, offsetBy: 200_000) ..< text.index(text.startIndex, offsetBy: 200_006), with: "needle")
        let stringView = StringView(string: text)
        let source: any FindTextSource = stringView.contentSnapshot().map { $0 as any FindTextSource } ?? StringFindTextSource(text)
        XCTAssertEqual(SelectNextOccurrence.previousMatch(for: "needle", length: 6, in: source, before: 250_000),
                       NSRange(location: 200_000, length: 6))
        XCTAssertEqual(SelectNextOccurrence.previousMatch(for: "needle", length: 6, in: source, before: 100_000),
                       NSRange(location: 10, length: 6), "a match far behind the caret is still found")
        XCTAssertNil(SelectNextOccurrence.previousMatch(for: "needle", length: 6, in: source, before: 10))
        // A match that ends after `before` does not count.
        XCTAssertEqual(SelectNextOccurrence.previousMatch(for: "needle", length: 6, in: source, before: 200_003),
                       NSRange(location: 10, length: 6))
    }

    func testStartingFromACaretOnlyWholeWordsMatch() {
        assertScenario("i|d width id my_id id", "«id» width «id» my_id «id»") { textView in
            for _ in 0 ..< 5 { textView.selectNextOccurrence() }
        }
        assertScenario("i|d width id my_id id", "«id» width «id» my_id «id»") { $0.selectAllOccurrences() }
        assertScenario("i|d width id", "«id» width «id»") { textView in
            textView.selectNextOccurrence()
            textView.selectAllOccurrences()
        }
        assertScenario("«id» width id", "«id» w«id»th «id»") { $0.selectAllOccurrences() }
    }
}
