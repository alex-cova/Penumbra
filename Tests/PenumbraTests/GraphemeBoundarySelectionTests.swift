@preconcurrency import AppKit
import EditorIntelligence
@testable import Penumbra
import XCTest

/// Every selection write snaps to a grapheme-cluster boundary, an edit never splits a surrogate
/// pair but otherwise replaces exactly the units it names, and a save refuses a buffer the editor
/// has split into a lone surrogate or a U+FFFD it introduced.
@MainActor
final class GraphemeBoundarySelectionTests: XCTestCase {
    private struct Cluster {
        let name: String
        let text: String
    }

    private let clusters = [
        Cluster(name: "family", text: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"),
        Cluster(name: "flag", text: "\u{1F1EF}\u{1F1F5}"),
        Cluster(name: "skin tone", text: "\u{1F44D}\u{1F3FD}"),
        Cluster(name: "combining mark", text: "e\u{0301}"),
    ]

    private var document: String {
        clusters.map(\.text).joined(separator: "\n")
    }

    private func makeTextView(_ text: String) -> TextView {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(TextViewState(text: text, theme: DefaultTheme()))
        return textView
    }

    private func spans(in text: String) -> [(name: String, range: NSRange)] {
        var location = 0
        return clusters.map { cluster in
            let length = (cluster.text as NSString).length
            let range = NSRange(location: location, length: length)
            location += length + 1
            return (cluster.name, range)
        }
    }

    private func isGraphemeBoundary(_ location: Int, in text: NSString) -> Bool {
        guard location > 0, location < text.length else {
            return true
        }
        return text.customRangeOfComposedCharacterSequence(at: location).location == location
    }

    func testProgrammaticSelectionsSnapToClusterBoundaries() {
        let text = document
        let textView = makeTextView(text)
        let ns = text as NSString
        for span in spans(in: text) {
            for offset in 1 ..< span.range.length {
                textView.selectedRange = NSRange(location: span.range.location + offset, length: 0)
                XCTAssertEqual(
                    textView.selectedRange,
                    NSRange(location: span.range.location, length: 0),
                    "\(span.name) caret at +\(offset)"
                )
                textView.selectedRange = NSRange(location: span.range.location + offset, length: 1)
                XCTAssertEqual(textView.selectedRange, span.range, "\(span.name) range at +\(offset)")
            }
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: ns), span.name)
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.upperBound, in: ns), span.name)
        }

        let family = spans(in: text)[0].range
        let flag = spans(in: text)[1].range
        textView.selectedRange = NSRange(location: family.location + 1, length: flag.location + 1 - (family.location + 1))
        XCTAssertEqual(
            textView.selectedRange,
            NSRange(location: family.location, length: flag.upperBound - family.location)
        )

        textView.selectedRanges = [
            NSRange(location: family.location + 1, length: 0),
            NSRange(location: flag.location + 1, length: 0),
        ]
        XCTAssertEqual(textView.selectedRanges, [
            NSRange(location: family.location, length: 0),
            NSRange(location: flag.location, length: 0),
        ])

        let crlf = makeTextView("ab\r\ncd")
        crlf.selectedRange = NSRange(location: 3, length: 0)
        XCTAssertEqual(crlf.selectedRange, NSRange(location: 2, length: 0), "caret between CR and LF")
    }

    /// The range an edit at `offset` inside `span` really replaces: the units it names, moved
    /// back one when it starts inside a surrogate pair (and then covering the whole pair).
    private func editRange(_ span: NSRange, offset: Int, length: Int, in text: NSString) -> NSRange {
        let location = span.location + offset
        if UTF16.isTrailSurrogate(text.character(at: location)) {
            return NSRange(location: location - 1, length: length == 0 ? 0 : length + 1)
        }
        return NSRange(location: location, length: length)
    }

    func testFindAndReplaceInsideAClusterKeepsTheUnitsItNamesWithoutSplittingAPair() {
        let text = document
        let ns = text as NSString
        for span in spans(in: text) {
            let textView = makeTextView(text)
            textView.replace(NSRange(location: span.range.location + 1, length: 1), withText: "Q")
            let expected = ns.replacingCharacters(in: editRange(span.range, offset: 1, length: 1, in: ns), with: "Q")
            XCTAssertEqual(textView.text, expected, span.name)
            XCTAssertFalse(textView.text.contains("\u{FFFD}"), span.name)
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: textView.text as NSString), span.name)

            let inserting = makeTextView(text)
            inserting.replace(NSRange(location: span.range.location + 1, length: 0), withText: "Q")
            let inserted = ns.replacingCharacters(in: editRange(span.range, offset: 1, length: 0, in: ns), with: "Q")
            XCTAssertEqual(inserting.text, inserted, "\(span.name) insert")
            XCTAssertFalse(inserting.text.contains("\u{FFFD}"), span.name)
            XCTAssertTrue(isGraphemeBoundary(inserting.selectedRange.location, in: inserting.text as NSString), span.name)
        }
    }

    func testRemovingACombiningMarkKeepsItsBaseLetter() {
        let textView = makeTextView("cafe\u{0301}")
        textView.replace(NSRange(location: 4, length: 1), withText: "")
        XCTAssertEqual(textView.text, "cafe")

        let batch = makeTextView("cafe\u{0301} cafe\u{0301}")
        batch.replaceText(in: BatchReplaceSet(replacements: [
            BatchReplaceSet.Replacement(range: NSRange(location: 4, length: 1), text: ""),
            BatchReplaceSet.Replacement(range: NSRange(location: 10, length: 1), text: ""),
        ]))
        XCTAssertEqual(batch.text, "cafe cafe")
    }

    func testRemovingTheCarriageReturnOfCRLFKeepsTheLineFeed() {
        let textView = makeTextView("a\r\nb\r\nc")
        textView.replaceText(in: BatchReplaceSet(replacements: [
            BatchReplaceSet.Replacement(range: NSRange(location: 1, length: 1), text: ""),
            BatchReplaceSet.Replacement(range: NSRange(location: 4, length: 1), text: ""),
        ]))
        XCTAssertEqual(textView.text, "a\nb\nc")
    }

    func testUndoAndRedoRestoreSelectionsOnClusterBoundaries() throws {
        let text = document
        let textView = makeTextView(text)
        let input = try XCTUnwrap(textView.minimapViewForTesting.lineDataSource)
        let family = spans(in: text)[0].range
        input.replaceText(
            in: NSRange(location: 0, length: 0),
            with: "Q",
            selectedRangeAfterUndo: NSRange(location: family.location + 1, length: 0)
        )
        let undoManager = try XCTUnwrap(textView.undoManager)
        undoManager.endUndoGrouping()
        undoManager.undo()
        XCTAssertEqual(textView.text, text)
        XCTAssertEqual(textView.selectedRange, NSRange(location: family.location, length: 0))
        undoManager.redo()
        XCTAssertEqual(textView.text, "Q" + text)
        XCTAssertFalse(textView.text.contains("\u{FFFD}"))
        XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: textView.text as NSString))

        let again = makeTextView(text)
        let againInput = try XCTUnwrap(again.minimapViewForTesting.lineDataSource)
        let flag = spans(in: text)[1].range
        againInput.replaceText(
            in: NSRange(location: 0, length: 0),
            with: "Q",
            selectedRangesAfterUndo: [
                NSRange(location: family.location + 1, length: 0),
                NSRange(location: flag.location + 1, length: 0),
            ]
        )
        let secondUndo = try XCTUnwrap(again.undoManager)
        secondUndo.endUndoGrouping()
        secondUndo.undo()
        XCTAssertEqual(again.text, text)
        XCTAssertEqual(again.selectedRanges, [
            NSRange(location: family.location, length: 0),
            NSRange(location: flag.location, length: 0),
        ])
        secondUndo.redo()
        XCTAssertFalse(again.text.contains("\u{FFFD}"))
        for range in again.selectedRanges {
            XCTAssertTrue(isGraphemeBoundary(range.location, in: again.text as NSString))
            XCTAssertTrue(isGraphemeBoundary(range.upperBound, in: again.text as NSString))
        }
    }

    func testLanguageServerEditsInsideAClusterKeepTheUnitsTheyNameWithoutSplittingAPair() {
        let text = document
        let ns = text as NSString
        for (line, span) in spans(in: text).enumerated() {
            let textView = makeTextView(text)
            let edit = TextEdit(
                range: TextRange(
                    start: TextPosition(line: line, column: 1, utf16Offset: span.range.location + 1),
                    end: TextPosition(line: line, column: 2, utf16Offset: span.range.location + 2)
                ),
                replacement: "Q"
            )
            TextEditApplicator.apply([edit], in: textView)
            let expected = ns.replacingCharacters(in: editRange(span.range, offset: 1, length: 1, in: ns), with: "Q")
            XCTAssertEqual(textView.text, expected, span.name)
            XCTAssertFalse(textView.text.contains("\u{FFFD}"), span.name)
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: textView.text as NSString), span.name)
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.upperBound, in: textView.text as NSString), span.name)
        }
    }

    func testSaveRefusesASplitClusterAndKeepsATypedReplacementCharacter() async throws {
        let directory = try makeDirectory()
        let destination = directory.appendingPathComponent("notes.txt")
        let original = "keep-me"
        try original.write(to: destination, atomically: true, encoding: .utf8)

        for cluster in clusters {
            let view = makeTextView(cluster.text)
            let input = try XCTUnwrap(view.minimapViewForTesting.lineDataSource)
            input.stringView.replaceText(in: NSRange(location: 1, length: 0), with: "x")
            let unit = (cluster.text as NSString).character(at: 1)
            let splitsSurrogate = unit >= 0xD800 && unit <= 0xDFFF
            if splitsSurrogate {
                XCTAssertTrue(view.text.unicodeScalars.contains { $0.value == 0xFFFD }, cluster.name)
                XCTAssertTrue(input.stringView.documentTextIntegrity().blocksSave, cluster.name)
                do {
                    _ = try await view.write(to: destination)
                    XCTFail("expected corruptText for \(cluster.name)")
                } catch let error as DocumentWriteError {
                    XCTAssertEqual(error, .corruptText, cluster.name)
                } catch {
                    XCTFail("unexpected error for \(cluster.name): \(error)")
                }
                XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), original, cluster.name)
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                XCTAssertFalse(leftovers.contains { $0.contains(".penumbra-") }, cluster.name)

                input.stringView.replaceText(in: NSRange(location: 0, length: input.stringView.length), with: cluster.text)
                _ = try await view.write(to: destination)
                XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), cluster.text, cluster.name)
                try original.write(to: destination, atomically: true, encoding: .utf8)
            } else {
                XCTAssertFalse(view.text.contains("\u{FFFD}"), cluster.name)
                XCTAssertFalse(input.stringView.documentTextIntegrity().blocksSave, cluster.name)
                _ = try await view.write(to: destination)
                XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "ex\u{0301}", cluster.name)
                try original.write(to: destination, atomically: true, encoding: .utf8)
            }
        }

        let typed = makeTextView("a\u{FFFD}b")
        let typedDestination = directory.appendingPathComponent("typed.txt")
        _ = try await typed.write(to: typedDestination)
        XCTAssertEqual(try String(contentsOf: typedDestination, encoding: .utf8), "a\u{FFFD}b")
        XCTAssertFalse(typed.minimapViewForTesting.lineDataSource!.stringView.documentTextIntegrity().blocksSave)

        let missing = directory.appendingPathComponent("missing.txt")
        XCTAssertThrowsError(try DocumentWriter.write(
            .contiguous("ok"),
            to: missing,
            integrity: DocumentTextIntegrity(containsUnpairedSurrogate: false, editorIntroducedReplacementCharacters: 1)
        )) { error in
            XCTAssertEqual(error as? DocumentWriteError, .corruptText)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertThrowsError(try DocumentWriter.write(
            .contiguous("ok"),
            to: destination,
            integrity: DocumentTextIntegrity(containsUnpairedSurrogate: true, editorIntroducedReplacementCharacters: 0)
        )) { error in
            XCTAssertEqual(error as? DocumentWriteError, .corruptText)
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), original)
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("grapheme-boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
