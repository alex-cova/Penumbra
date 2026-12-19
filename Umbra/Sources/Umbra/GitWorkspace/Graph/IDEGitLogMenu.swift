import AppKit
import GitIntelligence

/// The Log's context menu for the workspace's list. It is the History tab's menu (`IDESourceControlPanel`)
/// over this list's rows: the same `IDEGitStatusModel` actions, with the selection and the parent/child
/// lookups taken from the workspace's own store, which can hold commits the History tab has not loaded.
@MainActor
enum IDEGitLogMenu {
    static func menu(
        ids: Set<String>, clicked: String,
        controller: IDEGitWorkspaceController, gitStatus: IDEGitStatusModel
    ) -> NSMenu? {
        let store = controller.history
        guard let clickedIndex = store.index(of: clicked), let clickedRow = store.row(at: clickedIndex),
              let clickedCommit = clickedRow.commit else { return nil }
        // Oldest first: the order cherry-pick and rebase need.
        let targets: [IDEGitCommit] = ids
            .compactMap { id in store.index(of: id).flatMap { index in store.row(at: index)?.commit.map { (index, $0) } } }
            .sorted { $0.0 > $1.0 }
            .map { IDEGitCommit($0.1, graph: nil) }
        guard !targets.isEmpty else { return nil }
        let commit = IDEGitCommit(clickedCommit, graph: nil)
        let single = targets.count == 1
        let isHead = clicked == store.headHash
        let hashes = targets.map(\.hash)
        let menu = NSMenu()

        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = IDEClosureMenuItem(title: title, handler: action)
            item.isEnabled = enabled
            menu.addItem(item)
        }

        func addBranchSubmenu(_ title: String, branches: [String], enabled: Bool, _ action: @escaping (String) -> Void) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for branch in branches {
                submenu.addItem(IDEClosureMenuItem(title: branch) { action(branch) })
            }
            item.submenu = submenu
            item.isEnabled = enabled
            menu.addItem(item)
        }

        add("Copy Revision") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hashes.joined(separator: "\n"), forType: .string)
        }
        menu.addItem(.separator())
        add("Checkout Revision", enabled: single) { gitStatus.checkoutCommit(commit.hash) }
        menu.addItem(.separator())
        add(single ? "Cherry-Pick" : "Cherry-Pick \(targets.count) Commits", enabled: !(isHead && single)) { gitStatus.cherryPick(hashes) }
        add(single ? "Revert Commit" : "Revert \(targets.count) Commits") { gitStatus.revertCommits(hashes) }
        // The same operations as dragging this commit on a branch, or a branch on this commit.
        let others = gitStatus.localBranches.filter { $0 != gitStatus.currentBranch }
        addBranchSubmenu("Cherry-Pick onto", branches: others, enabled: single && !others.isEmpty) { branch in
            gitStatus.begin(.cherryPick(commit: commit.hash, onto: branch))
        }
        let movable = gitStatus.localBranches.filter { $0 != gitStatus.currentBranch }
        addBranchSubmenu("Move Branch Here", branches: movable, enabled: single && !movable.isEmpty) { branch in
            gitStatus.begin(.moveBranch(branch, to: commit.hash))
        }
        menu.addItem(.separator())
        add("New Branch from Here…", enabled: single) { gitStatus.requestNewBranch(from: commit) }
        add("New Tag Here…", enabled: single) { gitStatus.requestNewTag(at: commit) }
        menu.addItem(.separator())
        add("Reset Current Branch to Here…", enabled: single) { gitStatus.requestReset(to: commit) }
        add("Undo Commit", enabled: isHead && single) { gitStatus.undoLastCommit() }
        add("Edit Commit Message…", enabled: single) { gitStatus.requestEditMessage(of: commit) }
        add("Squash \(targets.count) Commits…", enabled: targets.count >= 2) { gitStatus.requestSquash(targets) }
        add("Fixup Into Parent", enabled: single && commit.parents.count == 1) { gitStatus.fixupIntoParent(commit) }
        add(single ? "Drop Commit…" : "Drop \(targets.count) Commits…") { gitStatus.requestDrop(targets) }
        add("Interactively Rebase from Here…", enabled: single) { gitStatus.requestInteractiveRebase(from: commit) }
        menu.addItem(.separator())
        add("Push All up to Here…", enabled: single) { gitStatus.requestPush(upTo: commit) }
        add("Open on Web", enabled: single) { controller.openCommitOnWeb(commit.hash, copy: false) }
        add("Copy Web Link", enabled: single) { controller.openCommitOnWeb(commit.hash, copy: true) }
        // A parent that is not loaded is loaded on demand; a child is only known once it is.
        add("Go to Parent", enabled: single && !commit.parents.isEmpty) {
            if let parent = commit.parents.first { controller.reveal(parent) }
        }
        add("Go to Child", enabled: single && store.child(of: commit.hash) != nil) {
            if let child = store.child(of: commit.hash) { controller.reveal(child) }
        }
        return menu
    }
}
