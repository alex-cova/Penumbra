import AppKit

/// Speaks a row that was highlighted while the keyboard stayed somewhere else: the completion popup
/// under the caret, or the palette's results under its query field. VoiceOver follows the focused
/// view, so it says nothing about those on its own.
@MainActor
enum VoiceOverSpeech {
    /// Tests set this to hear what would be said, whether or not VoiceOver runs.
    static var listener: ((String) -> Void)?

    /// `text` is only built when someone listens.
    static func say(_ text: @autoclosure () -> String, from view: NSView) {
        guard listener != nil || NSWorkspace.shared.isVoiceOverEnabled else {
            return
        }
        let spoken = text()
        guard !spoken.isEmpty else {
            return
        }
        if let listener {
            listener(spoken)
            return
        }
        NSAccessibility.post(
            element: view.window ?? view, notification: .announcementRequested,
            userInfo: [.announcement: spoken, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }
}
