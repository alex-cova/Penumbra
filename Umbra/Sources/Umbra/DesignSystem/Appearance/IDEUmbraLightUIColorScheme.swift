import Foundation

/// A light companion to the default Umbra shell.
enum IDEUmbraLightUIColorScheme {
    static let shared = IDEUIColorScheme(
        id: "umbra-light",
        name: "Umbra Light",
        isDark: false,
        window: 0xE8E8EC,
        panel: 0xFFFFFF,
        panelBorder: 0xD4D4D8,
        card: 0xECECF0,
        workbench: 0xE8E8EC,
        sidebar: 0xF5F5F7,
        editor: 0xFFFFFF,
        tabBar: 0xF5F5F7,
        tabActive: 0xFFFFFF,
        tabHover: 0xECECF0,
        controlHover: 0xEFEFEF,
        panelFill: 0xE8E8EC,
        frameFill: 0xFFFFFF,
        border: 0xD4D4D8,
        accent: 0x3B82F6,
        run: 0x16A34A,
        foreground: 0x18181B,
        muted: 0x6B6B74,
        selectionAccent: 0x3B82F6,
        selectionOpacity: 0.20,
        error: 0xD82525,
        success: 0x15803D,
        warning: 0xB45309,
        gitModified: 0x9F6107,
        gitAdded: 0x15803D,
        gitUntracked: 0x15803D,
        gitConflict: 0xD82525,
        gitIgnoredOpacity: 0.55,
        sourceRoot: 0x326DCF,
        testSourceRoot: 0x11813A,
        resourcesFolder: 0xA75C05
    )
}
