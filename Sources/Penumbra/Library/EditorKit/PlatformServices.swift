@preconcurrency import AppKit
import Foundation

public final class EditorPasteboard: @unchecked Sendable {
    public static let general = EditorPasteboard()
    public var string: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
        }
    }
    /// Marks text copied as whole lines (a copy with no selection); pasting it inserts lines above the caret.
    static let lineCopyType = NSPasteboard.PasteboardType("com.penumbra.line-copy")

    /// Writes `string`; any earlier marker is cleared with the rest of the pasteboard.
    func setString(_ string: String, isLineCopy: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        if isLineCopy { NSPasteboard.general.setString("1", forType: Self.lineCopyType) }
    }

    /// True when the current contents were written by a line copy (and nothing has replaced them since).
    var isLineCopy: Bool {
        NSPasteboard.general.types?.contains(Self.lineCopyType) == true
    }

    public var hasStrings: Bool {
        NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue])
    }
}

public final class EditorScreen: @unchecked Sendable {
    public static let main = EditorScreen()
    public var scale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }
}
