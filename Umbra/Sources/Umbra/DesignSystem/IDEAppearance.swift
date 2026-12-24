import AppKit
import Penumbra
import SwiftUI

// swiftlint:disable file_length

/// Shared design tokens for the Umbra shell.
/// VARIANCE 7 · DENSITY 8
enum IDEAppearance {
    /// The current colour scheme, read from `IDEThemeStore`: a read inside a SwiftUI body is
    /// tracked, so the view redraws when the scheme changes.
    static var scheme: IDEUIColorScheme { IDEThemeStore.shared.scheme }

    /// Posted when the colour scheme or the UI font changes; see `IDEAppearanceObserver`.
    static let didChangeNotification = Notification.Name("com.umbra.IDEAppearance.didChange")

    @MainActor
    static func applyUIColorScheme(_ scheme: IDEUIColorScheme) {
        IDEThemeStore.shared.setScheme(scheme)
    }

    static var preferredColorScheme: ColorScheme {
        scheme.isDark ? .dark : .light
    }

    /// The command palette and workspace search chrome in the selected UI theme, for the
    /// Penumbra overlays that paint their own fills instead of inheriting SwiftUI's.
    static var paletteChromeTheme: PaletteChromeTheme {
        PaletteChromeTheme(
            panelBackground: NSToken.panel,
            panelBorder: NSToken.panelBorder,
            queryBackground: NSToken.editor,
            queryBorder: NSToken.border,
            queryFocusedBorder: NSToken.accent,
            text: NSToken.foreground,
            mutedText: NSToken.muted,
            accent: NSToken.accent
        )
    }
    enum Spacing {
        /// A hairline gap: a badge's vertical padding, stacked secondary lines.
        static let hairline = 1.0
        /// Tightest stack gap (two-point vertical rhythm in dense rows).
        static let xxs = 2.0
        /// Row padding in dense lists (problems, usages, structure).
        static let tight = 3.0
        static let xs = 4.0
        static let compact = 5.0
        static let snug = 6.0
        static let sm = 8.0
        /// A tab's horizontal padding.
        static let cozy = 10.0
        static let md = 12.0
        static let lg = 16.0
        static let xl = 24.0
        static let xxl = 32.0
        static let sidebarWidth = 220.0
        /// The agent panel docked beside the editor.
        static let agentPanelWidth = 380.0
        static let sidebarMinWidth = 160.0
        static let sidebarMaxWidth = 1_024.0
        /// Floor for the titlebar row, which otherwise matches the system titlebar's height.
        static let titlebarMinHeight = 36.0
        static let tabHeight = 32.0
        static let iconButton = 26.0
        static let statusBarHeight = 36.0
        static let terminalDefaultHeight = 220.0
        static let terminalMinHeight = 120.0
        static let terminalMaxHeight = 600.0
        /// Narrowest the editor column may get when the side panels are dragged against it.
        static let editorMinLength = 240.0
        /// Shortest the editor island may get when the terminal is dragged up against it.
        static let editorMinHeight = 120.0
        /// Smallest width or height of one editor pane in a split.
        static let editorPaneMinLength = 120.0
        static let welcomeMaxWidth = 520.0
        /// The explanation under an empty panel's title.
        static let emptyStateMaxWidth = 360.0
        /// The column of hints in the empty editor.
        static let emptyEditorWidth = 280.0
        /// Gap between the floating panels, and between them and the window edge. Resize handles
        /// live in these gaps.
        static let panelGap = 6.0
        static let firstRunGuideWidth = 640.0
        static let firstRunGuideHeight = 428.0
        static let firstRunGuideRailWidth = 168.0
        /// Space reserved so traffic lights do not overlap the toolbar row.
        static let trafficLightsInset = 78.0
        static let titlebarButton = 28.0
        static let dirtyDotSize = 5.0
        /// Indent of a setting's detail lines under its toggle, and of a nested level beneath.
        static let indent = 20.0
        static let indentNested = 36.0
    }

    enum Radius {
        static let control = 6.0
        static let card = 8.0
        static let panel = 10.0
        /// Selection and pill backgrounds.
        static let selection = 4.0
        /// Tab-strip selected indicator bar.
        static let indicator = 1.0
    }

    /// Shared card shadow (toasts, notification panel): one colour/opacity, radius set by caller.
    enum Shadow {
        /// Lighter on a light scheme, where the dark one reads as a smudge around the card.
        static var cardColor: Color { Color.black.opacity(scheme.isDark ? 0.35 : 0.18) }
    }

    enum Opacity {
        /// A control that cannot be used right now.
        static let disabled = 0.4
        /// Tinted fills behind error, diff and accent badges.
        static let tintWash = 0.18
        /// Muted or dimmed card content.
        static let dimmed = 0.6
    }

