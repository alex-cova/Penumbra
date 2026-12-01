import AppKit
@testable import Umbra
import XCTest

/// Increase Contrast is announced on NSWorkspace's own notification center. The preferences
/// listen there, so turning it on or off while Umbra runs re-themes the editor.
@MainActor
final class IDEIncreaseContrastObserverTests: XCTestCase {
    func testTheAccessibilityNotificationOnTheWorkspaceCenterRebuildsTheTheme() async throws {
        let preferences = IDEPreferences.shared
        let before = preferences.accessibilityRethemeCount
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared
        )
        let deadline = Date().addingTimeInterval(2)
        while preferences.accessibilityRethemeCount == before, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(preferences.accessibilityRethemeCount, before + 1)
    }
}
