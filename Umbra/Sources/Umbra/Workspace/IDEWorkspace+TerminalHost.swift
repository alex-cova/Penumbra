import AppKit
import Foundation

/// The window's side of `IDETerminalController`.
extension IDEWorkspace: IDETerminalHost {
    func resignEditorFirstResponder() {
        window?.makeFirstResponder(nil)
    }

    /// What the terminal and sidebar controllers ask of the window's mode.
    var isTerminalMode: Bool { mode.isTerminalMode }

    func leaveTerminalModeForEditor(focusEditor: Bool) {
        mode.leaveTerminalModeForEditor(focusEditor: focusEditor)
    }
}