    enum IconSize {
        static let breadcrumbChevron = 8.0
        static let toolbarGlyph = 12.0
        static let titlebarGlyph = 14.0
        /// Disclosure and close marks in dense rows.
        static let microGlyph = 8.0
        /// File and tab icons, small list glyphs.
        static let smallGlyph = 10.0
        /// Row status icons (problems, tests, hierarchy kinds).
        static let rowGlyph = 11.0
        /// A notification's severity icon.
        static let bodyGlyph = 13.0
        /// The glyph above an empty-state message.
        static let emptyStateGlyph = 18.0
        /// The column an icon takes at the start of a welcome-page row, so the titles line up.
        static let welcomeRowSlot = 20.0
        /// The digits in a count badge.
        static let badgeText = 9.0
        /// The × of a closable tab.
        static let closeGlyph = 9.0
    }

    enum Typography {
        private static var family: String { IDEUIFonts.currentFamilyName }

        private static func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
            IDEUIFonts.font(familyName: family, size: size, weight: weight)
        }

        private static func sized(_ base: CGFloat) -> CGFloat {
            IDEUIFonts.scaledSize(base)
        }

        static var brandTitle: Font { font(size: sized(28), weight: .semibold) }
        static var sectionHeader: Font { font(size: sized(12), weight: .semibold) }
        static var body: Font { font(size: sized(15)) }
        /// Message-size code: the editor's monospaced font at the size of the prose around it, so columns
        /// (a diagram, a tree, a table of text) line up. The UI font is usually proportional.
        static var mono: Font {
            let editorFont = IDEEditorTheme.shared.current.font
            let size = sized(15)
            return Font(NSFont(descriptor: editorFont.fontDescriptor, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular))
        }
        static var caption: Font { font(size: sized(12)) }
        static var monoCaption: Font { font(size: sized(12)) }
        static var monoSmall: Font { font(size: sized(11)) }
        static var tabLabel: Font { font(size: sized(12)) }
        static var sidebarHeader: Font { font(size: sized(11), weight: .semibold) }
        static var titlebarTitle: Font { font(size: sized(13), weight: .semibold) }
        static var panelTab: Font { font(size: sized(12), weight: .medium) }
    }

    enum ColorToken {
        /// The window frame the floating panels sit on: titlebar, stripes, gaps, status bar.
        static var window: Color { Color(hex: scheme.window) }
        /// Floating panel (card) fill and outline.
        static var panel: Color { Color(hex: scheme.panel) }
        static var panelBorder: Color { Color(hex: scheme.panelBorder) }
        static var card: Color { Color(hex: scheme.card) }
        static var workbench: Color { Color(hex: scheme.workbench) }
        static var sidebar: Color { Color(hex: scheme.sidebar) }
        static var editor: Color { Color(hex: scheme.editor) }
        static var tabBar: Color { Color(hex: scheme.tabBar) }
        static var tabActive: Color { Color(hex: scheme.tabActive) }
        static let tabInactive = Color.clear
        static var tabHover: Color { Color(hex: scheme.tabHover) }
        /// A row or control under the pointer, on a panel.
        static var controlHover: Color { Color(hex: scheme.controlHover) }
        /// A fill that shows on a panel: the selected tab of a strip, an input well.
        static var panelFill: Color { Color(hex: scheme.panelFill) }
        /// A fill that shows on the window frame and the workbench: an active titlebar button.
        static var frameFill: Color { Color(hex: scheme.frameFill) }
        /// Icon buttons and status items under the pointer or held down. A wash of the text colour, so
        /// it shows on whatever the control sits on: the frame, a panel or a card.
        static var hoverWash: Color { Color(hex: scheme.foreground).opacity(0.07) }
        static var pressedWash: Color { Color(hex: scheme.foreground).opacity(0.14) }
        static var border: Color { Color(hex: scheme.border) }
        static var accent: Color { Color(hex: scheme.accent) }
        static var run: Color { Color(hex: scheme.run) }
        static var foreground: Color { Color(hex: scheme.foreground) }
        static var muted: Color { Color(hex: scheme.muted) }
        static var selection: Color { Color(hex: scheme.selectionAccent).opacity(scheme.selectionOpacity) }
        /// A selected row in a window that is not in front: grey, as AppKit draws it.
        static var selectionInactive: Color { Color(hex: scheme.foreground).opacity(0.12) }
        /// The digits in an accent-filled badge.
        static var onAccent: Color { Color(hex: scheme.onAccent) }
        /// A text or icon colour for a list row: as it is, or strengthened when the row is selected,
        /// because the colours chosen for a panel fall under 4.5:1 on the selection.
        static func row(_ role: KeyPath<IDEUIColorScheme, UInt32>, isSelected: Bool) -> Color {
            Color(hex: isSelected ? scheme.onSelection(role) : scheme[keyPath: role])
        }
        static var error: Color { Color(hex: scheme.error) }
        static var success: Color { Color(hex: scheme.success) }
        static var warning: Color { Color(hex: scheme.warning) }
        static var gitModified: Color { Color(hex: scheme.gitModified) }
        static var gitAdded: Color { Color(hex: scheme.gitAdded) }
        static var gitUntracked: Color { Color(hex: scheme.gitUntracked) }
        static var gitConflict: Color { Color(hex: scheme.gitConflict) }
        static var gitIgnored: Color { Color(hex: scheme.muted).opacity(scheme.gitIgnoredOpacity) }
        static var sourceRoot: Color { Color(hex: scheme.sourceRoot) }
        static var testSourceRoot: Color { Color(hex: scheme.testSourceRoot) }
        static var resourcesFolder: Color { Color(hex: scheme.resourcesFolder) }
    }

    enum NSToken {
        static var window: NSColor { ns(scheme.window) }
        static var panel: NSColor { ns(scheme.panel) }
        static var panelBorder: NSColor { ns(scheme.panelBorder) }
        static var workbench: NSColor { ns(scheme.workbench) }
        static var editor: NSColor { ns(scheme.editor) }
        static var sidebar: NSColor { ns(scheme.sidebar) }
        static var card: NSColor { ns(scheme.card) }
        static var border: NSColor { ns(scheme.border) }
        static var accent: NSColor { ns(scheme.accent) }
        static var foreground: NSColor { ns(scheme.foreground) }
        static var muted: NSColor { ns(scheme.muted) }
        static var selection: NSColor { ns(scheme.selectionAccent).withAlphaComponent(scheme.selectionOpacity) }
        static var error: NSColor { ns(scheme.error) }
        static var success: NSColor { ns(scheme.success) }
        static var warning: NSColor { ns(scheme.warning) }

        private static func ns(_ hex: UInt32) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// sRGB hex of this color, or nil when it cannot be resolved to sRGB.
    var sRGBHex: UInt32? {
        guard let resolved = NSColor(self).usingColorSpace(.sRGB) else {
            return nil
        }
        let red = UInt32((resolved.redComponent * 255).rounded())
        let green = UInt32((resolved.greenComponent * 255).rounded())
        let blue = UInt32((resolved.blueComponent * 255).rounded())
        return (red << 16) | (green << 8) | blue
    }
}

