import AppKit
import Foundation

/// The window's side of `IDETerminalController`.
extension IDEWorkspace: IDETerminalHost {
    func resignEditorFirstResponder() {
        window?.makeFirstResponder(nil)
    }
}
