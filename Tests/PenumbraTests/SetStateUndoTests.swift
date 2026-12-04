import AppKit
import XCTest
@testable import Penumbra

/// D7: `setState(_:addUndoAction: true)` used to keep the whole previous document as the undo payload and
/// to compare two full copies. The step now holds only the span that differs.
@MainActor
final class SetStateUndoTests: XCTestCase {
    private func makeView(_ text: String) -> TextView {
        makeFocusedTextView(text: text)
    }

    func testUndoRestoresThePreviousDocument() throws {
        let textView = makeView("alpha beta gamma")
        (textView.undoManager as? TimedUndoManager)?.removeAllActions()
        textView.setState(TextViewState(text: "alpha BETA gamma"), addUndoAction: true)
        XCTAssertEqual(textView.text, "alpha BETA gamma")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "alpha beta gamma")
        textView.undoManager?.redo()
        XCTAssertEqual(textView.text, "alpha BETA gamma")
    }

    func testUndoHandlesGrowthShrinkAndCompleteReplacement() {
        for (old, new) in [("abc", "abXYZc"), ("abXYZc", "abc"), ("abc", "xyz"), ("", "new"), ("old", ""), ("same", "same"),
                           ("a😀b", "a😁b"), ("e\u{301}x", "e\u{301}y")] {
            let textView = makeView(old)
            (textView.undoManager as? TimedUndoManager)?.removeAllActions()
            textView.setState(TextViewState(text: new), addUndoAction: true)
            XCTAssertEqual(textView.text, new)
            if old != new {
                textView.undoManager?.undo()
                XCTAssertEqual(textView.text, old, "\(old.debugDescription) -> \(new.debugDescription)")
            }
        }
    }

    func testTheUndoStepOnlyRetainsTheDifferingSpan() throws {
        let body = String(repeating: "line of code\n", count: 20_000)
        let textView = makeView(body)
        let undo = try XCTUnwrap(textView.undoManager as? TimedUndoManager)
        undo.removeAllActions()
        textView.setState(TextViewState(text: body + "tail"), addUndoAction: true)
        XCTAssertLessThan(undo.retainedPayloadBytes, 1_000,
                          "one appended word must not retain a copy of the 260,000-character document")
        undo.undo()
        XCTAssertEqual(textView.text, body)
    }

    func testDifferingSpanReconstructsTheNewTextForRandomEdits() {
        var random = FuzzRandom(seed: 7)
        let pieces = ["a", "b", "é", "e\u{301}", "😀", "😁", "👨‍👩‍👧", "\n", " "]
        func text(_ n: Int) -> String { (0 ..< n).map { _ in pieces[Int(random.next() % UInt64(pieces.count))] }.joined() }
        for _ in 0 ..< 300 {
            let old = text(Int(random.next() % 40))
            var new = old
            switch random.next() % 3 {
            case 0: new = text(Int(random.next() % 40))
            case 1: new = old + text(3)
            default: new = text(2) + old
            }
            let oldView = StringView(string: old), newView = StringView(string: new)
            let span = TextInputView.differingSpan(from: oldView, to: newView)
            if old == new { XCTAssertNil(span); continue }
            guard let span else { XCTFail("equal span for different texts \(old.debugDescription) \(new.debugDescription)"); continue }
            let replacement = (new as NSString).substring(with: span.new)
            XCTAssertEqual((old as NSString).replacingCharacters(in: span.old, with: replacement), new,
                           "\(old.debugDescription) -> \(new.debugDescription)")
            // The span starts and ends on scalar boundaries of both texts.
            for (ns, range) in [(old as NSString, span.old), (new as NSString, span.new)] {
                for edge in [range.location, range.upperBound] where edge > 0 && edge < ns.length {
                    XCTAssertFalse(UTF16.isTrailSurrogate(ns.character(at: edge)) && UTF16.isLeadSurrogate(ns.character(at: edge - 1)))
                }
            }
        }
    }
}
