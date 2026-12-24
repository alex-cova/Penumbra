import SwiftUI

/// One tab-strip button of the Problems panel: File, Project Errors, or an Inspect Code run title.
struct IDEProblemsStripButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    init(_ title: String, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            IDETabTitle(
                title, isSelected: isSelected,
                color: isSelected ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted
            )
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, IDEAppearance.Spacing.tight)
                .background(isSelected ? IDEAppearance.ColorToken.panelFill : .clear)
                .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
