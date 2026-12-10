import SwiftUI

/// The one search/filter field for tool-window toolbars, panels, sheets, and popovers.
///
/// A magnifier (or a caller-chosen symbol, `nil` for a plain input), a borderless field, and a
/// clear button on a rounded `IDEAppearance` fill with a focus-accented border — the same chrome
/// as `FindInFilesSearchField` and `IDEExplorerSearchField`. It draws absolute token colors, so it
/// reads the same in every presentation (including popovers, whose windows do not always inherit
/// the shell's color scheme): unlike `.textFieldStyle(.roundedBorder)` it never renders a system
/// fill that disagrees with the selected UI theme.
struct IDESearchField: View {
    @Binding var text: String
    let placeholder: String
    /// Leading glyph. `nil` hides it, for filter inputs that are not searches (a path pattern).
    var symbol: String? = "magnifyingglass"
    var fill: Color = IDEAppearance.ColorToken.editor
    var font: Font = IDEAppearance.Typography.body
    /// External focus, for arrow-key handoff into a results list. Unset tracks focus internally
    /// (still accenting the border) without needing a caller-owned `@FocusState`.
    var focused: FocusState<Bool>.Binding?
    var onSubmit: () -> Void = {}
    var accessibilityLabel: String?

    @FocusState private var internalFocused: Bool

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: IDEAppearance.IconSize.rowGlyph))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .accessibilityHidden(true)
            }
            field
            if !text.isEmpty {
                Button {
                    text.removeAll()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: IDEAppearance.IconSize.rowGlyph))
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .frame(height: 24)
        .background(fill)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                .strokeBorder(
                    isFocused ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.border,
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
    }

    private var isFocused: Bool { focused?.wrappedValue ?? internalFocused }

    @ViewBuilder
    private var field: some View {
        let base = TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(font)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .onSubmit(onSubmit)
            .accessibilityLabel(accessibilityLabel ?? placeholder)
        if let focused {
            base.focused(focused)
        } else {
            base.focused($internalFocused)
        }
    }
}
