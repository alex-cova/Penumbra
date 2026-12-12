/// The window's side of `IDEWindowModeController`.
extension IDEWorkspace: IDEWindowModeHost {
    var startupMode: IDEStartupMode { preferences.startupMode }

    func releaseKeyFocus() {
        window?.makeFirstResponder(nil)
    }
}
