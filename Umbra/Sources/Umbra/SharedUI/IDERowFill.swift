import SwiftUI

/// The background of a list row: the selection, a hover tint, or nothing. A selected row in a window that is
/// not in front turns grey like an AppKit list's, so two windows side by side never both look active.
/// Pair it with `ColorToken.row(_:isSelected:)` for the row's secondary and status colours.
struct IDERowFill: View {
    let isSelected: Bool
    var isHovering = false

    var body: some View {
        if isSelected {
            IDESelectedRowFill()
        } else if isHovering {
            IDEAppearance.ColorToken.controlHover
        } else {
            Color.clear
        }
    }
}

/// Apart from `IDERowFill` so only the selected row follows the window's state, not every row of the list.
private struct IDESelectedRowFill: View {
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        controlActiveState == .inactive ? IDEAppearance.ColorToken.selectionInactive : IDEAppearance.ColorToken.selection
    }
}
