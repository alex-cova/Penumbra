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

    /// How a copy of several selections divides into them, so a paste can give each caret its own piece back.
    static let piecesType = NSPasteboard.PasteboardType("com.penumbra.selection-pieces")

    /// Writes `pieces` joined by `separator`, remembering where each one ends.
    func setPieces(_ pieces: [String], separator: String, isLineCopy: Bool = false) {
        setString(pieces.joined(separator: separator), isLineCopy: isLineCopy)
        guard pieces.count > 1 else { return }
        let lengths = [separator.utf16.count] + pieces.map(\.utf16.count)
        NSPasteboard.general.setString(lengths.map(String.init).joined(separator: ","), forType: Self.piecesType)
    }

    /// The pieces of a copy of several selections, or `nil` when the contents are anything else or do not add up.
    var pieces: [String]? {
        guard let text = string as NSString?,
              let lengths = NSPasteboard.general.string(forType: Self.piecesType)?.split(separator: ",").map({ Int($0) ?? -1 }),
              lengths.count > 2, lengths.allSatisfy({ $0 >= 0 && $0 <= text.length }),
              lengths.dropFirst().reduce(0, +) + lengths[0] * (lengths.count - 2) == text.length else { return nil }
        var location = 0
        return lengths.dropFirst().map { length in
            defer { location += length + lengths[0] }
            return text.substring(with: NSRange(location: location, length: length))
        }
    }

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