enum IDEUIFonts {
    static let defaultFamilyName = "SF Compact"
    static let defaultFontSize: Double = 13
    /// Read from `IDEThemeStore`, so a font read in a SwiftUI body is tracked like a colour.
    static var currentFamilyName: String { IDEThemeStore.shared.fontFamily }
    static var currentFontSize: Double { IDEThemeStore.shared.fontSize }

    static let familyNames: [String] = {
        NSFontManager.shared.availableFontFamilies
            .filter { !$0.hasPrefix(".") }
            .sorted()
    }()

    static func choices(including current: String) -> [String] {
        if familyNames.contains(current) {
            return familyNames
        }
        return [current] + familyNames
    }

    static func setCurrentFamilyName(_ name: String) {
        IDEThemeStore.shared.setFontFamily(name)
    }

    static func setCurrentFontSize(_ size: Double) {
        IDEThemeStore.shared.setFontSize(size)
    }

    static func scaledSize(_ base: CGFloat) -> CGFloat {
        base * CGFloat(currentFontSize / defaultFontSize)
    }

    static func nsFont(familyName: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let descriptor = NSFontDescriptor(fontAttributes: [
            .family: familyName,
            .size: size,
            .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue]
        ])
        if let font = NSFont(descriptor: descriptor, size: size) {
            return font
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func font(familyName: String, size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font(nsFont(familyName: familyName, size: size, weight: nsWeight(weight)))
    }

    private static func nsWeight(_ weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight:
            return .ultraLight
        case .thin:
            return .thin
        case .light:
            return .light
        case .regular:
            return .regular
        case .medium:
            return .medium
        case .semibold:
            return .semibold
        case .bold:
            return .bold
        case .heavy:
            return .heavy
        case .black:
            return .black
        default:
            return .regular
        }
    }
}

extension View {
    /// Settings scroll views use a solid scheme surface instead of the default vibrancy, which
    /// stays dark even when a light UI theme is active.
    func ideSettingsScrollSurface() -> some View {
        scrollContentBackground(.hidden)
            .background(IDEAppearance.ColorToken.workbench)
    }

