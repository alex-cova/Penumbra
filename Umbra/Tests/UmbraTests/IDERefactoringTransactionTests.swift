import AppKit
import EditorIntelligence
import Foundation
import Penumbra
import XCTest

@testable import Umbra

/// A refactoring as one step: the pure record (inverse edit, conflicts) and the window that applies, undoes and redoes it.
@MainActor
final class IDERefactoringTransactionTests: XCTestCase {
    // MARK: The pure record

    private func apply(_ edit: TextEdit, to text: String) -> String {
        (text as NSString).replacingCharacters(
            in: NSRange(location: edit.range.start.utf16Offset, length: edit.range.end.utf16Offset - edit.range.start.utf16Offset),
            with: edit.replacement)
    }

    func testTheReplacementIsTheSpanBetweenTheCommonPrefixAndSuffix() throws {
        let edit = try XCTUnwrap(IDERefactoringTransaction.replacement(from: "abcdef", to: "abXYef"))
        XCTAssertEqual(edit.range.start.utf16Offset, 2)
        XCTAssertEqual(edit.range.end.utf16Offset, 4)
        XCTAssertEqual(edit.replacement, "XY")
        XCTAssertNil(IDERefactoringTransaction.replacement(from: "same", to: "same"))
    }

    func testTheReplacementCarriesLineAndColumn() throws {
        let old = "one\ntwo\nthree\n"
        let new = "one\ntwo\nthrow\n"
        let edit = try XCTUnwrap(IDERefactoringTransaction.replacement(from: old, to: new))
        XCTAssertEqual(edit.range.start.line, 2)
        XCTAssertEqual(edit.range.start.column, 3, "\"three\" and \"throw\" share `thr`")
        XCTAssertEqual(apply(edit, to: old), new)
    }

    func testTheReplacementNeverSplitsASurrogatePair() throws {
        // U+1F600 and U+1F601 share their first UTF-16 unit.
        let old = "a\u{1F600}b"
        let new = "a\u{1F601}b"
        let edit = try XCTUnwrap(IDERefactoringTransaction.replacement(from: old, to: new))
        XCTAssertEqual(apply(edit, to: old), new)
        XCTAssertEqual(edit.replacement, "\u{1F601}")
        for (a, b) in [("", "x"), ("x", ""), ("\u{1F600}", ""), ("ab", "ba"), ("é\u{1F600}", "e\u{1F600}")] {
            let each = try XCTUnwrap(IDERefactoringTransaction.replacement(from: a, to: b))
            XCTAssertEqual(apply(each, to: a), b, "\(a.debugDescription) to \(b.debugDescription)")
        }
    }

    private let root = URL(fileURLWithPath: "/proj")
    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    private var transaction: IDERefactoringTransaction {
        IDERefactoringTransaction(name: "Rename", changes: [
            .init(original: url("A.java"), current: url("B.java"), before: "class A {}", after: "class B {}", kind: .edited),
            .init(original: url("Use.java"), current: url("Use.java"), before: "A a;", after: "B a;", kind: .edited),
            .init(original: url("New.java"), current: url("New.java"), before: nil, after: "class New {}", kind: .created),
            .init(original: url("Old.java"), current: url("Old.java"), before: "class Old {}", after: nil, kind: .deleted),
        ])
    }

    func testUndoingRewritesAtTheCurrentPlaceThenMovesBackThenRemovesAndRestores() throws {
        let edit = transaction.edit(.undo)
        XCTAssertEqual(edit.title, "Undo Rename")
        let rewritten = try XCTUnwrap(edit.changes[url("B.java")]?.first)
        XCTAssertEqual(apply(rewritten, to: "class B {}"), "class A {}", "the edit addresses the file where it is now")
        XCTAssertEqual(apply(try XCTUnwrap(edit.changes[url("Use.java")]?.first), to: "B a;"), "A a;")
        XCTAssertEqual(edit.fileRenames.map { [$0.from, $0.to] }, [[url("B.java"), url("A.java")]])
        XCTAssertEqual(edit.fileDeletions, [url("New.java")])
        XCTAssertEqual(edit.fileCreations.map(\.url), [url("Old.java")])
        XCTAssertEqual(edit.fileCreations.first?.contents, "class Old {}")
    }

