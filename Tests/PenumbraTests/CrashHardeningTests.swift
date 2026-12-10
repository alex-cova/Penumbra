import XCTest
import AppKit
import TestTreeSitterLanguages
@testable import Penumbra

/// Input from outside the engine (a language pack's query, a host's index or range) must not trap.
final class CrashHardeningTests: XCTestCase {
    func testMalformedFilterPredicatesNeverMatchInsteadOfTrapping() {
        let predicates = [
            TreeSitterPredicate(name: "eq?", steps: [.capture(0)]),
            TreeSitterPredicate(name: "not-eq?", steps: [.string("a"), .string("b")]),
            TreeSitterPredicate(name: "match?", steps: [.capture(0), .capture(1)]),
            TreeSitterPredicate(name: "not-match?", steps: [])
        ]
        let result = TreeSitterPredicateMapper.map(predicates)
        XCTAssertEqual(result.textPredicates.count, predicates.count)
        for predicate in result.textPredicates {
            guard case .unsupported = predicate else {
                return XCTFail("Expected \(predicate) to be unsupported")
            }
        }
    }

    func testSetPredicateAcceptsKeyOnlyAndIgnoresMalformedSteps() {
        let result = TreeSitterPredicateMapper.map([
            TreeSitterPredicate(name: "set!", steps: [.string("injection.combined")]),
            TreeSitterPredicate(name: "set!", steps: []),
            TreeSitterPredicate(name: "set!", steps: [.capture(0), .string("x")]),
            TreeSitterPredicate(name: "set!", steps: [.string("injection.language"), .string("json")])
        ])
        XCTAssertEqual(result.properties, ["injection.combined": "", "injection.language": "json"])
    }

    @MainActor
    func testFirstRectOutsideTheDocumentDoesNotTrap() {
        let textView = TextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        textView.text = "one\ntwo"
        let layoutManager = textView.layoutManagerForTesting
        for range in [NSRange(location: 500, length: 3),
                      NSRange(location: -5, length: -1),
                      NSRange(location: NSNotFound, length: Int.max)] {
            XCTAssertTrue(layoutManager.firstRect(for: range).origin.y.isFinite, "\(range)")
        }
    }

    @MainActor
    func testForeignPositionsAndRangesDoNotTrap() throws {
        let textView = TextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        textView.text = "one\ntwo"
        let inputView = try XCTUnwrap(textView.textInputViewForTesting as? TextInputView)
        let position = EditorTextPosition()
        XCTAssertEqual(inputView.caretRect(for: position), .zero)
        XCTAssertEqual(inputView.firstRect(for: EditorTextRange()), .zero)
        XCTAssertEqual(inputView.compare(position, to: IndexedPosition(index: 1)), .orderedSame)
    }

    func testCapturesOfAQueryThatHasNotRunAreEmpty() throws {
        let language = try XCTUnwrap(TreeSitterLanguagePointer(tree_sitter_json()))
        let parser = TreeSitterParser(encoding: .treeSitterUTF16)
        parser.language = language
        let tree = try XCTUnwrap(parser.parse("\"a\""))
        let query = try TreeSitterQuery(source: "(string) @string", language: language)
        let cursor = TreeSitterQueryCursor(query: query, node: tree.rootNode)
        XCTAssertTrue(cursor.validCaptures(in: StringView(string: "\"a\"")).isEmpty)
    }

    @MainActor
    func testSelectingAHighlightedRangeThatDoesNotExistDoesNothing() {
        let textView = TextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        textView.text = "one\ntwo"
        textView.selectedRange = NSRange(location: 1, length: 0)
        textView.selectHighlightedRange(at: 0)
        textView.selectHighlightedRange(at: -1)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 0))
    }
}
