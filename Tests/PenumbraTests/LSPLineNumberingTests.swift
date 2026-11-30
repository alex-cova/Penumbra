@preconcurrency import AppKit
import EditorIntelligence
@testable import Penumbra
import XCTest

/// The editor ends lines at U+0085, U+2028 and U+2029 as well as CR and LF; the Language Server
/// Protocol and `EditorIntelligence` end them at CR, LF and CRLF only. Positions crossing that
/// boundary used to name the editor's row, so requests and incremental edits hit the wrong line.
@MainActor
final class LSPLineNumberingTests: XCTestCase {
    // a LS b \n c PS d NEL e
    private let text = "a\u{2028}b\nc\u{2029}d\u{85}e"

    private func makeTextView(_ text: String) -> TextView {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(TextViewState(text: text, theme: DefaultTheme()))
        return textView
    }

    func testLocationsCountOnlyCarriageReturnsAndLineFeeds() {
        let textView = makeTextView(text)
        XCTAssertEqual(textView.textLocation(at: 2), TextLocation(lineNumber: 1, column: 0))
        XCTAssertEqual(textView.lspTextLocation(at: 2), TextLocation(lineNumber: 0, column: 2))
        XCTAssertEqual(textView.lspTextLocation(at: 1), TextLocation(lineNumber: 0, column: 1))
        XCTAssertEqual(textView.lspTextLocation(at: 4), TextLocation(lineNumber: 1, column: 0))
        XCTAssertEqual(textView.lspTextLocation(at: 8), TextLocation(lineNumber: 1, column: 4))
    }

    func testLSPLocationsMapBackToOffsets() {
        let textView = makeTextView(text)
        for offset in 0 ... (text as NSString).length {
            let location = textView.lspTextLocation(at: offset)!
            XCTAssertEqual(textView.location(atLSP: location), offset, "offset \(offset) via \(location)")
        }
        XCTAssertNil(textView.location(atLSP: TextLocation(lineNumber: 0, column: 5)))
        XCTAssertNil(textView.location(atLSP: TextLocation(lineNumber: 2, column: 0)))
    }

    func testDocumentsWithoutTheseBreaksKeepTheEditorsNumbers() {
        let textView = makeTextView("one\r\ntwo\rthree\nfour")
        for offset in 0 ... 18 {
            XCTAssertEqual(textView.lspTextLocation(at: offset), textView.textLocation(at: offset))
        }
    }

    func testEditsKeepTheBreaksUpToDate() {
        let textView = makeTextView("ab\ncd")
        textView.replace(NSRange(location: 1, length: 0), withText: "\u{2028}")
        XCTAssertEqual(textView.lspTextLocation(at: 2), TextLocation(lineNumber: 0, column: 2))
        XCTAssertEqual(textView.lspTextLocation(at: 5), TextLocation(lineNumber: 1, column: 1))

        textView.replace(NSRange(location: 0, length: 0), withText: "xy")
        XCTAssertEqual(textView.lspTextLocation(at: 4), TextLocation(lineNumber: 0, column: 4))

        textView.replace(NSRange(location: 3, length: 1), withText: "")
        XCTAssertEqual(textView.text, "xyab\ncd")
        XCTAssertEqual(textView.lspTextLocation(at: 4), textView.textLocation(at: 4))
        XCTAssertEqual(textView.lspTextLocation(at: 6), TextLocation(lineNumber: 1, column: 1))
    }

    func testContentChangesCarryLSPPositionsFromBeforeTheEdit() {
        let textView = makeTextView(text)
        let recorder = ChangeRecorder()
        textView.editorDelegate = recorder
        // Replace "b\nc" (offsets 2..<5), which spans the CR/LF line break.
        textView.replace(NSRange(location: 2, length: 3), withText: "Z")
        let change = try! XCTUnwrap(recorder.changes.last)
        XCTAssertEqual(change.start, TextLocation(lineNumber: 1, column: 0))
        XCTAssertEqual(change.lspStart, TextLocation(lineNumber: 0, column: 2))
        XCTAssertEqual(change.lspOldEnd, TextLocation(lineNumber: 1, column: 1))
        let edit = change.asTextEdit
        XCTAssertEqual(edit.range.start.line, 0)
        XCTAssertEqual(edit.range.start.column, 2)
        XCTAssertEqual(edit.range.end.line, 1)
        XCTAssertEqual(edit.range.end.column, 1)
    }

    func testAFileBackedDocumentFindsTheBreaksInItsBytes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = "😀\u{2028}x\n" + String(repeating: "é", count: 3) + "\u{85}y\u{2029}z"
        try contents.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let state = try await TextViewState.load(contentsOf: url)
        XCTAssertTrue(state.stringView.isFileBacked)
        XCTAssertEqual(state.stringView.unicodeLineBreakOffsets(), StringView.unicodeLineBreakOffsets(in: contents as NSString))

        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(state)
        let ns = contents as NSString
        XCTAssertEqual(textView.lspTextLocation(at: ns.range(of: "x").location), TextLocation(lineNumber: 0, column: 3))
        XCTAssertEqual(textView.lspTextLocation(at: ns.range(of: "z").location), TextLocation(lineNumber: 1, column: 6))
    }

    func testEditsFromALanguageServerLandOnItsLine() {
        let textView = makeTextView(text)
        let position = TextPosition(line: 1, column: 4, utf16Offset: 4)
        let range = TextEditApplicator.nsRange(for: EditorIntelligence.TextRange(start: position, end: position), in: textView)
        XCTAssertEqual(range, NSRange(location: 8, length: 0))
        XCTAssertEqual(lspPosition(from: TextPosition(line: 0, column: 2, utf16Offset: 2)).line, 0)
    }
}

@MainActor
private final class ChangeRecorder: TextViewDelegate {
    var changes: [TextContentChange] = []

    func textView(_ textView: TextView, didChangeContent change: TextContentChange) {
        changes.append(change)
    }
}
