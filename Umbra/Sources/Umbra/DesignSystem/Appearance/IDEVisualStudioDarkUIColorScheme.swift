import Foundation

/// Visual Studio Dark from JetBrains' Rider theme pack (`VisualStudioDark.theme.json`).
enum IDEVisualStudioDarkUIColorScheme {
    private enum Palette {
        static let border: UInt32 = 0x2C2C2C
        static let panelBackground: UInt32 = 0x3B3B3B
        static let toolwindowBackground: UInt32 = 0x323232
        static let textInputBackground: UInt32 = 0x303030
        static let tabBackgroundSelected: UInt32 = 0x2C2C2C
        static let titleBackground: UInt32 = 0x383838
        static let popupBorder: UInt32 = 0x585858
        static let regularForeground: UInt32 = 0xC0C0C6
        /// Rider has 0x9999A8, which is 4.0:1 on the panel; text needs 4.5:1.
        static let mutedForeground: UInt32 = 0xA6A6B4
        static let selectionBackground: UInt32 = 0x354F85
        static let linkAccented: UInt32 = 0x5F94FF
        static let validationErrorForeground: UInt32 = 0xFF9794
        static let validationWarningForeground: UInt32 = 0xEDBA68
        static let actionsGreen: UInt32 = 0x669653
        /// Rider's 0x669653 and 0x6786C7, lightened: as file names they were 3.2:1 and 3.1:1 on the panel.
        static let textGreen: UInt32 = 0x8CB07E
        static let textBlue: UInt32 = 0x90A7D6
        static let actionsYellow: UInt32 = 0xD9B72B
    }

    static let shared = IDEUIColorScheme(
        id: "visual-studio-dark",
        name: "Visual Studio Dark",
        isDark: true,
        window: Palette.border,
        panel: Palette.panelBackground,
        panelBorder: Palette.popupBorder,
        card: Palette.titleBackground,
        workbench: Palette.border,
        sidebar: Palette.toolwindowBackground,
        editor: Palette.textInputBackground,
        tabBar: Palette.panelBackground,
        tabActive: Palette.tabBackgroundSelected,
        tabHover: Palette.toolwindowBackground,
        controlHover: Palette.toolwindowBackground,
        panelFill: Palette.tabBackgroundSelected,
        frameFill: Palette.panelBackground,
        border: Palette.border,
        accent: Palette.linkAccented,
        run: Palette.actionsGreen,
        foreground: Palette.regularForeground,
        muted: Palette.mutedForeground,
        selectionAccent: Palette.selectionBackground,
        // At Rider's strength over our lighter panel a selected row was 1.15:1, next to nothing.
        selectionOpacity: 0.85,
        error: Palette.validationErrorForeground,
        success: 0x86B770,
        warning: Palette.validationWarningForeground,
        gitModified: Palette.textBlue,
        gitAdded: Palette.textGreen,
        gitUntracked: Palette.textGreen,
        gitConflict: Palette.validationWarningForeground,
        gitIgnoredOpacity: 0.55,
        sourceRoot: Palette.textBlue,
        testSourceRoot: Palette.textGreen,
        resourcesFolder: Palette.actionsYellow
    )
}
