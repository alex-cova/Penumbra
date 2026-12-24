import EditorIntelligence
import Foundation
import Penumbra

/// Palette commands for the menu items that had none, so the Command Palette reaches the whole menu bar.
/// Each runs what its menu item runs, and does nothing where the menu item is disabled.
extension IDEWorkspace {
    func paletteMenuCommands() -> [EditorCommand] {
        paletteAppCommands() + paletteFileCommands() + paletteBookmarkCommands() + paletteBreakpointCommands()
            + paletteRepositoryCommands() + palettePaneCommands() + paletteSyntaxCommands()
    }

    private func paletteAppCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.settings", title: "Settings…", group: "Umbra") { [weak self] in self?.showSettings() },
            EditorCommand(id: "app.checkForUpdates", title: "Check for Updates…", group: "Umbra") { IDEAppUpdater.checkForUpdates(nil) },
            EditorCommand(id: "app.welcome", title: "Welcome Tour", group: "Umbra") { [weak self] in self?.showFirstRunGuide() },
            EditorCommand(id: "app.newWindow", title: "New Window", group: "Umbra") { IDEWindowRegistry.shared.openNewWindow() },
            EditorCommand(id: "app.newWindowTab", title: "New Window Tab", group: "Umbra") { IDEWindowRegistry.shared.openNewTab() }
        ]
    }

    private func paletteFileCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "file.new", title: "New File", group: "File", menu: .newFile) { [weak self] in self?.newFile() },
            EditorCommand(id: "file.open", title: "Open…", group: "File", menu: .openFile) { [weak self] in self?.openFile() },
            EditorCommand(id: "file.openFolder", title: "Open Folder…", group: "File", menu: .openFolder) { [weak self] in
                guard let self else {
                    return
                }
                IDEWindowRegistry.shared.chooseFolder(from: .window(self.windowID))
            },
            EditorCommand(id: "file.closeProject", title: "Close Project", group: "File") { [weak self] in self?.closeFolder() },
            EditorCommand(id: "file.save", title: "Save", group: "File", menu: .save) { [weak self] in Task { await self?.saveActiveDocument() } },
            EditorCommand(id: "file.saveAs", title: "Save As…", group: "File", menu: .saveAs) { [weak self] in
                Task { await self?.saveActiveDocumentAs() }
            },
            EditorCommand(id: "file.closeTab", title: "Close Tab", group: "File", menu: .closeTab) { [weak self] in self?.requestCloseActiveTab() },
            EditorCommand(id: "file.compareWithClipboard", title: "Compare with Clipboard", group: "File") { [weak self] in
                self?.diffs.compareActiveFileWithClipboard()
            }
        ]
    }

    private func paletteBookmarkCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "bookmarks.toggle", title: "Toggle Bookmark", group: "Go", menu: .toggleBookmark) { [weak self] in
                self?.toggleBookmarkAtCaret()
            },
            EditorCommand(id: "bookmarks.toggleMnemonic", title: "Toggle Bookmark with Mnemonic…", group: "Go",
                          menu: .toggleBookmarkWithMnemonic) { [weak self] in
                self?.assignBookmarkMnemonicAtCaret()
            },
            EditorCommand(id: "bookmarks.show", title: "Show Bookmarks…", group: "Go", menu: .showBookmarks) { [weak self] in
                guard let self, !self.bookmarks.isEmpty else {
                    return
                }
                self.showBookmarksList()
            },
            EditorCommand(id: "bookmarks.next", title: "Next Bookmark", group: "Go", menu: .nextBookmark) { [weak self] in
                self?.goToBookmark(forward: true)
            },
            EditorCommand(id: "bookmarks.previous", title: "Previous Bookmark", group: "Go", menu: .previousBookmark) { [weak self] in
                self?.goToBookmark(forward: false)
            }
        ]
    }

    private func paletteBreakpointCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.debug.toggleBreakpoint", title: "Debug: Toggle Breakpoint", group: "Run", menu: .toggleBreakpoint) { [weak self] in
                self?.toggleBreakpointAtCaret()
            },
            EditorCommand(id: "app.debug.viewBreakpoints", title: "Debug: View Breakpoints", group: "Run", menu: .viewBreakpoints) { [weak self] in
                self?.viewBreakpoints()
            },
            EditorCommand(id: "app.debug.muteBreakpoints", title: "Debug: Toggle Mute Breakpoints", group: "Run",
                          menu: .muteBreakpoints) { [weak self] in
                guard let debugger = self?.debugger else {
                    return
                }
                debugger.setBreakpointsMuted(!debugger.breakpointsMuted)
            },
            EditorCommand(id: "app.debug.runToCursor", title: "Debug: Run to Cursor", group: "Run", menu: .debugRunToCursor) { [weak self] in
                guard let debugger = self?.debugger, debugger.isStopped else {
                    return
                }
                debugger.runToCursor(force: false)
            },
            EditorCommand(id: "app.debug.showExecutionPoint", title: "Debug: Show Execution Point", group: "Run",
                          menu: .showExecutionPoint) { [weak self] in
                guard let debugger = self?.debugger, debugger.isStopped else {
                    return
                }
                debugger.showExecutionPoint()
            },
            EditorCommand(id: "app.debug.attach", title: "Debug: Attach to Process…", group: "Run") { [weak self] in
                self?.showAttachToProcess()
            },
            EditorCommand(id: "app.toggleDebug", title: "Toggle Debug", group: "View", menu: .toggleDebugTool) { [weak self] in
                self?.toggleDebugToolWindow()
            }
        ]
    }

    private func paletteRepositoryCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.git.clone", title: "Git: Clone Repository…", group: "Git") { [weak self] in self?.promptClone() },
            EditorCommand(id: "app.git.create", title: "Git: Create Git Repository…", group: "Git") { [weak self] in
                self?.promptCreateRepository()
            },
            repositoryCommand(id: "app.git.fetch", title: "Git: Fetch") { $0.fetchProject() },
            repositoryCommand(id: "app.git.newBranch", title: "Git: New Branch…") { $0.promptNewBranch() },
            repositoryCommand(id: "app.git.newTag", title: "Git: New Tag…") { $0.promptNewTag() },
            repositoryCommand(id: "app.git.checkoutRevision", title: "Git: Checkout Tag or Revision…") { $0.promptCheckoutRevision() },
            repositoryCommand(id: "app.git.deleteMerged", title: "Git: Delete Merged Branches…") { $0.gitStatus.requestDeleteMergedBranches() },
            repositoryCommand(id: "app.git.stash", title: "Git: Stash Changes…") { $0.gitStatus.requestStashChanges() },
            repositoryCommand(id: "app.git.unstash", title: "Git: Show Stashes…") { $0.showStashes() },
            repositoryCommand(id: "app.git.rollbackChange", title: "Git: Roll Back Change at Caret") { $0.rollbackChangeAtCaret() },
            repositoryCommand(id: "app.git.toggleChangedLines", title: "Git: Toggle Changed Lines") { $0.toggleChangedLines() },
            repositoryCommand(id: "app.git.diffWithHead", title: "Git: Show Diff with HEAD") { workspace in
                workspace.diffs.openWorkingTreeDiff(against: .head, title: "HEAD")
            },
            repositoryCommand(id: "app.git.openOnWeb", title: "Git: Open File on Web") { $0.openActiveFileOnWeb() },
            repositoryCommand(id: "app.git.copyWebLink", title: "Git: Copy Web Link") { $0.openActiveFileOnWeb(copy: true) }
        ]
    }

    /// A Git command that waits for a repository, as its menu item does.
    private func repositoryCommand(
        id: String, title: String, action: @escaping @MainActor @Sendable (IDEWorkspace) -> Void
    ) -> EditorCommand {
        EditorCommand(id: id, title: title, group: "Git") { [weak self] in
            guard let self, self.gitStatus.isRepository else {
                return
            }
            action(self)
        }
    }

    private func palettePaneCommands() -> [EditorCommand] {
        let directions: [(name: String, edge: IDETerminalTiling.Edge)] = [
            ("Left", .leading), ("Right", .trailing), ("Up", .top), ("Down", .bottom)
        ]
        return [
            EditorCommand(id: "app.view.closeSplit", title: "Close Editor Group", group: "View") { [weak self] in
                self?.tabs.closeActivePane()
            }
        ] + directions.map { direction in
            EditorCommand(id: "app.terminal.focus\(direction.name)", title: "Terminal: Focus Pane \(direction.name)", group: "View") { [weak self] in
                self?.terminal.focusTerminalPane(toward: direction.edge)
            }
        }
    }

    /// Set Syntax, which the menu and the status bar offer as a submenu.
    private func paletteSyntaxCommands() -> [EditorCommand] {
        IDELanguageSupport.selectableSyntaxes.map { option in
            EditorCommand(id: "app.syntax.\(option.id ?? "plain")", title: "Set Syntax: \(option.displayName)", group: "View") { [weak self] in
                self?.setLanguage(identifier: option.id)
            }
        }
    }
}
