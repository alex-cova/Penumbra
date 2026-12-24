import Foundation

/// WCAG 2 contrast between opaque sRGB colours, and the smallest change that makes one readable on another.
enum IDEColorContrast {
    /// The least a text colour may have against what it is drawn on.
    static let text = 4.5

    static func ratio(_ first: UInt32, _ second: UInt32) -> Double {
        let lighter = max(luminance(first), luminance(second)), darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// `color` unchanged when it already reads on `surface`, otherwise moved towards white or black (whichever
    /// is further from `surface`) in small steps until it does, so it keeps as much of its hue as it can.
    static func readable(_ color: UInt32, on surface: UInt32, minimum: Double = text) -> UInt32 {
        let target: UInt32 = ratio(0xFFFFFF, surface) >= ratio(0x000000, surface) ? 0xFFFFFF : 0x000000
        var amount = 0.0
        var result = color
        while ratio(result, surface) < minimum, amount < 1 {
            amount += 0.05
            result = IDEUIColorTint.composite(rgb: target, alpha: min(amount, 1), over: color)
        }
        return result
    }

    private static func luminance(_ color: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((color >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}

extension IDEUIColorScheme {
    /// The selection as it looks on a panel.
    var selectionOnPanel: UInt32 {
        IDEUIColorTint.composite(rgb: selectionAccent, alpha: selectionOpacity, over: panel)
    }

    /// The colour of `role` strengthened, if it has to be, to read on a selected row.
    func onSelection(_ role: KeyPath<IDEUIColorScheme, UInt32>) -> UInt32 {
        IDEColorContrast.readable(self[keyPath: role], on: selectionOnPanel)
    }

    /// White on an accent fill, or black where the accent is too light for white.
    var onAccent: UInt32 { IDEColorContrast.ratio(0xFFFFFF, accent) >= 3 ? 0xFFFFFF : 0x000000 }
}
