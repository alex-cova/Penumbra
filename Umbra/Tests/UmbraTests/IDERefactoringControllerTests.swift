import EditorIntelligence
import Penumbra
import XCTest
@testable import Umbra

/// The preview sheet's lifetime and what an applied edit refreshes, over a recording host.
/// Applying and undoing over real files is `IDERefactoringTransactionTests`.
@MainActor
final class IDERefactoringControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDERefactoringHost {
        let notifications = IDENotificationCenter()
        let localHistory = IDELocalHistoryRecorder()
        var activeEditingUndoManager: UndoManager?
        var refreshedDirectories: [Set<String>] = []
        var presentationRefreshes = 0
        var focuses = 0

        func historyRecordingApplier(named name: String, group: UUID) -> IDEWorkspaceEditApplier {
            fatalError("not asked by these tests")
        }
        func performActiveRefactoring(_ id: RefactoringID) {}
        func refreshProjectFiles(in directories: Set<String>) { refreshedDirectories.append(directories) }
        func refreshPresentation() { presentationRefreshes += 1 }
        func focusActiveEditor() { focuses += 1 }
    }

    private var host: FakeHost!
    private var refactorings: IDERefactoringController!

    override func setUp() async throws {
        host = FakeHost()
        refactorings = IDERefactoringController(workbench: EditorWorkbench())
        refactorings.attach(host: host)
    }

    func testDismissingThePreviewGivesTheEditorFocus() {
        refactorings.dismissPreview()

        XCTAssertNil(refactorings.preview)
        XCTAssertEqual(host.focuses, 1)
    }

    func testAnEditRefreshesTheFoldersItTouched() {
        var result = WorkspaceEditApplyResult()
        result.appliedFiles = [URL(fileURLWithPath: "/tmp/umbra-refactor/a/A.java")]
        result.deletedFiles = [URL(fileURLWithPath: "/tmp/umbra-refactor/b/B.java")]

        refactorings.refreshAfterEdit(result)

        XCTAssertEqual(host.refreshedDirectories, [["/tmp/umbra-refactor/a", "/tmp/umbra-refactor/b"]])
        XCTAssertEqual(host.presentationRefreshes, 1)
    }

    func testAnEditThatChangedNothingOnlyRefreshesTheTabs() {
        refactorings.refreshAfterEdit(WorkspaceEditApplyResult())

        XCTAssertTrue(host.refreshedDirectories.isEmpty)
        XCTAssertEqual(host.presentationRefreshes, 1)
    }

    func testCommandZStaysWithTheBufferWithoutARefactoring() {
        XCTAssertFalse(refactorings.commandZUndoes)
    }
}
