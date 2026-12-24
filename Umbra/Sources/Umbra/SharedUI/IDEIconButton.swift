import SwiftUI

/// The glyph-only button used in panel headers, tool-window toolbars, and the window titlebar:
/// a fixed square hit target, muted until the pointer is over it or it is on, a fill while on.
///
/// One view for every chrome button. A toolbar picks its size once with `.ideIconButtonSize(_:)`
/// instead of on every button.
struct IDEIconButton: View {
    enum Size: Equatable {
        /// Dense tool-window toolbars (Gradle, Maven).
        case compact
        /// Panel and sidebar header rows.
        case regular
        /// Popover and sheet headers, where the glyph is a little larger and lighter.
        case header
        /// The window titlebar: a larger glyph on a 28pt target, with the titlebar active fill.
        case titlebar

        fileprivate var glyph: Font {
            switch self {
            case .compact: .system(size: IDEAppearance.IconSize.toolbarGlyph - 1, weight: .medium)
            case .regular: .system(size: IDEAppearance.IconSize.toolbarGlyph, weight: .medium)
            case .header: .system(size: IDEAppearance.IconSize.titlebarGlyph)
            case .titlebar: .system(size: IDEAppearance.IconSize.titlebarGlyph, weight: .regular)
            }
        }

        fileprivate var width: CGFloat {
            switch self {
            case .compact: IDEAppearance.Spacing.iconButton - 2
            case .titlebar: IDEAppearance.Spacing.titlebarButton
            case .regular, .header: IDEAppearance.Spacing.iconButton
            }
        }

        fileprivate var height: CGFloat {
            self == .titlebar ? IDEAppearance.Spacing.titlebarButton : IDEAppearance.Spacing.iconButton
        }
    }

    let systemImage: String
    let help: String
    /// A fixed color for the glyph (a run button's green); otherwise it follows hover and `isActive`.
    var tint: Color?
    var isActive = false
    var isDisabled = false
    /// A count shown on the button's corner while above zero ("99+" past 99).
    var badge = 0
    let action: () -> Void

    @Environment(\.ideIconButtonSize) private var size
    @Environment(\.isEnabled) private var isEnvironmentEnabled
    @State private var isHovering = false
    @FocusState private var isFocused: Bool

    private var isEnabled: Bool { isEnvironmentEnabled && !isDisabled }

    var body: some View {
        Button(action: action) {
            IDEIconChrome(
                systemImage: systemImage,
                size: size,
                tint: tint,
                isActive: isActive,
                isHovering: isHovering,
                isEnabled: isEnabled
            )
        }
        .buttonStyle(IDEChromeButtonStyle())
        .focused($isFocused)
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                    .stroke(IDEAppearance.ColorToken.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) { IDEIconBadge(count: badge) }
        .disabled(isDisabled)
        .opacity(isEnabled ? 1 : IDEAppearance.Opacity.disabled)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(badge > 0 ? "\(help), \(badge) new" : help)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }
}

/// A toolbar menu whose label is the same square glyph as ``IDEIconButton``.
struct IDEIconMenu<Content: View>: View {
    let systemImage: String
    let help: String
    var tint: Color?
    var isActive = false
    var isDisabled = false
    var badge = 0
    @ViewBuilder var content: () -> Content

    @Environment(\.ideIconButtonSize) private var size
    @Environment(\.isEnabled) private var isEnvironmentEnabled
    @State private var isHovering = false

    private var isEnabled: Bool { isEnvironmentEnabled && !isDisabled }

    var body: some View {
        Menu(content: content) {
            IDEIconChrome(
                systemImage: systemImage,
                size: size,
                tint: tint,
                isActive: isActive,
                isHovering: isHovering,
                isEnabled: isEnabled
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .overlay(alignment: .topTrailing) { IDEIconBadge(count: badge) }
        // No opacity of its own: a borderless menu already draws a disabled label at half strength.
        .disabled(isDisabled)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(badge > 0 ? "\(help), \(badge) new" : help)
    }
}

/// Hands its label the pressed state and draws nothing itself. Unlike `.plain` it does not dim a disabled
/// label either: `.plain` halves it, and on top of `Opacity.disabled` that left glyphs at a fifth of their
/// strength, close to invisible.
struct IDEChromeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.ideIsPressed, configuration.isPressed)
    }
}

private struct IDEIconChrome: View {
    let systemImage: String
    let size: IDEIconButton.Size
    var tint: Color?
    var isActive: Bool
    var isHovering: Bool
    var isEnabled: Bool
    @Environment(\.ideIsPressed) private var isPressed

    var body: some View {
        Image(systemName: systemImage)
            .font(size.glyph)
            .foregroundStyle(tint ?? (isActive || (isHovering && isEnabled) ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted))
            .frame(width: size.width, height: size.height)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var background: some View {
        ZStack {
            if isActive { size == .titlebar ? IDEAppearance.ColorToken.frameFill : IDEAppearance.ColorToken.selection }
            if isEnabled {
                if isPressed {
                    IDEAppearance.ColorToken.pressedWash
                } else if isHovering, !isActive {
                    IDEAppearance.ColorToken.hoverWash
                }
            }
        }
    }
}

private struct IDEIconBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: IDEAppearance.IconSize.badgeText, weight: .bold))
                .foregroundStyle(IDEAppearance.ColorToken.onAccent)
                .padding(.horizontal, IDEAppearance.Spacing.xs)
                .frame(minWidth: IDEAppearance.Spacing.md)
                .background(IDEAppearance.ColorToken.accent, in: Capsule())
                .offset(x: IDEAppearance.Spacing.xs, y: -IDEAppearance.Spacing.xxs)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct IDEIconButtonSizeKey: EnvironmentKey {
    static let defaultValue = IDEIconButton.Size.regular
}

extension EnvironmentValues {
    /// The enclosing `IDEChromeButtonStyle` button is held down.
    @Entry var ideIsPressed = false

    var ideIconButtonSize: IDEIconButton.Size {
        get { self[IDEIconButtonSizeKey.self] }
        set { self[IDEIconButtonSizeKey.self] = newValue }
    }
}

extension View {
    /// Sets the size of every `IDEIconButton` and `IDEIconMenu` inside.
    func ideIconButtonSize(_ size: IDEIconButton.Size) -> some View {
        environment(\.ideIconButtonSize, size)
    }
}
