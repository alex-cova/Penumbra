import AppKit
import Penumbra
import XCTest
@testable import Umbra

/// Edge cases of `UMBRA_LIVE_MULTIBUFFER`'s mirroring (`IDEMultiBufferSession.mirrorEdits`): what it
/// must refuse, and that it never leaves a source half-edited. Pure session and `TextView` tests, no
/// window; the existing mirror cases live in `IDEMultiBufferUndoTests`.
@MainActor
final class IDEMultiBufferLiveSyncTests: XCTestCase {
    private let fileA = URL(fileURLWithPath: "/project/A.swift").standardizedFileURL
    private let fileB = URL(fileURLWithPath: "/project/B.swift").standardizedFileURL

    private func numbered(_ count: Int, ending: String = "\n") -> String {
        (1...count).map { "line \($0)\(ending)" }.joined()
    }

    private func hit(_ url: URL, line: Int) -> IDEMultiBufferHit {
        IDEMultiBufferHit(url: url, startLine: line, startColumn: 0, endLine: line, endColumn: 4, kind: .match)
    }

    private func makeSession(_ texts: [URL: String], hits: [(URL, Int)]) -> IDEMultiBufferSession {
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits.map { hit($0.0, line: $0.1) }, context: 1) { texts[$0] ?? "" }
        return IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
    }

    private func edit(_ session: IDEMultiBufferSession, _ old: String, _ new: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(session.takeEdits(from: session.layout.text.replacingOccurrences(of: old, with: new)), file: file, line: line)
        session.rebuildLayout()
    }

    private func source(_ text: String) -> TextView {
        let view = TextView()
        view.text = text
        view.isEditable = true
        return view
    }

    func testPendingTextAndCompositionAreNotMirrored() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 5)])
        let view = source(text)
        edit(session, "line 6", "changed")
        session.hasPendingText = true
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, text, "text the viewer has not read back yet must not reach the source")
        session.hasPendingText = false
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertTrue(view.text.contains("changed"))
    }

    func testDeletingAWholeExcerptStaysStaged() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 5), (fileA, 20)])
        let view = source(text)
        let body = session.layout.bodyRanges[0]
        let current = session.layout.text as NSString
        XCTAssertTrue(session.takeEdits(from: current.replacingCharacters(in: body, with: "")))
        session.rebuildLayout()
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA), "an emptied excerpt goes through the save planner")
        XCTAssertEqual(view.text, text)
        XCTAssertTrue(session.isDirty)
    }

    func testEditsInTwoExcerptsOfOneFileApplyTogetherWithEachOthersShift() {
        let text = numbered(40)
        let session = makeSession([fileA: text], hits: [(fileA, 5), (fileA, 30)])
        let view = source(text)
        let secondStart = session.excerpts[1].startLine
        edit(session, "line 6", "a\nb\nc")
        edit(session, "line 31", "z")
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, text.replacingOccurrences(of: "line 6\n", with: "a\nb\nc\n")
            .replacingOccurrences(of: "line 31\n", with: "z\n"))
        // The second excerpt moved down by the two lines the first one gained.
        XCTAssertEqual(session.excerpts[1].startLine, secondStart + 2)
        XCTAssertFalse(session.isDirty)
    }

    func testTwoFilesAreMirroredIndependently() {
        let a = numbered(30)
        let b = numbered(30).replacingOccurrences(of: "line", with: "other")
        let session = makeSession([fileA: a, fileB: b], hits: [(fileA, 5), (fileB, 5)])
        let viewA = source(a), viewB = source(b)
        edit(session, "line 6", "edited")
        XCTAssertTrue(session.mirrorEdits(to: viewA, url: fileA))
        XCTAssertEqual(viewB.text, b)
        XCTAssertTrue(session.excerpts.first { $0.url == fileB }?.isDirty == false)
        XCTAssertFalse(session.mirrorEdits(to: viewB, url: fileB), "nothing of B is edited")
        XCTAssertEqual(viewB.text, b)
    }

    func testRapidEditsMirrorOneAfterAnotherAndStayExact() {
        var text = numbered(60)
        let session = makeSession([fileA: text], hits: [(fileA, 10), (fileA, 50)])
        let view = source(text)
        for step in 1...25 {
            let old = step == 1 ? "line 11" : "step \(step - 1)"
            edit(session, old, "step \(step)")
            XCTAssertTrue(session.mirrorEdits(to: view, url: fileA), "step \(step)")
            text = text.replacingOccurrences(of: old + "\n", with: "step \(step)\n")
            XCTAssertEqual(view.text, text, "step \(step)")
        }
        XCTAssertFalse(session.isDirty)
    }

    func testEmojiZWJAndCombiningMarksSurviveMirroring() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 5)])
        let view = source(text)
        let tricky = "👩‍👩‍👧 e\u{301} 🇯🇵"
        edit(session, "line 6", tricky)
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, text.replacingOccurrences(of: "line 6\n", with: tricky + "\n"))
        XCTAssertNotNil(session.undoEdit())
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, text)
    }

    func testASourceEditedAboveTheExcerptIsRefusedNotMisapplied() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 15)])
        let view = source("inserted above\n" + text)
        edit(session, "line 16", "mine")
        let before = view.text
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA), "the excerpt's lines moved in the source")
        XCTAssertEqual(view.text, before)
        XCTAssertTrue(session.isDirty, "the edit stays staged for the save planner")
    }

    func testUndoInTheSourceAfterMirroringRestoresItsText() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 5)])
        let view = source(text)
        view.undoManager?.removeAllActions()
        edit(session, "line 6", "mirrored")
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertTrue(view.text.contains("mirrored"))
        view.undoManager?.undo()
        XCTAssertEqual(view.text, text, "one Edit in Multibuffer step in the source's own undo")
    }

    /// A save is awaited, so the excerpt can change between the plan and `didSave`. Only the planned
    /// text reached the file: the excerpt must stay dirty with what was typed since.
    func testDidSaveMarksOnlyTheWrittenTextAsSaved() {
        let text = numbered(30)
        let session = makeSession([fileA: text], hits: [(fileA, 5)])
        edit(session, "line 6", "written")
        let plan = session.planSave(of: fileA, source: text)
        XCTAssertEqual(plan.saved.count, 1)
        edit(session, "written", "written and then typed\nmore")
        session.didSave(plan)
        let excerpt = session.excerpts[0]
        XCTAssertEqual(excerpt.originalText, plan.savedTexts[excerpt.id])
        XCTAssertTrue(excerpt.originalText.contains("written\n"))
        XCTAssertTrue(excerpt.text.contains("written and then typed\nmore"))
        XCTAssertTrue(excerpt.isDirty, "what was typed after the plan is still unsaved")
        XCTAssertTrue(session.isDirty)
    }
}