    /// Floating-panel chrome: the content becomes a rounded card sitting on the window frame
    /// (`ColorToken.window`), with a faint outline so adjacent cards separate without hairlines.
    func idePanel(fill: Color = IDEAppearance.ColorToken.panel) -> some View {
        let shape = RoundedRectangle(cornerRadius: IDEAppearance.Radius.panel, style: .continuous)
        return background(fill)
            .clipShape(shape)
            .overlay {
                shape
                    .strokeBorder(IDEAppearance.ColorToken.panelBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

/// A side panel's title, drawn as the selected tab of a tab strip (the panel is its only tab).
struct IDEPanelTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(IDEAppearance.Typography.panelTab)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .lineLimit(1)
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.tight)
            .background(
                IDEAppearance.ColorToken.panelFill,
                in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
            )
            .accessibilityAddTraits(.isHeader)
    }
}

/// File-type SF Symbol lookup shared by the file tree, Find in Files rows and the Go to File
/// palette, so a given extension always gets the same glyph wherever a file is listed.
enum IDEFileIcon {
    private static let gradleFilenames: Set<String> = [
        "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"
    ]

    private static let systemNamesByExtension: [String: String] = [
        "swift": "swift",
        "js": "curlybraces", "jsx": "curlybraces", "ts": "curlybraces", "tsx": "curlybraces",
        "json": "curlybraces.square",
        "java": "cup.and.saucer",
        "kt": "k.square", "kts": "k.square",
        "md": "text.book.closed", "markdown": "text.book.closed",
        "py": "chevron.left.forwardslash.chevron.right",
        "http": "globe", "rest": "globe",
        "sh": "terminal", "zsh": "terminal", "bash": "terminal",
        "yaml": "list.bullet.indent", "yml": "list.bullet.indent",
        "xml": "chevron.left.forwardslash.chevron.right",
        "html": "chevron.left.forwardslash.chevron.right",
        "htm": "chevron.left.forwardslash.chevron.right",
        "properties": "gearshape", "toml": "gearshape", "ini": "gearshape",
        "conf": "gearshape", "env": "gearshape",
        "bmp": "photo", "gif": "photo", "heic": "photo", "heif": "photo",
        "icns": "photo", "ico": "photo", "jpeg": "photo", "jpg": "photo",
        "png": "photo", "tiff": "photo", "tif": "photo", "webp": "photo"
    ]

    nonisolated static func systemName(forFilename filename: String) -> String {
        if gradleFilenames.contains(filename) {
            return "hammer"
        }
        return systemNamesByExtension[(filename as NSString).pathExtension.lowercased()] ?? "doc.text"
    }

    private static let paletteIconsByExtension: [String: (systemName: String, tint: PaletteIcon.Tint)] = [
        "java": ("c.circle.fill", .blue),
        "kt": ("k.circle.fill", .purple), "kts": ("k.circle.fill", .purple),
        "class": ("c.circle", .secondary),
        "swift": ("swift", .orange),
        "http": ("globe", .blue), "rest": ("globe", .blue),
        "sh": ("terminal", .green), "zsh": ("terminal", .green), "bash": ("terminal", .green),
        "yaml": ("list.bullet.indent", .green), "yml": ("list.bullet.indent", .green),
        "bmp": ("photo", .purple), "gif": ("photo", .purple), "heic": ("photo", .purple),
        "heif": ("photo", .purple), "icns": ("photo", .purple), "ico": ("photo", .purple),
        "jpeg": ("photo", .purple), "jpg": ("photo", .purple), "png": ("photo", .purple),
        "tiff": ("photo", .purple), "tif": ("photo", .purple), "webp": ("photo", .purple)
    ]

    /// Extensions whose palette icon reuses the shared per-extension symbol with a fixed tint.
    private static let paletteIconDelegatedTints: [String: PaletteIcon.Tint] = [
        "xml": .orange, "html": .orange, "htm": .orange, "json": .orange
    ]

    /// The Go to File row glyph: a lettered circle for JVM sources (IntelliJ's class icon) and the
    /// shared per-extension symbol, tinted, for everything else.
    nonisolated static func paletteIcon(forFilename filename: String) -> PaletteIcon {
        if gradleFilenames.contains(filename) {
            return PaletteIcon(systemName: "hammer", tint: .green)
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        if let entry = paletteIconsByExtension[ext] {
            return PaletteIcon(systemName: entry.systemName, tint: entry.tint)
        }
        return PaletteIcon(
            systemName: systemName(forFilename: filename),
            tint: paletteIconDelegatedTints[ext] ?? .secondary)
    }
}
