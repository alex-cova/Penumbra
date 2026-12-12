import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI

/// `undo:` and `redo:` are what Edit menus send down the responder chain. AppKit no longer
/// declares them on `NSResponder` (`TextInputView` provides them). This type only exists so
/// those selectors can be formed; nothing sends the actions to it.
private final class IDEEditMenuAction: NSObject {
    @objc(undo:) func undo(_ sender: Any?) {}
    @objc(redo:) func redo(_ sender: Any?) {}
}

/// The menu bar, laid out like IntelliJ IDEA's: Umbra, File, Edit, View, Navigate, Code, Refactor, Build,
/// Run, Tools, Git, Window and Help. A language has no menu of its own: its items are contributions
/// placed in these (`IDELanguageModule.menuItems(for:)`, shown by `IDEMenuContributions`).
///
/// Every item acts on the focused window's workspace (`IDEWorkspace` is published per window with
/// `focusedSceneValue`); with no window focused the items are disabled or absent, except New Window.
/// Each menu is a view of its own in this folder, built from the window's `IDEWorkspaceRef`.
struct IDEAppCommands: Commands {
    @FocusedValue(\.ideWorkspace) private var focused
    @Environment(\.openWindow) private var openWindow

    /// Resolved when read. Closures below capture `self`, which holds only the weak handle.
    private var workspace: IDEWorkspace? { focused?.workspace }

    var body: some Commands {
        // `CommandsBuilder` only takes 10 children on older SDKs (Xcode 26.3 in CI); group to stay under.
        Group {
            CommandGroup(replacing: .appInfo) {
                Button("About Umbra") { IDEAbout.show() }
                Button("Check for Updates…") { IDEAppUpdater.checkForUpdates(nil) }
                    .disabled(!IDEAppUpdater.canCheckForUpdates)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", systemImage: "gearshape") {
                    IDESettingsPresentation.shared.setOpenWindowAction { openWindow(id: "settings") }
                    IDESettingsPresentation.shared.open(from: workspace ?? IDEWindowRegistry.shared.activeWorkspace)
                }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                IDEFileMenu(ref: focused, openNewWindow: { openWindow(id: "main") })
            }

            // SwiftUI's default Undo/Redo items call the environment undo manager, which is
            // not the editor's `TimedUndoManager`, and their ⌘Z / ⌘⇧Z equivalents consume the
            // key before `TextInputView` sees it. Send the actions down the responder chain
            // so the focused editor (or a focused text field) uses its own stack.
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    // A refactoring that was the last thing done in this buffer is taken back whole (every file it
                    // touched), not one buffer's share of it.
                    if workspace?.refactorings.commandZUndoes == true {
                        Task { await workspace?.refactorings.undoRefactoring() }
                    } else if !NSApp.sendAction(#selector(IDEEditMenuAction.undo(_:)), to: nil, from: nil) {
                        workspace?.undoActiveEditor()
                    }
                }
                .keyboardShortcut("z", modifiers: .command)
                Button("Redo") {
                    if !NSApp.sendAction(#selector(IDEEditMenuAction.redo(_:)), to: nil, from: nil) {
                        workspace?.redoActiveEditor()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                Divider()
                // A pane's undo stack is cleared when its tab changes and never held the files that were closed, so
                // these are the reliable way back from a refactoring.
                Button(workspace?.refactorings.history.undoTitle ?? "Undo Refactoring") {
                    Task { await workspace?.refactorings.undoRefactoring() }
                }
                .disabled(workspace?.refactorings.history.undoTitle == nil)
                Button(workspace?.refactorings.history.redoTitle ?? "Redo Refactoring") {
                    Task { await workspace?.refactorings.redoRefactoring() }
                }
                .disabled(workspace?.refactorings.history.redoTitle == nil)
            }

            CommandGroup(after: .pasteboard) {
                if let focused {
                    IDEEditMenu(ref: focused)
                }
            }

            // View is the system's own menu: a `CommandMenu("View")` does not merge into it and the bar
            // would show two. Umbra's items go in front of the system's toolbar and full-screen items.
            CommandGroup(before: .toolbar) {
                if let focused {
                    IDEViewMenu(ref: focused)
                    Divider()
                }
            }

            CommandGroup(before: .windowArrangement) {
                if let focused {
                    IDEWindowMenu(ref: focused)
                }
            }

            CommandGroup(replacing: .help) {
                IDEHelpMenu(ref: focused)
            }
        }

        // SwiftUI puts custom menus between View and Window in the order they are declared, which is the
        // order of IntelliJ's bar.
        CommandMenu("Navigate") {
            if let focused { IDENavigateMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Code") {
            if let focused { IDECodeMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Refactor") {
            if let focused { IDERefactorMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Build") {
            if let focused { IDEBuildMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Run") {
            if let focused { IDERunMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Tools") {
            if let focused { IDEToolsMenu(ref: focused) } else { IDENoWindowCommand() }
        }

        CommandMenu("Git") {
            if let focused { IDEGitMenu(ref: focused) } else { IDENoWindowCommand() }
        }
    }
}

/// Shown in a menu while no window is focused.
struct IDENoWindowCommand: View {
    var body: some View {
        Button("No Open Window") {}
            .disabled(true)
    }
}

/// The items language modules placed in `menu` (`IDELanguageModule.menuItems(for:)`), with a divider
/// before them when there are any. Built from the window's handle, never the workspace: menu items
/// outlive their window.
struct IDEMenuContributions: View {
    let menu: IDEMenuBarMenu
    let ref: IDEWorkspaceRef
    var leadingDivider = true

    /// Resolved when read, never stored.
    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        let contributions = workspace?.menuContributions(for: menu) ?? []
        if !contributions.isEmpty {
            if leadingDivider { Divider() }
            ForEach(contributions) { contribution in
                contribution.content(ref)
            }
        }
    }
}