    func testRedoingIsTheMirrorImage() throws {
        let edit = transaction.edit(.redo)
        XCTAssertEqual(edit.title, "Redo Rename")
        let rewritten = try XCTUnwrap(edit.changes[url("A.java")]?.first)
        XCTAssertEqual(apply(rewritten, to: "class A {}"), "class B {}", "redo edits the file where it was, then renames it")
        XCTAssertEqual(edit.fileRenames.map { [$0.from, $0.to] }, [[url("A.java"), url("B.java")]])
        XCTAssertEqual(edit.fileCreations.map(\.url), [url("New.java")])
        XCTAssertEqual(edit.fileDeletions, [url("Old.java")])
    }

    func testAFileOnlyRenamedHasNoTextEdit() {
        let moved = IDERefactoringTransaction(name: "Move", changes: [
            .init(original: url("a/X.java"), current: url("b/X.java"), before: nil, after: nil, kind: .edited),
        ])
        let edit = moved.edit(.undo)
        XCTAssertTrue(edit.changes.isEmpty)
        XCTAssertEqual(edit.fileRenames.map { [$0.from, $0.to] }, [[url("b/X.java"), url("a/X.java")]])
    }

    func testSkippingLeavesAChangeOutOfTheEdit() {
        let edit = transaction.edit(.undo, skipping: [1, 2])
        XCTAssertNil(edit.changes[url("Use.java")])
        XCTAssertTrue(edit.fileDeletions.isEmpty)
        XCTAssertNotNil(edit.changes[url("B.java")])
    }

    private func state(_ files: [String: String?]) -> (URL) -> IDERefactoringTransaction.FileState {
        { target in
            let name = target.lastPathComponent
            guard let entry = files[name] else { return .init(exists: false, text: nil) }
            return .init(exists: true, text: entry)
        }
    }

    func testNothingIsInTheWayWhenTheFilesAreAsTheRefactoringLeftThem() {
        let found = state(["B.java": "class B {}", "Use.java": "B a;", "New.java": "class New {}"])
        XCTAssertEqual(transaction.conflicts(.undo, state: found), [])
    }

    func testEachWayAFileCanHaveChangedIsAConflict() {
        // Edited since: B.java differs. In the way: A.java exists again. New.java edited. Old.java recreated.
        let found = state(["B.java": "class B { int x; }", "A.java": "x", "Use.java": "B a;", "New.java": "edited", "Old.java": "new"])
        XCTAssertEqual(transaction.conflicts(.undo, state: found), [0, 2, 3])
        // A file that is gone cannot be put back by an edit.
        XCTAssertEqual(transaction.conflicts(.undo, state: state(["Use.java": "B a;"])).first, 0)
    }

    func testAFileAlreadyGoneWhereItShouldBeDeletedIsNotAConflict() {
        let found = state(["B.java": "class B {}", "Use.java": "B a;"])
        XCTAssertEqual(transaction.conflicts(.undo, state: found), [], "New.java is already gone")
    }

    func testRedoExpectsTheFilesAsTheyWereBefore() {
        let found = state(["A.java": "class A {}", "Use.java": "A a;", "Old.java": "class Old {}"])
        XCTAssertEqual(transaction.conflicts(.redo, state: found), [])
        let changed = state(["A.java": "class A {}", "Use.java": "A a;", "Old.java": "different", "New.java": "x"])
        XCTAssertEqual(transaction.conflicts(.redo, state: changed), [2, 3])
    }

    func testTouchedPathsAndSize() {
        XCTAssertTrue(transaction.touches(url("A.java")))
        XCTAssertTrue(transaction.touches(url("B.java")))
        XCTAssertFalse(transaction.touches(url("Other.java")))
        XCTAssertGreaterThan(transaction.storedSize, 0)
    }

    func testTheHistoryIsCappedAndANewRefactoringClearsRedo() {
        let history = IDERefactoringHistory()
        for number in 0..<25 { history.record(IDERefactoringTransaction(name: "R\(number)", changes: [])) }
        XCTAssertEqual(history.undoStack.count, IDERefactoringHistory.capacity)
        XCTAssertEqual(history.undoStack.first?.name, "R5", "the oldest are dropped")
        XCTAssertEqual(history.undoTitle, "Undo R24")
        history.finish(.undo)
        XCTAssertEqual(history.redoTitle, "Redo R24")
        history.record(IDERefactoringTransaction(name: "Next", changes: []))
        XCTAssertNil(history.redoTitle, "a new refactoring ends the redo line")
        history.finish(.redo)
        XCTAssertEqual(history.undoTitle, "Undo Next")
    }

