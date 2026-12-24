import AppKit
import Penumbra
import SwiftUI

/// The Git menu. Compare with Clipboard is in View.
struct IDEGitMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        if IDEGitPreferences.workspaceEnabled {
            Button(workspace?.gitWorkspace.isShown == true ? "Back to the Editor" : "Git Workspace", systemImage: "circle.hexagongrid",
                   action: { workspace?.gitWorkspace.toggle() })
                .menuShortcut(.gitWorkspace, in: preset)
                .disabled(!(workspace?.gitStatus.isRepository ?? false))
            Divider()
        }
        Button("Create Git Repository…", action: { workspace?.promptCreateRepository() })
            .disabled(!(workspace?.hasOpenProject ?? false) || (workspace?.gitStatus.isRepository ?? true))
        Button("Fetch", action: { workspace?.fetchProject() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Update Project (Pull)…", action: { workspace?.pullProject() })
            .menuShortcut(.gitPull, in: preset)
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Push…", action: { workspace?.pushProject() })
            .menuShortcut(.gitPush, in: preset)
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("New Branch…", action: { workspace?.promptNewBranch() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Checkout Tag or Revision…", action: { workspace?.promptCheckoutRevision() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("New Tag…", action: { workspace?.promptNewTag() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Delete Merged Branches…", action: { workspace?.gitStatus.requestDeleteMergedBranches() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("Stash Changes…", action: { workspace?.gitStatus.requestStashChanges() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Show Stashes…", action: { workspace?.showStashes() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("Show History for File", action: { workspace?.showFileHistory() })
            .menuShortcut(.gitFileHistory, in: preset)
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Show History for Method", action: { workspace?.showDeclarationHistory(.method) })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Show History for Class", action: { workspace?.showDeclarationHistory(.type) })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button(workspace?.isBlameShownForActiveFile == true ? "Close Annotations" : "Annotate with Git Blame", action: { workspace?.toggleGitBlame() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button(workspace?.showsChangedLines == true ? "Hide Changed Lines" : "Highlight Changed Lines", action: { workspace?.toggleChangedLines() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Roll Back Change at Caret", action: { workspace?.rollbackChangeAtCaret() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Discard Changes in File…", action: { workspace?.revertActiveFile() })
            .menuShortcut(.gitRevert, in: preset)
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Next Conflict", action: { workspace?.openNextConflict() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("Open File on Web", action: { workspace?.openActiveFileOnWeb() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Copy Web Link", action: { workspace?.openActiveFileOnWeb(copy: true) })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("Show Diff with HEAD", action: { workspace?.diffs.openWorkingTreeDiff(against: .head, title: "HEAD") })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Open Changes in Multibuffer", action: { workspace?.openChangesInMultiBuffer() })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Button("Open Staged Changes in Multibuffer", action: { workspace?.openChangesInMultiBuffer(scope: .staged) })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Menu("Compare with Branch") {
            ForEach(workspace?.gitStatus.branches ?? [], id: \.self) { branch in
                Button(branch, action: { workspace?.diffs.openWorkingTreeDiff(against: .ref(branch), title: branch) })
            }
        }
        .disabled(!(workspace?.gitStatus.isRepository ?? false))
        Divider()
        Button("Show Changes", action: { workspace?.sidebar.showAndFocusSidebarTab(.changes) })
            .disabled(!(workspace?.gitStatus.isRepository ?? false))
        IDEMenuContributions(menu: .git, ref: ref)
    }
}
