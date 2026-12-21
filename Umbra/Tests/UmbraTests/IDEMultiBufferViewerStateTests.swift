import AppKit
import Penumbra
import XCTest
@testable import Umbra

/// What the viewer keeps when its text is laid out again (a save, Reload, undo, Expand): the scroll
/// position and the selection, in the real viewer.
@MainActor
final class IDEMultiBufferViewerStateTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/project/Long.swift").standardizedFileURL

    private func makeViewer(excerpts count: Int = 60) -> (IDEMultiBufferViewerView, IDEMultiBufferSession) {
        let source = (1...(count * 20)).map { "line \($0)\n" }.joined()
        let hits = (0..<count).map {
            IDEMultiBufferHit(url: file, startLine: $0 * 20 + 5, startColumn: 0, endLine: $0 * 20 + 5, endColumn: 4, kind: .match)
        }
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "Long", projectRoot: nil, excerpts: excerpts)
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 700, height: 400))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.layoutSubtreeIfNeeded()
        viewer.textView.layoutIfNeeded()
        return (viewer, session)
    }

    /// The caret is where the user is reading, in view. A reload (save, undo, Expand) must not send the
    /// view back to the top. This holds without any code of the viewer's own (the editor reveals the
    /// caret); the test guards it. A reload with the caret scrolled out of view does go back toward it.
    func testReloadKeepsTheScrollPosition() async throws {
        let (viewer, _) = makeViewer()
        viewer.textView.contentOffset = CGPoint(x: 0, y: 900)
        viewer.textView.layoutIfNeeded()
        // A line in the middle of what is shown at that offset (about 18 pt a row).
        let location = try XCTUnwrap(viewer.textView.location(atLSP: TextLocation(lineNumber: 61, column: 0)))
        viewer.textView.selectedRange = NSRange(location: location, length: 0)
        viewer.textView.contentOffset = CGPoint(x: 0, y: 900)
        let before = viewer.textView.contentOffset.y
        XCTAssertGreaterThan(before, 100, "fixture: the view is scrolled")
        viewer.reloadText(keeping: viewer.captureCaret())
        viewer.textView.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(viewer.textView.contentOffset.y, before, accuracy: 30, "the view stays where the user was reading")
    }

    func testReloadKeepsASelectionInsideOneExcerpt() {
        let (viewer, _) = makeViewer()
        let text = viewer.textView.text as NSString
        let start = text.range(of: "line 305").location
        let end = text.range(of: "line 307").location + 4
        viewer.textView.selectedRange = NSRange(location: start, length: end - start)
        let anchor = viewer.captureCaret()
        viewer.reloadText(keeping: anchor)
        let selection = viewer.textView.selectedRange
        let shown = viewer.textView.text as NSString
        XCTAssertTrue(shown.substring(with: shown.lineRange(for: NSRange(location: selection.location, length: 0)))
            .hasPrefix("line 305"), "the caret is still on its line")
        XCTAssertEqual(selection.length, end - start, "a selection inside one excerpt keeps its length")
        XCTAssertEqual(shown.substring(with: selection), text.substring(with: NSRange(location: start, length: end - start)))
    }

    func testASelectionAcrossExcerptsBecomesACaretNotAWrongRange() {
        let (viewer, _) = makeViewer()
        let text = viewer.textView.text as NSString
        let start = text.range(of: "line 6\n").location
        let end = text.range(of: "line 26").location
        viewer.textView.selectedRange = NSRange(location: start, length: end - start)
        viewer.reloadText(keeping: viewer.captureCaret())
        XCTAssertEqual(viewer.textView.selectedRange.length, 0)
    }
}
