@preconcurrency import AppKit
import EditorIntelligence
@testable import Penumbra
import XCTest

/// Commands that work on whole lines: what they do to the selection, to collapsed folds and to undo.
@MainActor
final class LineEditScenarioTests: XCTestCase {
    private func spaces(_ textView: TextView) { textView.indentStrategy = .space(length: 4) }

    private func inputView(of textView: TextView) -> TextInputView { textView.minimapViewForTesting.lineDataSource! }

    private func collapse(_ rows: ClosedRange<Int>, in textView: TextView) {
        let model = inputView(of: textView).foldingModel
        model.isEnabled = true
        let range = FoldingDescriptorConversion.textRange(for: rows, in: inputView(of: textView).lineManager)!
        model.reconcile(descriptors: [FoldingDescriptor(range: range, placeholder: "…", collapsedByDefault: true)])
        XCTAssertNotNil(model.collapsedFold(withHeaderLineID: inputView(of: textView).lineManager.lineID(atRow: rows.lowerBound)))
    }

    private func collapsing(_ rows: ClosedRange<Int>) -> (TextView) -> Void {
        { self.collapse(rows, in: $0) }
    }

    // MARK: - Indent and outdent

    func testOutdentKeepsTheSelectionOnItsText() {
        assertScenario("  « a\n    b»\nc", "«a\nb»\nc", configure: spaces) { $0.shiftLeft() }
        assertScenario("    a«b\n  » c", "a«b\n»c", configure: spaces) { $0.shiftLeft() }
        assertScenario("  |  a", "|a", configure: spaces) { $0.shiftLeft() }
    }

    func testOutdentAtSeveralCaretsRemovesPartialIndents() {
        assertScenario("  a|\n\tb|\n    c|", "a|\nb|\nc|", configure: spaces) { $0.shiftLeft() }
    }

    func testOutdentWithNothingToRemoveLeavesNoUndoStep() {
        let textView = makeFocusedTextView(text: "a\nb")
        textView.selectedRange = NSRange(location: 0, length: 3)
        textView.shiftLeft()
        XCTAssertFalse(textView.undoManager?.canUndo ?? true)
        textView.selectedRanges = [NSRange(location: 0, length: 0), NSRange(location: 2, length: 0)]
        textView.shiftLeft()
        XCTAssertFalse(textView.undoManager?.canUndo ?? true)
    }

    func testIndentLeavesEmptyLinesInTheBlockEmpty() {
        assertScenario("«a\n\nb»", "    «a\n\n    b»", configure: spaces) { $0.shiftRight() }
        assertScenario("|", "    |", configure: spaces) { $0.shiftRight() }
    }

