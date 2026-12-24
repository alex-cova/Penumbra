import SwiftUI

/// Shell colors for Umbra's chrome: sidebars, tabs, panels, status bar, and the gaps between them.
/// Editor syntax themes stay separate in Penumbra's ``ThemeCatalog``.
struct IDEUIColorScheme: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let isDark: Bool

    let window: UInt32
    let panel: UInt32
    private(set) var panelBorder: UInt32
    let card: UInt32
    let workbench: UInt32
    let sidebar: UInt32
    let editor: UInt32
    let tabBar: UInt32
    let tabActive: UInt32
    let tabHover: UInt32
    let controlHover: UInt32
    /// A fill that has to show on a floating panel: the selected tab of a strip, an input well.
    let panelFill: UInt32
    /// The same on the window frame and the workbench: an active titlebar button, the selected Settings page.
    let frameFill: UInt32
    private(set) var border: UInt32
    let accent: UInt32
    let run: UInt32
    private(set) var foreground: UInt32
    private(set) var muted: UInt32
    let selectionAccent: UInt32
    private(set) var selectionOpacity: Double
    let error: UInt32
    /// Status text and icons: something worked, or needs a look. Readable on `editor` and `panel`.
    let success: UInt32
    let warning: UInt32
    let gitModified: UInt32
    let gitAdded: UInt32
    let gitUntracked: UInt32
    let gitConflict: UInt32
    private(set) var gitIgnoredOpacity: Double
    let sourceRoot: UInt32
    let testSourceRoot: UInt32
    let resourcesFolder: UInt32

    /// The same scheme for the system's Increase Contrast setting: secondary text close to the main
    /// text, and edges that can be seen.
    func withIncreasedContrast() -> IDEUIColorScheme {
        var scheme = self
        scheme.foreground = Self.blend(foreground, toward: isDark ? 0xFFFFFF : 0x000000, by: 0.6)
        scheme.muted = Self.blend(muted, toward: scheme.foreground, by: 0.7)
        scheme.border = Self.blend(border, toward: scheme.foreground, by: 0.45)
        scheme.panelBorder = Self.blend(panelBorder, toward: scheme.foreground, by: 0.45)
        scheme.selectionOpacity = min(selectionOpacity * 1.6, 0.6)
        scheme.gitIgnoredOpacity = 1
        return scheme
    }

    private static func blend(_ color: UInt32, toward target: UInt32, by amount: Double) -> UInt32 {
        [16, 8, 0].reduce(into: UInt32(0)) { result, shift in
            let from = Double((color >> UInt32(shift)) & 0xFF), to = Double((target >> UInt32(shift)) & 0xFF)
            result |= UInt32((from + (to - from) * amount).rounded()) << UInt32(shift)
        }
    }
}

enum IDEUIColorSchemeCatalog {
    static let defaultID = IDEUmbraUIColorScheme.shared.id

    static let all: [IDEUIColorScheme] = [
        IDEUmbraUIColorScheme.shared,
        IDEVisualStudioDarkUIColorScheme.shared,
        IDEUmbraLightUIColorScheme.shared,
        IDEReSharperDayUIColorScheme.shared
    ]

    static func scheme(id: String) -> IDEUIColorScheme {
        all.first { $0.id == id } ?? IDEUmbraUIColorScheme.shared
    }

    static func schemes(preferringDark: Bool) -> [IDEUIColorScheme] {
        all.filter { $0.isDark == preferringDark } + all.filter { $0.isDark != preferringDark }
    }
}