    // MARK: The window

    private var base: URL!
    private var project: URL!
    private var workspace: IDEWorkspace!

    private func makeWorkspace() throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        base = FileManager.default.temporaryDirectory.appendingPathComponent("refactor-undo-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        project = base.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        workspace = IDEWorkspace()
        workspace.project.setRoot(project)
        workspace.bootstrap()
    }

    override func tearDown() async throws {
        workspace?.teardown()
        workspace = nil
        IDEWorkspace.isSessionPersistenceEnabled = true
        if let base { try? FileManager.default.removeItem(at: base) }
        base = nil
    }

    private func write(_ text: String, _ path: String) throws {
        let target = project.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: target, atomically: true, encoding: .utf8)
    }

    private func disk(_ path: String) -> String? { try? String(contentsOf: project.appendingPathComponent(path), encoding: .utf8) }
    private func file(_ path: String) -> URL { project.appendingPathComponent(path) }

    /// Replaces the character at `offset` (one line) of `url`.
    private func swap(_ url: URL, at offset: Int, length: Int = 1, with text: String) -> (URL, [TextEdit]) {
        let position = { (offset: Int) in TextPosition(line: 0, column: offset, utf16Offset: offset) }
        return (url, [TextEdit(range: EditorIntelligence.TextRange(start: position(offset), end: position(offset + length)), replacement: text)])
    }

    private func eventually(_ message: String, seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), message)
    }

    func testARefactoringOnClosedFilesIsUndoneAndRedoneAsOne() async throws {
        try makeWorkspace()
        try write("class A {}\n", "src/A.java")
        try write("A a;\n", "src/Use.java")
        try write("class Old {}\n", "src/Old.java")
        let a = file("src/A.java"), use = file("src/Use.java"), old = file("src/Old.java")
        let first = swap(a, at: 6, with: "Bee"), second = swap(use, at: 0, with: "Bee")
        let edit = WorkspaceEdit(
            changes: [first.0: first.1, second.0: second.1], fileRenames: [(a, file("src/Bee.java"))], fileDeletions: [old],
            fileCreations: [(file("src/New.java"), "class New {}\n")], title: "Rename")
        let result = await workspace.refactorings.apply(edit)
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(disk("src/Bee.java"), "class Bee {}\n")
        XCTAssertNil(disk("src/A.java"))
        XCTAssertEqual(disk("src/Use.java"), "Bee a;\n")
        XCTAssertEqual(disk("src/New.java"), "class New {}\n")
        XCTAssertNil(disk("src/Old.java"))
        XCTAssertEqual(workspace.refactorings.history.undoTitle, "Undo Rename")

        let undone = await workspace.refactorings.undoRefactoring()
        XCTAssertTrue(undone)
        XCTAssertEqual(disk("src/A.java"), "class A {}\n")
        XCTAssertNil(disk("src/Bee.java"), "the renamed file is back under its old name")
        XCTAssertEqual(disk("src/Use.java"), "A a;\n")
        XCTAssertNil(disk("src/New.java"), "the created file is gone")
        XCTAssertEqual(disk("src/Old.java"), "class Old {}\n", "the deleted file is back")
        XCTAssertNil(workspace.refactorings.history.undoTitle)
        XCTAssertEqual(workspace.refactorings.history.redoTitle, "Redo Rename")

        let redone = await workspace.refactorings.redoRefactoring()
        XCTAssertTrue(redone)
        XCTAssertEqual(disk("src/Bee.java"), "class Bee {}\n")
        XCTAssertEqual(disk("src/Use.java"), "Bee a;\n")
        XCTAssertEqual(disk("src/New.java"), "class New {}\n")
        XCTAssertNil(disk("src/Old.java"))
        XCTAssertNil(disk("src/A.java"))
    }

    func testAnOpenBufferAndAClosedFileGoBackTogether() async throws {
        try makeWorkspace()
        try write("class A {}\n", "src/A.java")
        try write("A a;\n", "src/Use.java")
        let a = file("src/A.java")
        await workspace.openDocument(from: a)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("the editor never showed the file") { host.textView.text == "class A {}\n" }

        let first = swap(a, at: 6, with: "Bee"), second = swap(file("src/Use.java"), at: 0, with: "Bee")
        let result = await workspace.refactorings.apply(WorkspaceEdit(changes: [first.0: first.1, second.0: second.1], title: "Rename"))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(host.textView.text, "class Bee {}\n", "the open file changed in its buffer")
        XCTAssertEqual(disk("src/Use.java"), "Bee a;\n")
        XCTAssertEqual(host.textView.undoManager?.undoActionName, "Rename", "the buffer's undo step is named for the refactoring")
        XCTAssertTrue(workspace.refactorings.commandZUndoes, "⌘Z would take the whole refactoring back")

        let undone = await workspace.refactorings.undoRefactoring()
        XCTAssertTrue(undone)
        XCTAssertEqual(host.textView.text, "class A {}\n")
        XCTAssertEqual(disk("src/Use.java"), "A a;\n")
        XCTAssertFalse(workspace.refactorings.commandZUndoes, "nothing left to take back")
    }

    func testTypingAfterARefactoringIsUndoneFirst() async throws {
        try makeWorkspace()
        try write("class A {}\n", "src/A.java")
        let a = file("src/A.java")
        await workspace.openDocument(from: a)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("the editor never showed the file") { host.textView.text == "class A {}\n" }
        let change = swap(a, at: 6, with: "Bee")
        _ = await workspace.refactorings.apply(WorkspaceEdit(changes: [change.0: change.1], title: "Rename"))
        XCTAssertTrue(workspace.refactorings.commandZUndoes)
        host.textView.replace(NSRange(location: 0, length: 0), withText: "// typed\n")
        XCTAssertFalse(workspace.refactorings.commandZUndoes, "the user's typing is the newest step: ⌘Z undoes that first")
        XCTAssertEqual(workspace.refactorings.history.undoTitle, "Undo Rename", "the refactoring is still on the menu")
    }

    func testFilesEditedSinceAreAskedAboutAndCanBeLeftAlone() async throws {
        try makeWorkspace()
        try write("class A {}\n", "src/A.java")
        try write("A a;\n", "src/Use.java")
        let first = swap(file("src/A.java"), at: 6, with: "Bee"), second = swap(file("src/Use.java"), at: 0, with: "Bee")
        _ = await workspace.refactorings.apply(WorkspaceEdit(changes: [first.0: first.1, second.0: second.1], title: "Rename"))
        try write("Bee a; // mine\n", "src/Use.java")

        var asked: [String] = []
        workspace.refactorings.history.conflictResolver = { name, files in
            asked = files
            XCTAssertEqual(name, "Rename")
            return .cancel
        }
        let cancelled = await workspace.refactorings.undoRefactoring()
        XCTAssertFalse(cancelled)
        XCTAssertEqual(asked, ["src/Use.java"])
        XCTAssertEqual(disk("src/A.java"), "class Bee {}\n", "cancelling changes nothing")
        XCTAssertEqual(workspace.refactorings.history.undoTitle, "Undo Rename", "and the refactoring stays undoable")

        workspace.refactorings.history.conflictResolver = { _, _ in .skipThose }
        let partial = await workspace.refactorings.undoRefactoring()
        XCTAssertTrue(partial)
        XCTAssertEqual(disk("src/A.java"), "class A {}\n")
        XCTAssertEqual(disk("src/Use.java"), "Bee a; // mine\n", "the file the user changed is left as it is")
    }

    func testANewRefactoringEndsTheRedoLine() async throws {
        try makeWorkspace()
        try write("class A {}\n", "src/A.java")
        let a = file("src/A.java")
        let first = swap(a, at: 6, with: "Bee")
        _ = await workspace.refactorings.apply(WorkspaceEdit(changes: [first.0: first.1], title: "Rename"))
        _ = await workspace.refactorings.undoRefactoring()
        XCTAssertNotNil(workspace.refactorings.history.redoTitle)
        let second = swap(a, at: 6, with: "Cee")
        _ = await workspace.refactorings.apply(WorkspaceEdit(changes: [second.0: second.1], title: "Change Method Signature"))
        XCTAssertNil(workspace.refactorings.history.redoTitle)
        XCTAssertEqual(workspace.refactorings.history.undoTitle, "Undo Change Method Signature")
    }

    func testAnEditThatFailsEntirelyIsNotRecorded() async throws {
        try makeWorkspace()
        let missing = swap(file("src/Missing.java"), at: 0, with: "x")
        let result = await workspace.refactorings.apply(WorkspaceEdit(changes: [missing.0: missing.1], title: "Rename"))
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertNil(workspace.refactorings.history.undoTitle)
    }
}
