import AppKit
import EditorIntelligence
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// Regression coverage for two confirmed per-keystroke `O(document size)` materializations found
/// on a large, file-backed (piece-tree) document:
///
/// 1. `OccurrenceHighlightController.term(for:)` used to open with `stringView.string` — called
///    synchronously on every keystroke (before its own debounce), so occurrence highlighting made
///    typing scale with file size.
/// 2. `TextInputView.restartSyntaxParseAfterCancelledEdit()` used to materialize the document to
///    pass to `startFullParse(of:)`, whose `languageMode.parse(_:completion:)` never actually read
///    the argument — the materialized copy was discarded unused.
///
/// Both are asserted here via `stringView.materializeCount` (`PieceTree.materializeCount`), not
/// timing — a direct, size-independent signal that `stringView.string` was never called, rather
/// than inferring it from how fast a run happens to complete.
///
/// Drives a bare `TextInputView(theme:)` directly — no `NSWindow`, no `TextView`, no
/// `layoutSubviews()` — matching `AppearanceChangeSmokeTests`'s established pattern for exercising
/// `TextInputView` in isolation. Nothing under test needs window membership, real keyboard focus,
/// or layout: `occurrenceHighlightController`/`languageMode`/`replaceText`/`selection` are all
/// `TextInputView`-level. (A real, focused `NSWindow` over a >256 KiB document was measured to be
/// dramatically — multi-minute — slower for reasons unrelated to the fix under test; this avoids
/// that path entirely rather than chasing it.)
@MainActor
final class StringMaterializationRegressionTests: XCTestCase {
    /// Comfortably over `StringView.pieceTreeUntitledThreshold` (256 KiB) so the document is
    /// piece-tree-backed and a full materialization is both possible and would be expensive.
    private static let largeText: String = {
        let line = String(repeating: "the quick brown fox jumps over lazy dog ", count: 20) + "\n"
        return String(repeating: line, count: 340) // ~272 KB (801 UTF-16 units/line)
    }()

    private func makeLargeTextInputView() -> TextInputView {
        let textInputView = TextInputView(theme: DefaultTheme())
        textInputView.string = Self.largeText as NSString
        XCTAssertTrue(textInputView.stringView.usesPieceTree, "fixture must be large enough to force piece-tree storage")
        return textInputView
    }

    func testOccurrenceHighlightingDoesNotMaterializeTheDocumentOnKeystroke() {
        let textInputView = makeLargeTextInputView()
        textInputView.highlightsOccurrencesOfSelection = true
        textInputView.languageConfiguration = LanguageConfiguration(declarations: [], highlightsOccurrences: true, minimumOccurrenceLength: 2)

        // Caret inside a word, matching the empty-selection "word under the caret" path in
        // `OccurrenceHighlightController.term(for:)` (exercises the real `tokenizer`).
        let location = Self.largeText.utf16.count / 2
        textInputView.selection = NSRange(location: location, length: 0)
        XCTAssertEqual(textInputView.stringView.materializeCount, 0)

        for offset in 0..<10 {
            textInputView.replaceText(in: NSRange(location: location + offset, length: 0), with: "x")
        }

        XCTAssertEqual(
            textInputView.stringView.materializeCount, 0,
            "OccurrenceHighlightController.term(for:) must not materialize the document on keystroke"
        )
    }

    func testOccurrenceHighlightingWithAnExplicitSelectionDoesNotMaterializeTheDocumentOnKeystroke() {
        let textInputView = makeLargeTextInputView()
        textInputView.highlightsOccurrencesOfSelection = true
        textInputView.languageConfiguration = LanguageConfiguration(declarations: [], highlightsOccurrences: true, minimumOccurrenceLength: 2)

        let location = Self.largeText.utf16.count / 2
        textInputView.selection = NSRange(location: location, length: 5) // non-empty selection path
        XCTAssertEqual(textInputView.stringView.materializeCount, 0)

        textInputView.replaceText(in: NSRange(location: location, length: 0), with: "y")

        XCTAssertEqual(textInputView.stringView.materializeCount, 0)
    }

