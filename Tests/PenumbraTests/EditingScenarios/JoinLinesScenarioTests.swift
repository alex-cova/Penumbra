@testable import Penumbra
import XCTest

/// Join Lines (⌃⇧J) counts UTF-16 units, not characters: an emoji or an accent on the line must not
/// move the join, and the join must not remove text.
@MainActor
final class JoinLinesScenarioTests: XCTestCase {
    private func join(_ before: String, _ after: String, file: StaticString = #filePath, line: UInt = #line) {
        assertScenario(before, after, file: file, line: line) { $0.perform(.joinLines) }
    }

    func testCharactersOfSeveralUnitsOnTheFirstLineAreKept() {
        join("let party = \"🎉🎉\"|\nnext", "let party = \"🎉🎉\"| next")
        join("👨‍👩‍👧 family|\n  next", "👨‍👩‍👧 family| next")
        join("cafe\u{301} au lait|  \n\tnext", "cafe\u{301} au lait| next")
    }

    func testCharactersOfSeveralUnitsOnTheSecondLineAreKept() {
        join("a|\n  🎉 b", "a| 🎉 b")
        join("a|\n\t\u{301}x", "a| \u{301}x")
    }

    func testCRLFIsRemovedWhole() {
        join("🎉|\r\nb", "🎉| b")
    }

    func testSeveralLinesWithEmojiJoinInOneStep() {
        join("«🎉a\n🎉b\nc»", "🎉a 🎉b| c")
    }

    func testIndentedLineCommentsMergeIntoOne() {
        join("    // one|\n    // two", "    // one| two")
        join("// one|\n// two", "// one| two")
    }

    func testAWebAddressIsNotAComment() {
        join("let a = 1|\n// note", "let a = 1| // note")
    }

    func testDocumentationCommentMarkersAreRemovedWhole() {
        join("/// one|\n/// two", "/// one| two")
        join("//! one|\n//! two", "//! one| two")
    }

    func testTheLanguagesOwnCommentMarkerIsRemoved() {
        let stringView = StringView(string: "# one\n## two")
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let operation = JoinLinesService(stringView: stringView, lineManager: lineManager, commentPrefix: "#").joinOperation(atRow: 0)
        XCTAssertEqual(operation?.range, NSRange(location: 5, length: 4))
        XCTAssertEqual(operation?.replacement, " ")
    }

    func testASelectionEndingAtALineStartDoesNotJoinThatLine() {
        join("«a\nb\n»c", "a| b\nc")
        join("«a\n»b\nc", "a| b\nc")
    }
}