    func testIndentingVeryManyLinesChangesTheSameTextAndSelection() {
        let count = 1_200
        let textView = makeFocusedTextView(text: Array(repeating: "ab", count: count).joined(separator: "\n"))
        spaces(textView)
        let before = textView.text
        // From after the first "a" to after the last one.
        textView.selectedRange = NSRange(location: 1, length: (count - 1) * 3)
        textView.shiftRight()
        XCTAssertEqual(textView.text, Array(repeating: "    ab", count: count).joined(separator: "\n"))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 5, length: (count - 1) * 7))
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, before)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: (count - 1) * 3))
    }

    func testIndentIsNotPartOfTheTypingBeforeIt() {
        let textView = makeFocusedTextView(text: "")
        spaces(textView)
        textView.insertText("a")
        textView.shiftRight()
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a")
    }

    func testLineEditsKeepTheDirectionOfASelection() {
        let commands: [(String, (TextView) -> Void)] = [
            ("indent", { $0.shiftRight() }), ("outdent", { $0.shiftLeft() }), ("move down", { $0.moveSelectedLinesDown() })
        ]
        for (name, command) in commands {
            let textView = makeFocusedTextView(text: "    ab\n    cd\n    ef")
            spaces(textView)
            // From after "ab" back to after "a".
            textView.selectedRange = NSRange(location: 6, length: 0)
            send(keyEvent(keyCode: TestKeyCode.leftArrow, flags: .shift), to: textView)
            command(textView)
            send(keyEvent(keyCode: TestKeyCode.leftArrow, flags: .shift), to: textView)
            XCTAssertEqual((textView.text as NSString).substring(with: textView.selectedRange), "ab", name)
        }
    }

    // MARK: - Moving lines

    func testMovingLinesKeepsEveryLinesOwnBreak() {
        let crlf: (TextView) -> Void = { $0.lineEndings = .crlf }
        assertScenario("a|\r\nb\nc", "b\na|\r\nc", configure: crlf) { $0.moveSelectedLinesDown() }
        assertScenario("a\nb|\nc", "a\nc\nb|") { $0.moveSelectedLinesDown() }
        assertScenario("a\nb\nc|", "a\nc|\nb") { $0.moveSelectedLinesUp() }
    }

    func testMovesSeveralBlocksAtOnce() {
        assertScenario("a|\nb\nc|\nd\ne", "b\na|\nd\nc|\ne") { $0.moveSelectedLinesDown() }
        assertScenario("a\nb|\nc\n«d»\ne", "b|\na\n«d»\nc\ne") { $0.moveSelectedLinesUp() }
        assertScenario("a\nb|\nc\nd|", "a\nb|\nc\nd|") { $0.moveSelectedLinesDown() }
    }

    func testMovingALineEditsOnlyTheLineItPasses() {
        // Breakpoints, bookmarks and folds follow edits: the moved line keeps its own because it is not touched.
        let textView = makeFocusedTextView(text: "moved\nneighbour\nlast")
        var edited: [String] = []
        textView.addContentChangeObserver { edited.append($0.replacementText) }
        textView.selectedRange = NSRange(location: 2, length: 0)
        textView.moveSelectedLinesDown()
        XCTAssertEqual(edited.filter { !$0.isEmpty }, ["neighbour\n"])
    }

    func testIndentingABlockEditsEachLineOnItsOwn() {
        // Replacing the block as a whole dropped the breakpoints and folds inside it.
        let textView = makeFocusedTextView(text: "a\nb\nc")
        spaces(textView)
        var edited: [NSRange] = []
        textView.addContentChangeObserver { edited.append($0.range) }
        textView.selectedRange = NSRange(location: 0, length: 5)
        textView.shiftRight()
        XCTAssertEqual(edited.map(\.length), [0, 0, 0])
    }

    // MARK: - Collapsed folds act as one line

    private let folded = "f {\n  x\n}\ng"

    func testALineMovesPastAWholeCollapsedFold() {
        assertScenario("a|\n" + folded, "f {\n  x\n}\na|\ng", configure: collapsing(1 ... 3)) { $0.moveSelectedLinesDown() }
        assertScenario("f {\n  x\n}\ng|", "g|\nf {\n  x\n}", configure: collapsing(0 ... 2)) { $0.moveSelectedLinesUp() }
    }

    func testMovingAFoldHeaderTakesItsBodyAlongAndStaysCollapsed() {
        assertScenario("f {|\n  x\n}\ng", "g\nf {|\n  x\n}", configure: collapsing(0 ... 2)) { textView in
            textView.moveSelectedLinesDown()
            let view = self.inputView(of: textView)
            XCTAssertTrue(view.foldingModel.isLineHidden(view.lineManager.lineID(atRow: 2)))
        }
    }

    func testDeletingDuplicatingAndCopyingAFoldHeaderTakeItsBodyAlong() {
        assertScenario("f {|\n  x\n}\ng", "g|", checkUndo: false, configure: collapsing(0 ... 2)) { $0.deleteSelectedLines() }
        assertScenario("|f {\n  x\n}\ng", "f {\n  x\n}\n|f {\n  x\n}\ng", checkUndo: false, configure: collapsing(0 ... 2)) { textView in
            textView.duplicateSelectedLines()
        }
        let textView = makeFocusedTextView(text: folded)
        collapse(0 ... 2, in: textView)
        textView.selectedRange = NSRange(location: 0, length: 0)
        inputView(of: textView).copy(nil)
        XCTAssertEqual(EditorPasteboard.general.string, "f {\n  x\n}\n")
    }

    // MARK: - Toggle Case

    func testToggleCaseKeepsEveryCaretAndThePrimary() {
        assertScenario("ab| |  cd|", "«AB» |  «CD»") { $0.toggleCase() }
        assertScenario("a|b|c", "«ABC»", checkUndo: false) { $0.toggleCase() }
        assertScenario("snake_case|", "«SNAKE_CASE»") { $0.toggleCase() }
    }

    func testIndentingACollapsedFoldTakesItsHiddenLines() {
        let collapsed: (TextView) -> Void = { textView in
            self.spaces(textView)
            self.collapse(0 ... 2, in: textView)
        }
        assertScenario("f| {\n    a\n}\nb", "    f| {\n        a\n    }\nb", configure: collapsed) { $0.shiftRight() }
    }
}
