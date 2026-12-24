import Foundation

/// ReSharper Day from JetBrains' Rider theme pack (`ReSharperDay.theme.json`).
enum IDEReSharperDayUIColorScheme {
    private enum Palette {
        static let gray1: UInt32 = 0x000000
        static let gray2: UInt32 = 0x262626
        static let gray6: UInt32 = 0x727272
        static let gray7: UInt32 = 0x858585
        static let gray12: UInt32 = 0xECECEC
        static let gray13: UInt32 = 0xF7F7F7
        static let gray14: UInt32 = 0xFFFFFF
        static let blue4: UInt32 = 0x3574F0
        static let blue11: UInt32 = 0xD4E2FF
        static let green4: UInt32 = 0x208A3C
        static let green5: UInt32 = 0x369650
        /// Rider's blue4, green4, red4 and yellow2, darkened just enough to be text: 4.5:1 on the panel.
        static let textBlue: UInt32 = 0x316BDD
        static let textGreen: UInt32 = 0x1E8238
        static let textRed: UInt32 = 0xCE3746
        static let textYellow: UInt32 = 0x9D6503
        static let yellow4: UInt32 = 0xFFAF0F
        static let windowsPopupBorder: UInt32 = 0xB9BDC9
        static let blackTint12: UInt32 = 0x00000012
    }

    static let shared: IDEUIColorScheme = {
        let editor = Palette.gray14
        return IDEUIColorScheme(
            id: "resharper-day",
            name: "ReSharper Day",
            isDark: false,
            window: Palette.gray12,
            panel: Palette.gray13,
            panelBorder: Palette.windowsPopupBorder,
            card: Palette.gray12,
            workbench: Palette.gray12,
            sidebar: Palette.gray13,
            editor: editor,
            tabBar: Palette.gray14,
            tabActive: Palette.gray14,
            tabHover: Palette.gray12,
            controlHover: IDEUIColorTint.composite(Palette.blackTint12, over: editor),
            panelFill: 0xE4E4E4,
            frameFill: Palette.gray14,
            border: Palette.gray12,
            accent: Palette.blue4,
            run: Palette.green4,
            foreground: Palette.gray2,
            // Rider uses 0x858585, which is 3.4:1 on the panel; text needs 4.5:1.
            muted: 0x6E6E6E,
            selectionAccent: Palette.blue11,
            selectionOpacity: 1,
            error: Palette.textRed,
            success: 0x1D7D36,
            warning: 0x9A5D00,
            gitModified: Palette.textBlue,
            gitAdded: Palette.textGreen,
            gitUntracked: 0x2A7F42,
            gitConflict: 0x9A5D00,
            gitIgnoredOpacity: 0.55,
            sourceRoot: Palette.textBlue,
            testSourceRoot: Palette.textGreen,
            resourcesFolder: Palette.textYellow
        )
    }()
}
