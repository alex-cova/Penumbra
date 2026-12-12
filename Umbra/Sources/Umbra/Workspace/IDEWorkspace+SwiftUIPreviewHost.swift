/// The window's side of `IDESwiftUIPreviewController`: every requirement is a member the window
/// already has (the active tab, the open buffers, the SwiftPM and Xcode systems, Problems).
extension IDEWorkspace: IDESwiftUIPreviewHost {}
