import AppKit

/// Remembers which view of a window had the keyboard, so an overlay can give it back when it closes.
@MainActor
public struct KeyboardFocusBookmark {
    private weak var window: NSWindow?
    private weak var view: NSView?

    /// Nil when no view of `window` has the keyboard. A text field's shared editor stands for the field.
    public init?(window: NSWindow?) {
        guard let window, let responder = window.firstResponder as? NSView else {
            return nil
        }
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            guard let field = editor.delegate as? NSView else {
                return nil
            }
            view = field
        } else {
            view = responder
        }
        self.window = window
    }

    /// Gives the keyboard back. False when the view has left the window, is hidden or refuses it.
    @discardableResult
    public func restore() -> Bool {
        guard let window, let view, view.window === window,
              !view.isHiddenOrHasHiddenAncestor, view.acceptsFirstResponder else { return false }
        return window.makeFirstResponder(view)
    }
}
