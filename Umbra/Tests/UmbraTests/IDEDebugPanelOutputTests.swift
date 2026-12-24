import AppKit
import SwiftUI
@testable import Umbra
import XCTest

/// Program output belongs to the Console tab: the Debug window's toolbar, frames and variables are not
/// rebuilt for a printed line. Offscreen window, `IDEBodyDiagnostics` counts.
@MainActor
final class IDEDebugPanelOutputTests: XCTestCase, @unchecked Sendable {
    private var workspace: IDEWorkspace?
    private var window: NSWindow?

    override func tearDown() async throws {
        await MainActor.run {
            window?.contentView = nil
            window?.close()
            window = nil
            workspace?.teardown()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
    }

    func testOutputDoesNotReEvaluateTheDebugPanel() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let workspace = IDEWorkspace()
        self.workspace = workspace
        let host = NSHostingView(rootView: IDEDebugPanel().environment(workspace).frame(width: 900, height: 300))
        let window = NSWindow(
            contentRect: NSRect(x: -4_000, y: -4_000, width: 900, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        self.window = window
        host.layoutSubtreeIfNeeded()
        await settle()

        let before = IDEBodyDiagnostics.count("IDEDebugPanel")
        XCTAssertGreaterThan(before, 0, "the panel did not draw")
        let console = workspace.debugger.java.console
        for index in 0..<20 {
            console.append(stream: .out, text: "line \(index)", partial: false)
            await settle()
        }
        XCTAssertTrue(console.hasUnread, "the Console tab is not showing, so its dot must be waiting")
        XCTAssertEqual(IDEBodyDiagnostics.count("IDEDebugPanel"), before, "the panel follows the program's output")
    }

    private func settle() async {
        for _ in 0..<2 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}