    func testRestartingAnInterruptedParseDoesNotMaterializeTheDocument() throws {
        let maxSyncEditLength = 64

        let textInputView = makeLargeTextInputView()
        let language = TreeSitterLanguage(tree_sitter_javascript())
        textInputView.setLanguageMode(TreeSitterLanguageMode(language: language))
        let internalMode = try XCTUnwrap(textInputView.languageMode as? TreeSitterInternalLanguageMode)
        internalMode.tuning.maxSyncEditLength = maxSyncEditLength
        XCTAssertEqual(textInputView.stringView.materializeCount, 0, "setLanguageMode's eager parse reads from the buffer reader, not a materialized string")

        // An edit at/above `maxSyncEditLength` skips the synchronous incremental reparse and
        // marks the tree not-ready, which is exactly what makes the next edit take
        // `restartSyntaxParseAfterCancelledEdit()`'s `startFullParse` branch.
        let hugeInsertion = String(repeating: "x", count: maxSyncEditLength + 1)
        textInputView.replaceText(in: NSRange(location: 0, length: 0), with: hugeInsertion)
        XCTAssertFalse(textInputView.isSyntaxTreeReady, "the large edit should have left the tree not-ready")

        textInputView.replaceText(in: NSRange(location: 0, length: 0), with: "z")

        XCTAssertEqual(
            textInputView.stringView.materializeCount, 0,
            "restartSyntaxParseAfterCancelledEdit() must not materialize the document — parse(completion:) reads from the buffer reader"
        )
    }

    /// Expanding, shrinking and sibling-selecting used to read `TextInputView.string`, which rebuilds the
    /// whole `NSString` from the piece tree on every access: `expandSemanticSelection` cost ~19 ms and
    /// ~9 whole-buffer copies per press on a 10,000-line file (`PerfHarness edit-matrix`, `structsel_expand3`).
    /// The tree is used (the selection stays far smaller than the document), and nothing is copied.
    func testStructuralSelectionDoesNotMaterializeTheDocument() throws {
        let line = "call(alpha, nested(beta, gamma), delta);\n"
        let source = String(repeating: line, count: 7_000) // ~280 KB: piece-tree backed
        let textInputView = TextInputView(theme: DefaultTheme())
        textInputView.string = source as NSString
        XCTAssertTrue(textInputView.stringView.usesPieceTree, "fixture must be large enough to force piece-tree storage")
        textInputView.setLanguageMode(TreeSitterLanguageMode(language: TreeSitterLanguage(tree_sitter_javascript())))
        // A document this size is parsed off the keystroke; wait for the tree the selection climbs.
        let deadline = Date().addingTimeInterval(15)
        while !textInputView.isSyntaxTreeReady, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        guard textInputView.isSyntaxTreeReady else { throw TestFailure("the syntax tree did not become ready (machine asleep or overloaded)") }
        let alpha = 3_500 * line.utf16.count + 5
        let copiesBefore = textInputView.stringView.materializeCount

        textInputView.selection = NSRange(location: alpha + 1, length: 0)
        for _ in 0..<3 { textInputView.expandSemanticSelection() }
        let expanded = try XCTUnwrap(textInputView.selection)
        XCTAssertGreaterThan(expanded.length, 5, "the selection grew past the word")
        XCTAssertLessThan(expanded.length, 200, "the syntax tree was used: without it three steps reach the whole document")
        textInputView.shrinkSemanticSelection()

        textInputView.selection = NSRange(location: alpha, length: 5)
        textInputView.selectSyntaxSibling(forward: true)
        XCTAssertEqual(textInputView.selection, (source as NSString).range(of: "nested(beta, gamma)", range: NSRange(location: alpha, length: 60)))
        textInputView.selectSyntaxSibling(forward: false)
        XCTAssertEqual(textInputView.selection, NSRange(location: alpha, length: 5))

        XCTAssertEqual(
            textInputView.stringView.materializeCount, copiesBefore,
            "structural selection must read ranges from the StringView, never the whole document"
        )
    }

    /// With the performance trace on, `insertText` used to re-record the running total of
    /// `.syncHighlightLines` after every keystroke. The total doubled each time and the
    /// `reduce(0, +)` trapped on overflow after about 63 inserts. A bare view never highlights on
    /// the main thread, so the test records the one count the highlighter would have written and
    /// types 80 characters without a `reset()`: nothing else may be added to it.
    func testTracingKeystrokesDoesNotCompoundTheSyncHighlightCount() {
        let textInputView = TextInputView(theme: DefaultTheme())
        textInputView.string = String(repeating: "call(alpha, beta);\n", count: 20) as NSString
        textInputView.setLanguageMode(TreeSitterLanguageMode(language: TreeSitterLanguage(tree_sitter_javascript())))
        textInputView.selection = NSRange(location: 0, length: 0)
        EditorPerformanceTrace.shared.isEnabled = true
        EditorPerformanceTrace.shared.reset()
        defer {
            EditorPerformanceTrace.shared.isEnabled = false
            EditorPerformanceTrace.shared.reset()
        }
        EditorPerformanceTrace.shared.recordCount(.syncHighlightLines, count: 1)
        for _ in 0..<80 {
            textInputView.insertText("x")
        }
        XCTAssertEqual(EditorPerformanceTrace.shared.counts(for: .syncHighlightLines), [1])
    }
}
