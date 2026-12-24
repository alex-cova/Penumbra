import SwiftUI

/// One tab of a horizontal strip in the app's chrome: a leading icon or status, a title, an optional
/// trailing control, an accent bar when selected, and a hover fill. The terminal tabs and the agent's
/// chat tabs share it so they look and behave alike.
struct IDEChromeTabItem<Leading: View, Trailing: View>: View {
    let title: String
    let isSelected: Bool
    /// Not selected, but showing alongside the selected one (a pane of a split terminal).
    var isShown = false
    /// The strip belongs to a pane without focus: the selected tab's fill and bar soften, while
    /// the title and icon keep their full contrast.
    var isDimmed = false
    /// The editor's own tab bar, where the selected tab takes the editor's colour. Everywhere else the strip
    /// sits on a panel, and in a light scheme that colour is the panel's own.
    var isOnEditorBar = false
    var accessibilityLabel: String?
    let onSelect: () -> Void
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    @State private var isHovering = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: IDEAppearance.Spacing.snug) {
                leading()
                    .frame(width: 12)

                IDETabTitle(
                    title, isSelected: isSelected,
                    color: isSelected || isShown ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted
                )

                trailing()
            }
            .padding(.horizontal, IDEAppearance.Spacing.cozy)
            .padding(.vertical, IDEAppearance.Spacing.compact)
            .background(backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
            .overlay(alignment: .top) {
                if isSelected {
                    RoundedRectangle(cornerRadius: IDEAppearance.Radius.indicator)
                        .fill(IDEAppearance.ColorToken.accent)
                        .frame(height: 2)
                        .padding(.horizontal, IDEAppearance.Spacing.snug)
                        .opacity(isDimmed ? 0.4 : 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                    .stroke(IDEAppearance.ColorToken.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var backgroundColor: Color {
        let fill = isOnEditorBar ? IDEAppearance.ColorToken.tabActive : IDEAppearance.ColorToken.panelFill
        if isSelected { return isDimmed ? fill.opacity(0.5) : fill }
        if isShown { return fill.opacity(0.5) }
        if isHovering { return IDEAppearance.ColorToken.tabHover }
        return IDEAppearance.ColorToken.tabInactive
    }
}

/// A tab's title, medium while selected. It always takes the medium width, so selecting a tab does not
/// push the tabs after it sideways.
struct IDETabTitle: View {
    let title: String
    let isSelected: Bool
    let color: Color

    init(_ title: String, isSelected: Bool, color: Color) {
        self.title = title
        self.isSelected = isSelected
        self.color = color
    }

    var body: some View {
        Text(title)
            .font(IDEAppearance.Typography.tabLabel.weight(.medium))
            .lineLimit(1)
            .hidden()
            .overlay(alignment: .leading) {
                Text(title)
                    .font(IDEAppearance.Typography.tabLabel.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
    }
}

/// The × at the end of a closable tab.
struct IDEChromeTabCloseButton: View {
    let side: CGFloat
    let onClose: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: IDEAppearance.IconSize.closeGlyph, weight: .bold))
                .foregroundStyle(isHovering ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                .frame(width: side, height: side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Close Tab")
        .accessibilityAddTraits(.isButton)
    }
}
