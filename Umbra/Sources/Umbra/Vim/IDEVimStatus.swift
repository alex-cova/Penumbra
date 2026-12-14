import Foundation
import Observation

/// What the status bar shows for Vim mode: the mode of the editor that last took a key, and the
/// command line or pending keys after it. One for the app; each window's status bar shows it
/// only when it belongs to that window.
@MainActor
@Observable
final class IDEVimStatus {
    static let shared = IDEVimStatus()

    /// `NORMAL`, `INSERT`, `VISUAL LINE`…, or `nil` when the editor that last took a key does not
    /// use Vim mode.
    private(set) var modeLabel: String?
    /// The command line while one is typed, else a macro being recorded, pending keys and the
    /// last message.
    private(set) var detail = ""
    /// Whether `detail` is a command line being typed (shown in the accent color).
    private(set) var isCommandLine = false
    /// The window the status belongs to. Kept as an identifier rather than a weak reference so
    /// observation stays simple; the window is only compared, never used.
    private(set) var windowID: ObjectIdentifier?

    func update(modeLabel: String?, detail: String, isCommandLine: Bool, window: AnyObject?) {
        let id = window.map { ObjectIdentifier($0) }
        if self.modeLabel != modeLabel { self.modeLabel = modeLabel }
        if self.detail != detail { self.detail = detail }
        if self.isCommandLine != isCommandLine { self.isCommandLine = isCommandLine }
        if windowID != id { windowID = id }
    }

    /// Clears the status if it belongs to `window` (Vim mode turned off).
    func clear(window: AnyObject?) {
        guard let window, windowID == ObjectIdentifier(window) else { return }
        update(modeLabel: nil, detail: "", isCommandLine: false, window: nil)
    }
}
