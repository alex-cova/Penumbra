import AppKit

/// Recolours a read-only console (Run, Project, Debug) when the colour scheme changes. The colours
/// are attributes of the text, so they are set again in place: the characters stay, and with them the
/// reader's selection and scroll position.
@MainActor
enum IDEConsoleAppearance {
    /// The views around the text, and its links.
    static func applyChrome(to textView: NSTextView) {
        textView.enclosingScrollView?.backgroundColor = IDEAppearance.NSToken.editor
        textView.backgroundColor = IDEAppearance.NSToken.editor
        textView.insertionPointColor = IDEAppearance.NSToken.foreground
        if var link = textView.linkTextAttributes {
            link[.foregroundColor] = IDEAppearance.NSToken.accent
            textView.linkTextAttributes = link
        }
    }

    /// Colours consecutive pieces of `storage`, the first starting at `start`.
    static func recolor(_ storage: NSTextStorage, from start: Int = 0, pieces: some Sequence<(length: Int, color: NSColor)>) {
        storage.beginEditing()
        defer { storage.endEditing() }
        var location = start
        for piece in pieces {
            let range = NSIntersectionRange(
                NSRange(location: location, length: piece.length), NSRange(location: 0, length: storage.length))
            if range.length > 0 { storage.addAttribute(.foregroundColor, value: piece.color, range: range) }
            location += piece.length
        }
    }
}
