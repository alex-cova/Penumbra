import AppKit
import Penumbra
import XCTest
@testable import Umbra

/// Undo in a multibuffer: kept by excerpt, so it survives the text being laid out again.
@MainActor
final class IDEMultiBufferUndoTests: XCTestCase {
    private let fileA = URL(fileURLWithPath: "/project/A.swift").standardizedFileURL
    private let fileB = URL(fileURLWithPath: "/project/B.swift").standardizedFileURL

    private func numbered(_ count: Int) -> String {
        (1...count).map { "line \($0)\n" }.joined()
    }

    private func hit(_ url: URL, line: Int) -> IDEMultiBufferHit {
        IDEMultiBufferHit(url: url, startLine: line, startColumn: 0, endLine: line, endColumn: 4, kind: .match)
    }

    private func makeSession(_ source: String) -> IDEMultiBufferSession {
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 25), hit(fileB, line: 3)], context: 1) { _ in source }
        return IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
    }

    private func type(_ session: IDEMultiBufferSession, _ old: String, _ new: String) {
        XCTAssertTrue(session.takeEdits(from: session.layout.text.replacingOccurrences(of: old, with: new)))
        session.rebuildLayout() // the viewer does this after it reads the text back
    }

    func testMirrorRejectsStaleSourceAndMovesLaterExcerptsAfterInsertion() {
        let source = numbered(30)
        let session = makeSession(source)
        let view = TextView()
        view.isEditable = true
        type(session, "line 6", "first")
        type(session, "line 26", "second")
        view.text = source.replacingOccurrences(of: "line 26", with: "stale")
        let stale = view.text
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, stale)
        XCTAssertTrue(session.isDirty)
        view.text = source
        view.isEditable = false
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA))
        view.isEditable = true
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertTrue(view.text.contains("first"))
        XCTAssertTrue(view.text.contains("second"))
        XCTAssertFalse(session.isDirty)
        type(session, "first", "a\nb")
        let current = view.text
        view.text = current.replacingOccurrences(of: "second", with: "external")
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA))
        XCTAssertTrue(view.text.contains("first"))
        XCTAssertTrue(session.isDirty)
        view.text = current
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertTrue(view.text.contains("a\nb"))
        XCTAssertEqual(session.excerpts.map(\.startLine), [4, 25, 2])
        XCTAssertFalse(session.isDirty)
    }

    func testMirrorMultipleLineDeltasUseOriginalSourceCoordinates() {
        let source = numbered(30).replacingOccurrences(of: "\n", with: "\r\n")
        let hits = [5, 15, 25].map { hit(fileA, line: $0) }
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        let view = TextView()
        view.text = source
        view.isEditable = true
        let transform: (String) -> String = {
            $0.replacingOccurrences(of: "line 6\r\n", with: "one 👋\r\ntwo\r\nthree\r\n")
                .replacingOccurrences(of: "line 16\r\n", with: "")
        }
        XCTAssertTrue(session.takeEdits(from: transform(session.layout.text)))
        session.rebuildLayout()
        view.lineEndings = .lf
        XCTAssertFalse(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, source)
        XCTAssertTrue(session.isDirty)
        view.lineEndings = .crlf
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, transform(source))
        XCTAssertEqual(session.excerpts.map(\.startLine), [4, 16, 25])
        XCTAssertNotNil(session.undoEdit())
        XCTAssertTrue(session.mirrorEdits(to: view, url: fileA))
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(session.excerpts.map(\.startLine), [4, 14, 24])
    }

    func testRecoveryDraftTracksUndoAndPartialSave() throws {
        let source = numbered(30)
        let session = makeSession(source)
        XCTAssertNil(session.recoveryDraft())
        type(session, "line 6", "edited A")
        let first = try XCTUnwrap(session.recoveryDraft())
        XCTAssertTrue(first.text.contains("edited A"))
        XCTAssertNotNil(session.undoEdit())
        XCTAssertNil(session.recoveryDraft())
        XCTAssertNotNil(session.redoEdit())
        session.rebuildLayout()
        type(session, "line 4", "edited B")
        let both = try XCTUnwrap(session.recoveryDraft())
        XCTAssertEqual(first.id, both.id)
        XCTAssertTrue(both.text.contains("edited B"))
        XCTAssertTrue(both.text.contains("edited A"))
        session.didSave(session.planSave(of: fileA, source: source))
        let remaining = try XCTUnwrap(session.recoveryDraft())
        XCTAssertFalse(remaining.text.contains("edited A"))
        XCTAssertTrue(remaining.text.contains("edited B"))
        session.didSave(session.planSave(of: fileB, source: source))
        XCTAssertNil(session.recoveryDraft())
    }

    // MARK: - History

    func testStepsUndoAndRedoInOrder() {
        var history = IDEMultiBufferUndoHistory()
        var texts = [1: "a", 2: "x"]
        history.record(before: [1: "a"], after: [1: "ab"]); texts[1] = "ab"
        history.record(before: [1: "ab", 2: "x"], after: [1: "abc", 2: "xy"]); texts[1] = "abc"; texts[2] = "xy"
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)

        let second = history.takeUndo { texts[$0] }
        XCTAssertEqual(second?.before, [1: "ab", 2: "x"])
        texts[1] = "ab"; texts[2] = "x"
        XCTAssertTrue(history.canRedo)
        let first = history.takeUndo { texts[$0] }
        XCTAssertEqual(first?.before, [1: "a"])
        texts[1] = "a"
        XCTAssertNil(history.takeUndo { texts[$0] }, "nothing left")

        XCTAssertEqual(history.takeRedo { texts[$0] }?.after, [1: "ab"])
        texts[1] = "ab"
        XCTAssertEqual(history.takeRedo { texts[$0] }?.after, [1: "abc", 2: "xy"])
        XCTAssertFalse(history.canRedo)
    }

    func testANewEditEndsTheRedoChain() {
        var history = IDEMultiBufferUndoHistory()
        history.record(before: [1: "a"], after: [1: "b"])
        _ = history.takeUndo { _ in "b" }
        XCTAssertTrue(history.canRedo)
        history.record(before: [1: "a"], after: [1: "c"])
        XCTAssertFalse(history.canRedo)
    }

    func testAStepThatNoLongerFitsDropsTheHistoryInsteadOfBeingApplied() {
        var history = IDEMultiBufferUndoHistory()
        history.record(before: [1: "a"], after: [1: "b"])
        history.record(before: [2: "x"], after: [2: "y"])
        XCTAssertNil(history.takeUndo { $0 == 2 ? "changed under it" : "b" })
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
    }

    func testRemapAndForget() {
        var history = IDEMultiBufferUndoHistory()
        history.record(before: [1: "a", 2: "x"], after: [1: "b", 2: "x"])
        history.record(before: [3: "p"], after: [3: "q"])
        history.remap(id: 1) { "<" + $0 + ">" }
        XCTAssertEqual(history.undoSteps[0].before[1], "<a>")
        XCTAssertEqual(history.undoSteps[0].after[1], "<b>")
        XCTAssertEqual(history.undoSteps[0].before[2], "x", "other excerpts are left alone")
        history.forget(ids: [2])
        XCTAssertEqual(history.undoSteps.count, 1)
        XCTAssertEqual(history.undoSteps[0].ids, [3])
    }

    func testTheHistoryIsBounded() {
        var history = IDEMultiBufferUndoHistory()
        for index in 0..<(IDEMultiBufferUndoHistory.maximumSteps + 50) {
            history.record(before: [1: "\(index)"], after: [1: "\(index + 1)"])
        }
        XCTAssertEqual(history.undoSteps.count, IDEMultiBufferUndoHistory.maximumSteps)
        XCTAssertEqual(history.undoSteps.first?.before[1], "50")

        var heavy = IDEMultiBufferUndoHistory()
        let big = String(repeating: "x", count: 1_500_000)
        for _ in 0..<4 { heavy.record(before: [1: big], after: [1: big + "y"]) }
        XCTAssertLessThanOrEqual(heavy.undoSteps.reduce(0) { $0 + $1.unitCount }, IDEMultiBufferUndoHistory.maximumUnits + 3_000_002)
        XCTAssertLessThan(heavy.undoSteps.count, 4)
    }

    // MARK: - Session

    func testTypingBecomesStepsAndUndoPutsTheTextsBack() throws {
        let source = numbered(40)
        let session = makeSession(source)
        XCTAssertEqual(session.excerpts[0].text, "line 5\nline 6\nline 7\n")
        type(session, "line 6\n", "six\n")
        type(session, "line 5\n", "five\n")
        XCTAssertEqual(session.excerpts[0].text, "five\nsix\nline 7\n")
        XCTAssertTrue(session.undoHistory.canUndo)

        XCTAssertNotNil(session.undoEdit())
        XCTAssertEqual(session.excerpts[0].text, "line 5\nsix\nline 7\n")
        XCTAssertNotNil(session.undoEdit())
        XCTAssertEqual(session.excerpts[0].text, "line 5\nline 6\nline 7\n")
        XCTAssertFalse(session.isDirty)
        XCTAssertNil(session.undoEdit())
        XCTAssertNotNil(session.redoEdit())
        XCTAssertEqual(session.excerpts[0].text, "line 5\nsix\nline 7\n")
    }

    func testUndoSurvivesTheOtherExcerptsBeingRefreshed() throws {
        let source = numbered(40)
        let session = makeSession(source)
        type(session, "line 6\n", "six\n")
        // The file changed under another excerpt of it, and the one nobody edited follows the file.
        let changed = source.replacingOccurrences(of: "line 26\n", with: "LINE 26\n")
        XCTAssertTrue(session.refresh(fileA, source: changed))
        XCTAssertTrue(session.excerpts[1].text.contains("LINE 26"))
        XCTAssertTrue(session.excerpts[0].isDirty, "the edited excerpt keeps its edit")

        XCTAssertNotNil(session.undoEdit(), "the step is still valid")
        XCTAssertFalse(session.excerpts[0].isDirty)
        XCTAssertTrue(session.excerpts[1].text.contains("LINE 26"), "undo did not touch the other excerpt")
    }

    func testUndoSurvivesSavingAndMakesTheExcerptUnsavedAgain() throws {
        let source = numbered(40)
        let session = makeSession(source)
        type(session, "line 6\n", "six\n")
        let plan = session.planSave(of: fileA, source: source)
        session.didSave(plan)
        XCTAssertFalse(session.isDirty)
        XCTAssertNotNil(session.undoEdit())
        XCTAssertTrue(session.isDirty, "the saved text is no longer what the tab has")
        XCTAssertEqual(session.excerpts[0].text, "line 5\nline 6\nline 7\n")
    }

    func testUndoSurvivesGrowingTheExcerpt() throws {
        let source = numbered(40)
        let session = makeSession(source)
        type(session, "line 6\n", "six\n")
        XCTAssertTrue(session.expand(excerptAt: 0, up: 2, down: 2, source: source))
        XCTAssertEqual(session.excerpts[0].text, "line 3\nline 4\nline 5\nsix\nline 7\nline 8\nline 9\n")
        XCTAssertNotNil(session.undoEdit())
        XCTAssertEqual(session.excerpts[0].text, "line 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\n")
        XCTAssertNotNil(session.redoEdit())
        XCTAssertTrue(session.excerpts[0].text.contains("six"))
    }

    func testMergingExcerptsForgetsTheStepsInThem() throws {
        let source = numbered(40)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 12)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        type(session, "line 6\n", "six\n")
        XCTAssertTrue(session.undoHistory.canUndo)
        XCTAssertTrue(session.expand(excerptAt: 0, up: 0, down: 10, source: source))
        XCTAssertEqual(session.excerpts.count, 1)
        XCTAssertFalse(session.undoHistory.canUndo)
    }

    // MARK: - The viewer

    func testCommandZInTheViewerUndoesTypingAfterAReload() async throws {
        let source = numbered(40)
        let session = makeSession(source)
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.layoutSubtreeIfNeeded()

        let range = (viewer.textView.text as NSString).range(of: "line 6")
        XCTAssertNotEqual(range.location, NSNotFound)
        viewer.textView.replace(range, withText: "six")
        viewer.commitPendingEdits()
        XCTAssertTrue(session.excerpts[0].isDirty)

        // The text is laid out again (a live refresh does this), which empties the editor's own undo.
        viewer.reloadText()
        XCTAssertTrue(viewer.textView.text.contains("six"))
        XCTAssertTrue(viewer.textView.undoManager?.canUndo ?? false)

        viewer.textView.undoManager?.undo()
        XCTAssertFalse(viewer.textView.text.contains("six"))
        XCTAssertTrue(viewer.textView.text.contains("line 6"))
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(viewer.textView.undoManager?.canRedo ?? false)

        viewer.textView.undoManager?.redo()
        XCTAssertTrue(viewer.textView.text.contains("six"))
        XCTAssertTrue(session.excerpts[0].isDirty)
    }

    func testTypingJustBeforeUndoIsItsOwnStep() async throws {
        let session = makeSession(numbered(40))
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.layoutSubtreeIfNeeded()
        let range = (viewer.textView.text as NSString).range(of: "line 6")
        viewer.textView.replace(range, withText: "six")
        // No pause: the edit has not been read back when ⌘Z comes.
        XCTAssertTrue(session.hasPendingText)
        XCTAssertTrue(viewer.textView.undoManager?.canUndo ?? false)
        viewer.textView.undoManager?.undo()
        XCTAssertTrue(viewer.textView.text.contains("line 6"))
        XCTAssertFalse(session.isDirty)
    }
}
