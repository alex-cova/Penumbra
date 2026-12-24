import AppKit
import GitIntelligence
import Penumbra

/// The editor's context-menu entries for diffs and history. Diff tabs themselves are
/// `IDEDiffController` (`workspace.diffs`).
extension IDEWorkspace {
    /// Editor context-menu items: Compare with Clipboard, and for a file in the repository a
    /// Git submenu holding its diff, history, blame, rollback and web-link actions.
    func diffContextMenuItems(url: URL?) -> [NSMenuItem] {
        var items: [NSMenuItem] = [.separator()]
        items.append(IDEClosureMenuItem(title: "Compare with Clipboard") { [weak self] in
            self?.diffs.compareActiveFileWithClipboard()
        })
        guard let url, gitStatus.repositoryRelativePath(for: url.standardizedFileURL.path) != nil else {
            return items
        }
        let git = NSMenu(title: "Git")
        func add(_ title: String, _ action: @escaping (IDEWorkspace) -> Void) {
            git.addItem(IDEClosureMenuItem(title: title) { [weak self] in
                if let self { action(self) }
            })
        }
        add("Show Diff with HEAD") { $0.diffs.openWorkingTreeDiff(against: .head, title: "HEAD") }
        git.addItem(.separator())
        add("Show History for Selection") { $0.showSelectionHistory() }
        add("Show History for Method") { $0.showDeclarationHistory(.method) }
        add("Show History for Class") { $0.showDeclarationHistory(.type) }
        git.addItem(.separator())
        add(blame.isEnabled(for: url) ? "Close Annotations" : "Annotate with Git Blame") { $0.toggleGitBlame() }
        add("Roll Back Change at Caret") { $0.rollbackChangeAtCaret() }
        git.addItem(.separator())
        add("Open on Web") { $0.openActiveFileOnWeb() }
        add("Copy Web Link") { $0.openActiveFileOnWeb(copy: true) }
        let parent = NSMenuItem(title: "Git", action: nil, keyEquivalent: "")
        parent.submenu = git
        items.append(parent)
        return items
    }

    /// The Log narrowed to the commits that changed the selected lines (the caret's line when
    /// nothing is selected) of the active file.
    func showSelectionHistory() {
        let pane = workbench.activePane
        guard let document = pane.selectedDocument, document.contentKind == .text,
              let url = document.url?.standardizedFileURL,
              gitStatus.repositoryRelativePath(for: url.path) != nil else {
            showGitNotice("No Line History", "The active file is not in a Git repository.")
            return
        }
        let textView = host(for: pane.id).textView
        let range = textView.selectedRange
        let first = textView.textLocation(at: range.location)?.lineNumber ?? 0
        let lastOffset = range.length > 0 ? max(range.location, NSMaxRange(range) - 1) : range.location
        let last = textView.textLocation(at: lastOffset)?.lineNumber ?? first
        gitStatus.showLineHistory(path: url.path, startLine: first + 1, endLine: max(first, last) + 1)
        bottomTabs.showAndFocus(.sourceControl)
    }
}
