@preconcurrency import AppKit
import XCTest
@testable import Penumbra

/// A document with its selections written inline, so an editing test reads as
/// "before, action, after":
///
///     assertScenario("one|\ntwo", "one\n|two") { $0.moveDown… }
///
/// `|` is an empty caret, `«…»` a selection. Several of either make a multi-caret state. The
/// first selection written is the primary one. These characters are not used in the code the
/// scenarios edit; a scenario that needs them literally cannot use this notation.
struct EditorScenarioText: Equatable {
    var text: String
    var ranges: [NSRange]

    static let caret: Character = "|"
    static let open: Character = "«"
    static let close: Character = "»"

    init(text: String, ranges: [NSRange]) {
        self.text = text
        self.ranges = ranges
    }

    /// Parses the notation. Positions are UTF-16 offsets into the text without markers.
    init(_ annotated: String) {
        var text = ""
        var ranges: [NSRange] = []
        var selectionStart: Int?
        var length = 0
        for character in annotated {
            switch character {
            case Self.caret:
                ranges.append(NSRange(location: length, length: 0))
            case Self.open:
                precondition(selectionStart == nil, "nested « in scenario: \(annotated)")
                selectionStart = length
            case Self.close:
                guard let start = selectionStart else { preconditionFailure("» without « in scenario: \(annotated)") }
                ranges.append(NSRange(location: start, length: length - start))
                selectionStart = nil
            default:
                text.append(character)
                length += character.utf16.count
            }
        }
        precondition(selectionStart == nil, "unclosed « in scenario: \(annotated)")
        self.text = text
        self.ranges = ranges
    }

    /// The notation for this text and these ranges (ranges in document order, primary not marked).
    var annotated: String {
        let ns = text as NSString
        var inserts: [(offset: Int, mark: String)] = []
        for range in ranges {
            if range.length == 0 {
                inserts.append((range.location, String(Self.caret)))
            } else {
                inserts.append((range.location, String(Self.open)))
                inserts.append((range.upperBound, String(Self.close)))
            }
        }
        // Stable order at one offset: closers before carets before openers.
        func rank(_ mark: String) -> Int { mark == String(Self.close) ? 0 : (mark == String(Self.caret) ? 1 : 2) }
        inserts.sort { $0.offset != $1.offset ? $0.offset < $1.offset : rank($0.mark) < rank($1.mark) }
        var result = ""
        var cursor = 0
        for insert in inserts {
            result += ns.substring(with: NSRange(location: cursor, length: insert.offset - cursor))
            result += insert.mark
            cursor = insert.offset
        }
        result += ns.substring(from: cursor)
        return result
    }
}

extension XCTestCase {
    /// The view's current text and selections in scenario notation.
    @MainActor
    func scenarioState(of textView: TextView) -> String {
        let ranges = textView.selectedRanges.sorted { $0.location < $1.location }
        return EditorScenarioText(text: textView.text, ranges: ranges).annotated
    }

    /// Builds a focused view from `initial`, runs `action`, and compares the result with `expected`.
    /// When the action changed the text and `checkUndo` is true (the default) it then undoes once and
    /// expects `initial` again, and redoes once and expects `expected` again, which makes every editing
    /// scenario an undo/redo round-trip test as well. A selection-only action has nothing to undo, so
    /// that part is skipped for it.
    /// Selections are compared as sets in document order; which caret is primary is not compared.
    @MainActor
    func assertScenario(_ initial: String,
                        _ expected: String,
                        checkUndo: Bool = true,
                        configure: (TextView) -> Void = { _ in },
                        file: StaticString = #filePath,
                        line: UInt = #line,
                        _ action: (TextView) -> Void) {
        let start = EditorScenarioText(initial)
        let textView = makeFocusedTextView(text: start.text, file: file, line: line)
        configure(textView)
        textView.selectedRanges = start.ranges
        XCTAssertEqual(scenarioState(of: textView), EditorScenarioText(initial).annotated,
                       "the scenario's own setup did not produce the written state", file: file, line: line)

        action(textView)
        XCTAssertEqual(scenarioState(of: textView), expected, "after the action", file: file, line: line)
        guard checkUndo, EditorScenarioText(initial).text != EditorScenarioText(expected).text else { return }

        textView.undoManager?.undo()
        XCTAssertEqual(scenarioState(of: textView), initial, "after one undo", file: file, line: line)
        textView.undoManager?.redo()
        XCTAssertEqual(scenarioState(of: textView), expected, "after redo", file: file, line: line)
    }
}

final class EditorScenarioNotationTests: XCTestCase {
    func testParsesCaretsAndSelections() {
        let parsed = EditorScenarioText("a|b«cd»e|")
        XCTAssertEqual(parsed.text, "abcde")
        XCTAssertEqual(parsed.ranges, [NSRange(location: 1, length: 0), NSRange(location: 2, length: 2), NSRange(location: 5, length: 0)])
    }

    func testRoundTripsAndCountsUTF16() {
        for annotated in ["|", "a|😀b", "«😀»|x", "e\u{301}«x»|", "|\r\n|"] {
            XCTAssertEqual(EditorScenarioText(annotated).annotated, annotated)
        }
        XCTAssertEqual(EditorScenarioText("😀|").ranges, [NSRange(location: 2, length: 0)])
    }
}
