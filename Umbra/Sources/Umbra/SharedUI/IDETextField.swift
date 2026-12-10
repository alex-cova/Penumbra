import SwiftUI

/// The one data-entry field for settings, sheets, sidebars, and panels: a borderless field on a
/// rounded `IDEAppearance` fill with a focus-accented border. The same contract as
/// `IDESearchField` without the magnifier and clear button, so form inputs read as one system
/// with the search fields beside them: like those, it draws absolute token colors and never a
/// system fill that disagrees with the selected UI theme.
///
/// `isSecure` swaps in a `SecureField` for tokens and secrets. `axis: .vertical` grows with its
/// content for multi-line inputs instead of holding the single-line height.
struct IDETextField: View {
    @Binding var text: String
    let placeholder: String
    var font: Font = IDEAppearance.Typography.body
    var axis: Axis = .horizontal
    var isSecure = false
    /// Invalid content: an error wash and error text, replacing the token fill.
    var invalid: Bool = false
    /// External focus, for arrow-key handoff into a results list. Unset tracks focus internally
    /// (still accenting the border) without needing a caller-owned `@FocusState`.
    var focused: FocusState<Bool>.Binding?
    var onSubmit: () -> Void = {}
    var accessibilityLabel: String?

    @FocusState private var internalFocused: Bool

    var body: some View {
        field.modifier(IDEFieldChrome(isFocused: isFocused, invalid: invalid, vertical: axis == .vertical))
    }

    private var isFocused: Bool { focused?.wrappedValue ?? internalFocused }

    @ViewBuilder
    private var field: some View {
        if isSecure {
            let base = SecureField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(font)
                .foregroundStyle(invalid ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.foreground)
                .onSubmit(onSubmit)
                .accessibilityLabel(accessibilityLabel ?? placeholder)
            if let focused {
                base.focused(focused)
            } else {
                base.focused($internalFocused)
            }
        } else {
            let base = TextField(placeholder, text: $text, axis: axis)
                .textFieldStyle(.plain)
                .font(font)
                .foregroundStyle(invalid ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.foreground)
                .onSubmit(onSubmit)
                .accessibilityLabel(accessibilityLabel ?? placeholder)
            if let focused {
                base.focused(focused)
            } else {
                base.focused($internalFocused)
            }
        }
    }
}

/// A formatted-value sibling of ``IDETextField`` for numeric inputs (`value:format:`), with the
/// same fill, border, and focus accent.
struct IDEValueField<F: ParseableFormatStyle>: View where F.FormatOutput == String {
    @Binding var value: F.FormatInput
    let format: F
    let placeholder: String
    var font: Font = IDEAppearance.Typography.body
    var focused: FocusState<Bool>.Binding?
    var onSubmit: () -> Void = {}
    var accessibilityLabel: String?

    @FocusState private var internalFocused: Bool

    var body: some View {
        field.modifier(IDEFieldChrome(isFocused: isFocused, invalid: false, vertical: false))
    }

    private var isFocused: Bool { focused?.wrappedValue ?? internalFocused }

    @ViewBuilder
    private var field: some View {
        let base = TextField(placeholder, value: $value, format: format)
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

/// The rounded token fill and focus-accented border shared by ``IDETextField`` and
/// ``IDEValueField``.
private struct IDEFieldChrome: ViewModifier {
    let isFocused: Bool
    let invalid: Bool
    let vertical: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, vertical ? IDEAppearance.Spacing.xs : 0)
            .frame(height: vertical ? nil : 24)
            .background(
                invalid
                    ? IDEAppearance.ColorToken.error.opacity(IDEAppearance.Opacity.tintWash)
                    : IDEAppearance.ColorToken.editor,
                in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                    .strokeBorder(
                        isFocused ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.border,
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            }
    }
}
