import AppKit
import Penumbra
import SwiftUI

/// The Navigate menu: the ways to move around the code, files and history, in IntelliJ's order.
/// Most items run an editor action, so the key shown is the one the preset's `Keymap` binds.
struct IDENavigateMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Group {
            Button("Go to File…", action: { workspace?.palette.showQuickOpen() })
                .menuShortcut(.goToFile, in: preset)
            Button("Go to Symbol…", action: { workspace?.palette.showGoToSymbol() })
                .menuShortcut(.goToSymbol, in: preset)
            Button("Go to Package…", action: { workspace?.palette.showGoToPackage() })
            Button("Go to Tool Window…", action: { workspace?.palette.showToolWindows() })
            Button("File Structure…", action: { workspace?.palette.showFileStructure() })
                .menuShortcut(.fileStructure, in: preset)
            Button("Go to Line…", action: { workspace?.palette.showGoToLine() })
                .menuShortcut(.goToLine, in: preset)
        }
        Divider()
        Group {
            Button("Back") { workspace?.performEditorAction(.navigateBack) }
                .menuShortcut(.navigateBack, in: preset)
            Button("Forward") { workspace?.performEditorAction(.navigateForward) }
                .menuShortcut(.navigateForward, in: preset)
            Button("Last Edit Location") { workspace?.performEditorAction(.lastEditLocation) }
            Button("Recent Locations…", action: { workspace?.palette.showRecentLocations() })
                .menuShortcut(.recentLocations, in: preset)
        }
        Divider()
        Group {
            Button("Declaration") { workspace?.performEditorAction(.goToDefinition) }
            Button("Implementation") { workspace?.performEditorAction(.goToImplementation) }
            // The key was on the Java menu's "Go to Type Declaration", which this item replaces.
            Button("Type Declaration") { workspace?.performEditorAction(.goToTypeDefinition) }
                .menuShortcut(.goToTypeDefinition, in: preset)
            Button("Super Method") { workspace?.performEditorAction(.goToSuperMethod) }
            Button("Show Siblings") { workspace?.performEditorAction(.showSiblings) }
            Button("Find Usages") { workspace?.performEditorAction(.findUsages) }
        }
        Divider()
        Group {
            Button("Type Hierarchy") { workspace?.performEditorAction(.typeHierarchy) }
            Button("Method Hierarchy") { workspace?.performEditorAction(.methodHierarchy) }
            Button("Call Hierarchy") { workspace?.performEditorAction(.callHierarchy) }
        }
        Divider()
        Group {
            Button("Next Method") { workspace?.performEditorAction(.nextMethod) }
            Button("Previous Method") { workspace?.performEditorAction(.previousMethod) }
            Button("Next Change") { workspace?.performEditorAction(.nextChange) }
            Button("Previous Change") { workspace?.performEditorAction(.previousChange) }
            Button("Next Problem") { workspace?.goToProblem(forward: true) }
                .menuShortcut(.nextProblem, in: preset)
            Button("Previous Problem") { workspace?.goToProblem(forward: false) }
                .menuShortcut(.previousProblem, in: preset)
            Button("Code Block Start") { workspace?.performEditorAction(.moveToCodeBlockStart) }
            Button("Code Block End") { workspace?.performEditorAction(.moveToCodeBlockEnd) }
        }
        Divider()
        Menu("Bookmarks") {
            Button("Toggle Bookmark") { workspace?.toggleBookmarkAtCaret() }
                .menuShortcut(.toggleBookmark, in: preset)
            Button("Toggle Bookmark with Mnemonic…") { workspace?.assignBookmarkMnemonicAtCaret() }
                .menuShortcut(.toggleBookmarkWithMnemonic, in: preset)
            Button("Show Bookmarks…") { workspace?.showBookmarksList() }
                .menuShortcut(.showBookmarks, in: preset)
                .disabled(workspace?.bookmarks.isEmpty ?? true)
            Divider()
            Button("Next Bookmark") { workspace?.goToBookmark(forward: true) }
                .menuShortcut(.nextBookmark, in: preset)
                .disabled(workspace?.bookmarks.isEmpty ?? true)
            Button("Previous Bookmark") { workspace?.goToBookmark(forward: false) }
                .menuShortcut(.previousBookmark, in: preset)
                .disabled(workspace?.bookmarks.isEmpty ?? true)
            Divider()
            Menu("Go to Mnemonic Bookmark") {
                let named = workspace?.bookmarksWithMnemonics ?? []
                if named.isEmpty {
                    Text("No Bookmarks with a Mnemonic")
                } else {
                    ForEach(named) { bookmark in
                        Button("\(bookmark.mnemonic ?? "")  \(bookmark.title)") { workspace?.openBookmark(bookmark) }
                    }
                }
            }
            Button("Show Bookmarks Tab") { workspace?.sidebar.showAndFocusSidebarTab(.bookmarks) }
        }
        Button("Select In…") { workspace?.showSelectIn() }
        IDEMenuContributions(menu: .navigate, ref: ref)
    }
}
