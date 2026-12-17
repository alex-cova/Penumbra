import AppKit
import XCTest
@testable import Umbra

/// `IDEWorkspace.isFullScreen` mirrors the window's style mask. When it is stale and true in a normal
/// window, `IDEWindowChrome` reads the titlebar as a native tab bar and drops the toolbar row a line.
@MainActor
final class IDEWindowFullScreenStateTests: XCTestCase {
    func testWindowUpdateCorrectsAStaleFullScreenFlag() {
        let wasPersistenceEnabled = IDEWorkspace.isSessionPersistenceEnabled
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = wasPersistenceEnabled }

        let workspace = IDEWorkspace()
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let view = IDEWindowConfiguratorView()
        view.workspace = workspace
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.close()
            workspace.teardown()
            IDEWindowRegistry.shared.unregister(workspace)
        }
        XCTAssertFalse(workspace.isFullScreen)

        // An exit from full screen that this window got no resize or did-exit notification for.
        workspace.isFullScreen = true
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)

        XCTAssertFalse(workspace.isFullScreen)
    }
}
