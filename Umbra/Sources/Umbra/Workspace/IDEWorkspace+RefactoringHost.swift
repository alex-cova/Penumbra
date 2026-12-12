import EditorIntelligence
import Foundation
import Penumbra

/// The window as `IDERefactoringController` sees it, and the editor's ⌘Z / ⇧⌘Z. Window glue only;
/// refactorings are in `Workspace/IDERefactoringController.swift`.
extension IDEWorkspace: IDERefactoringHost {
    func performActiveRefactoring(_ id: RefactoringID) {
        _ = host(for: workbench.activePane.id).intelligenceController?.performRefactoring(id)
    }

    var activeEditingUndoManager: UndoManager? { activeEditingTextView.undoManager }

    func refreshProjectFiles(in directories: Set<String>) {
        Task {
            await project.refresh(directories: directories)
            gitStatus.refresh()
        }
    }
}
