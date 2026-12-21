import XCTest
@testable import Penumbra

/// The rules of `docs/audit/text-editing/04-EDITING_CONTRACT.md` for sets of selections.
final class SelectionSetTests: XCTestCase {
    private func range(_ location: Int, _ length: Int) -> NSRange { NSRange(location: location, length: length) }

    func testTouchingRangesStaySeparate() {
        XCTAssertEqual(SelectionSet([range(0, 1), range(1, 1), range(2, 1)]).ranges, [range(0, 1), range(1, 1), range(2, 1)])
        XCTAssertEqual(MultiSelectionController.normalize([range(0, 1), range(1, 1)], mergingTouching: true), [range(0, 2)])
    }

    func testACaretOnEitherEdgeOfARangeJoinsIt() {
        XCTAssertEqual(SelectionSet([range(2, 3), range(5, 0)]).ranges, [range(2, 3)])
        XCTAssertEqual(SelectionSet([range(2, 0), range(2, 3)]).ranges, [range(2, 3)])
    }

    func testThePrimaryIsFoundByContentWhenTheInputIsUnsortedOrMerges() {
        XCTAssertEqual(SelectionSet([range(8, 1), range(0, 1), range(4, 1)], primaryIndex: 0).primary, range(8, 1))
        let merged = SelectionSet([range(0, 3), range(2, 3), range(9, 0)], primaryIndex: 1)
        XCTAssertEqual(merged.primary, range(0, 5))
        XCTAssertEqual(merged.ranges.count, 2)
    }

    func testDirectionFollowsItsRangeAndAMergeTakesThePrimarys() {
        let sorted = SelectionSet([range(8, 1), range(0, 1)], reversed: [true, false])
        XCTAssertEqual(sorted.reversed, [false, true])
        XCTAssertEqual(SelectionSet([range(0, 3), range(2, 3)], reversed: [false, true], primaryIndex: 1).reversed, [true])
        XCTAssertEqual(SelectionSet([range(0, 3), range(2, 3)], reversed: [false, true], primaryIndex: 0).reversed, [false])
        XCTAssertEqual(SelectionSet([range(3, 0)], reversed: [true]).reversed, [false], "a caret has no direction")
    }

    /// Random sets against a quadratic model that shares no code with the real one.
    func testRandomSetsKeepTheInvariants() {
        for seed in 1 ... 2_000 as ClosedRange<UInt64> {
            var random = FuzzRandom(seed: seed)
            let count = 1 + Int(random.next() % 8)
            let input = (0 ..< count).map { _ in range(Int(random.next() % 20), Int(random.next() % 5)) }
            let primary = Int(random.next() % UInt64(count))
            let set = SelectionSet(input, reversed: input.map { _ in random.next() % 2 == 0 }, primaryIndex: primary)
            let note = "seed \(seed): \(input) -> \(set.ranges)"
            XCTAssertEqual(SelectionSet(set.ranges, reversed: set.reversed, primaryIndex: set.primaryIndex), set, "idempotent, \(note)")
            XCTAssertEqual(set.ranges.count, set.reversed.count, note)
            for (a, b) in zip(set.ranges, set.ranges.dropFirst()) {
                XCTAssertTrue(a.upperBound < b.location || (a.upperBound == b.location && a.length > 0 && b.length > 0), note)
            }
            let held = input[primary]
            let holder = set.ranges[set.primaryIndex]
            XCTAssertTrue(holder.location <= held.location && held.upperBound <= holder.upperBound, "primary, \(note)")
            let covered = { (ranges: [NSRange]) in Set(ranges.flatMap { Array($0.location ..< $0.upperBound) }) }
            XCTAssertEqual(covered(set.ranges), covered(input), "covered text, \(note)")
        }
    }
}

@MainActor
final class PrimaryCaretScenarioTests: XCTestCase {
    private func input(_ textView: TextView) -> TextInputView { textView.window!.firstResponder as! TextInputView }

    /// Three carets on three lines with the last one primary.
    private func view(_ text: String = "aa\nbb\ncc", at locations: [Int] = [1, 4, 7], primary: Int = 2) -> TextView {
        let textView = makeFocusedTextView(text: text)
        input(textView).applySelectedRanges(locations.map { NSRange(location: $0, length: 0) }, primaryIndex: primary)
        return textView
    }

    private func primaryRow(_ textView: TextView) -> Int? {
        textView.textLocation(at: textView.selectedRange.location)?.lineNumber
    }

    func testThePrimaryCaretStaysOnItsLineThroughEveryMultiCaretEdit() {
        let edits: [(String, (TextView) -> Void, Int)] = [
            ("type", { $0.insertText("x") }, 2),
            ("enter", { $0.insertText("\n") }, 5),
            ("delete", { $0.deleteBackward() }, 2),
            ("indent", { $0.shiftRight() }, 2),
            ("left", { self.input($0).moveAllSelections(in: .left) }, 2),
        ]
        for (name, edit, row) in edits {
            let textView = view()
            edit(textView)
            XCTAssertEqual(primaryRow(textView), row, name)
            XCTAssertEqual(textView.selectedRanges.count, 3, name)
        }
    }

    func testUndoAndRedoKeepThePrimary() {
        let textView = view()
        textView.insertText("x")
        let after = textView.selectedRange
        textView.undoManager?.undo()
        XCTAssertEqual(textView.selectedRange, NSRange(location: 7, length: 0))
        textView.undoManager?.redo()
        XCTAssertEqual(textView.selectedRange, after)
    }

    func testUndoBringsBackTheDirectionOfEachSelection() {
        let textView = makeFocusedTextView(text: "aaaa\nbbbb")
        let ranges = [NSRange(location: 1, length: 2), NSRange(location: 6, length: 2)]
        input(textView).applySelectedRanges(ranges, reversed: [true, false], primaryIndex: 0)
        textView.insertText("x")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.selectedRanges, ranges)
        XCTAssertEqual(input(textView).multiSelectionController.current.reversed, [true, false])
        send(keyEvent(keyCode: TestKeyCode.leftArrow, flags: [.shift]), to: textView)
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 0, length: 3), NSRange(location: 6, length: 1)])
    }

    func testReplacingTouchingMatchesReplacesEachOne() {
        let textView = makeFocusedTextView(text: "aaa")
        textView.selectedRange = NSRange(location: 0, length: 1)
        textView.selectAllOccurrences()
        let matches = (0 ..< 3).map { NSRange(location: $0, length: 1) }
        XCTAssertEqual(textView.selectedRanges, matches)
        textView.insertText("b")
        XCTAssertEqual(textView.text, "bbb")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "aaa")
        XCTAssertEqual(textView.selectedRanges, matches)
    }

    func testForwardDeleteKeepsACaretAtTheEndOfTheDocument() {
        assertScenario("|ab|", "|b|") { self.input($0).deleteForward() }
    }

    func testBackspaceAtTwoCaretsInOneIndentDeletesEachSpaceOnce() {
        assertScenario("  | |xyz", "|xyz", configure: { $0.indentStrategy = .space(length: 4) }) { $0.deleteBackward() }
    }
}
