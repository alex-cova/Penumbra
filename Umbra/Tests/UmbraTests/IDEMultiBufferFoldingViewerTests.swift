import AppKit
import XCTest
@testable import Umbra

/// Folding an excerpt in the real viewer: the editor's folds reach the session, and a reload
/// (which makes the editor forget its folds) folds the same excerpts again.
@MainActor
final class IDEMultiBufferFoldingViewerTests: XCTestCase {
    private let fileA = URL(fileURLWithPath: "/project/A.swift").standardizedFileURL
    private let fileB = URL(fileURLWithPath: "/project/B.swift").standardizedFileURL

    private func makeViewer() -> (IDEMultiBufferViewerView, IDEMultiBufferSession) {
        let source = (1...40).map { "line \($0)\n" }.joined()
        let hits = [
            IDEMultiBufferHit(url: fileA, startLine: 5, startColumn: 0, endLine: 5, endColumn: 4, kind: .match),
            IDEMultiBufferHit(url: fileA, startLine: 25, startColumn: 0, endLine: 25, endColumn: 4, kind: .match),
            IDEMultiBufferHit(url: fileB, startLine: 3, startColumn: 0, endLine: 3, endColumn: 4, kind: .match)
        ]
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "Search", projectRoot: nil, excerpts: excerpts)
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.layoutSubtreeIfNeeded()
        return (viewer, session)
    }

    func testSyntaxSelectionOnlyMovesWithinOneCurrentExcerpt() throws {
        let (viewer, session) = makeViewer()
        let allows = try XCTUnwrap(viewer.textView.allowsSyntaxSelectionMove)
        let first = session.layout.bodyRanges[0]
        let second = session.layout.bodyRanges[1]
        let caret = NSRange(location: first.location, length: 0)
        XCTAssertTrue(allows(caret, first))
        XCTAssertFalse(allows(caret, second))
        XCTAssertFalse(allows(caret, NSRange(location: first.location - 1, length: 1)))
        session.hasPendingText = true
        XCTAssertFalse(allows(caret, first))
    }

    private func wait(_ viewer: IDEMultiBufferViewerView, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            viewer.layoutSubtreeIfNeeded()
            viewer.textView.layoutIfNeeded()
            if Date() > deadline { return XCTFail("Timed out waiting for the folds") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testEveryExcerptHasAFoldAndTheSessionFollowsTheEditor() async throws {
        let (viewer, session) = makeViewer()
        try await wait(viewer) { viewer.textView.foldRegionStates.count == 3 }
        XCTAssertEqual(viewer.textView.foldRegionStates.map(\.headerRow), session.layout.headerRows)
        XCTAssertTrue(viewer.textView.foldRegionStates.allSatisfy { !$0.isCollapsed })

        XCTAssertTrue(viewer.textView.perform(.collapseAllRegions))
        try await wait(viewer) { session.collapsedFlags == [true, true, true] }
        XCTAssertTrue(viewer.textView.foldRegionStates.allSatisfy(\.isCollapsed))
    }

    func testAReloadFoldsTheSameExcerptsAgain() async throws {
        let (viewer, session) = makeViewer()
        try await wait(viewer) { viewer.textView.foldRegionStates.count == 3 }
        XCTAssertTrue(viewer.textView.perform(.collapseAllRegions))
        try await wait(viewer) { session.collapsedFlags == [true, true, true] }
        // Open the middle one the way a chevron does: through the engine.
        session.setCollapsed([nil, false, nil])

        viewer.reloadText()
        try await wait(viewer) { viewer.textView.foldRegionStates.map(\.isCollapsed) == [true, false, true] }
        XCTAssertEqual(viewer.textView.foldRegionStates.map(\.isCollapsed), [true, false, true])
        XCTAssertEqual(session.collapsedFlags, [true, false, true])
    }

    func testAPutsTheCaretOnEveryHitEvenInAFoldedExcerpt() async throws {
        let (viewer, session) = makeViewer()
        try await wait(viewer) { viewer.textView.foldRegionStates.count == 3 }
        XCTAssertTrue(viewer.textView.perform(.collapseAllRegions))
        try await wait(viewer) { session.collapsedFlags == [true, true, true] }

        viewer.selectAllHits()
        try await wait(viewer) { viewer.textView.foldRegionStates.count == 3 && viewer.textView.foldRegionStates.allSatisfy { !$0.isCollapsed } }
        XCTAssertEqual(viewer.textView.selectedRanges.count, 3)
        XCTAssertEqual(session.collapsedFlags, [false, false, false])
    }
}
