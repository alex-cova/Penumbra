import AppKit
import Penumbra
import SwiftUI

/// The Edit menu after Cut, Copy and Paste: Copy Path/Reference, Find and Replace, selection and caret
/// commands, and line editing. Undo and Redo are in `IDEAppCommands`.
///
/// The editor actions here (`performEditorAction`) have **no** `keyboardShortcut` on purpose: a menu key
/// equivalent is handled before the editor sees the key, so it would shadow the preset's `Keymap` binding.
/// Only the commands that differ between presets go through `menuShortcut`.
struct IDEEditMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Divider()
        Button("Copy Path/Reference…", systemImage: "doc.on.doc", action: { workspace?.showCopyPathReferenceForActiveEditor() })
            .menuShortcut(.copyPathReference, in: preset)
        Divider()
        Menu("Find") {
            Button("Find…", systemImage: "magnifyingglass", action: { workspace?.bufferFind.showFind() })
                .menuShortcut(.find, in: preset)
            Button("Replace…", systemImage: "arrow.left.arrow.right", action: { workspace?.bufferFind.showReplace() })
                .menuShortcut(.replace, in: preset)
            Button("Find Next") { workspace?.performEditorAction(.findNext) }
            Button("Find Previous") { workspace?.performEditorAction(.findPrevious) }
            Divider()
            Button("Find in Files…", systemImage: "folder.badge.gearshape", action: { workspace?.showFindInFiles() })
                .menuShortcut(.findInFiles, in: preset)
            Button("Replace in Files…", systemImage: "arrow.left.arrow.right.square", action: { workspace?.showReplaceInFiles() })
                .menuShortcut(.replaceInFiles, in: preset)
            Divider()
            Button("Search Structurally…", systemImage: "curlybraces.square", action: { workspace?.showStructuralSearch() })
            Button("Replace Structurally…", systemImage: "arrow.left.arrow.right.square", action: { workspace?.showStructuralSearch(replace: true) })
        }
        Menu("Selection") {
            Button("Extend Selection") { workspace?.performEditorAction(.expandSelection) }
            Button("Select Previous Syntax Node") { workspace?.performEditorAction(.selectPreviousSyntaxNode) }
            Button("Select Next Syntax Node") { workspace?.performEditorAction(.selectNextSyntaxNode) }
            Button("Shrink Selection") { workspace?.performEditorAction(.shrinkSelection) }
            Divider()
            Button("Select Next Occurrence") { workspace?.performEditorAction(.selectNextOccurrence) }
            Button("Select Previous Occurrence") { workspace?.performEditorAction(.selectPreviousOccurrence) }
            Button("Split Selection into Lines") { workspace?.performEditorAction(.splitSelectionIntoLines) }
            Button("Unselect Last Occurrence") { workspace?.performEditorAction(.unselectLastOccurrence) }
            Button("Select All Occurrences") { workspace?.performEditorAction(.selectAllOccurrences) }
            Divider()
            Button("Add Caret Above") { workspace?.performEditorAction(.addCaretAbove) }
            Button("Add Caret Below") { workspace?.performEditorAction(.addCaretBelow) }
            Button("Add Carets to Line Ends") { workspace?.performEditorAction(.addCaretsToLineEnds) }
            Button("Add Carets to Line Starts") { workspace?.performEditorAction(.addCaretsToLineStarts) }
            Divider()
            Button("Column Selection Mode") { workspace?.performEditorAction(.toggleColumnSelectionMode) }
        }
        Menu("Lines") {
            Button("Duplicate Line") { workspace?.performEditorAction(.duplicateLines) }
            Button("Delete Line") { workspace?.performEditorAction(.deleteLines) }
            Button("Join Lines") { workspace?.performEditorAction(.joinLines) }
            Divider()
            Button("Sort Lines Ascending") { workspace?.performEditorAction(.sortLinesAscending) }
            Button("Sort Lines Descending") { workspace?.performEditorAction(.sortLinesDescending) }
            Button("Reverse Lines") { workspace?.performEditorAction(.reverseLines) }
            Divider()
            Button("Select Inside Brackets or Quotes") { workspace?.performEditorAction(.selectInsidePair) }
            Button("Unwrap Brackets or Quotes") { workspace?.performEditorAction(.unwrapSelection) }
            Divider()
            Button("Toggle Case") { workspace?.performEditorAction(.toggleCase) }
        }
        IDEMenuContributions(menu: .edit, ref: ref)
    }
}
