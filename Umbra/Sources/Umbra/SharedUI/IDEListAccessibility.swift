import AppKit
import SwiftUI

/// Says something VoiceOver would not say on its own. The text is only built while VoiceOver runs.
@MainActor
enum IDEListSpeech {
    static func say(_ text: @autoclosure () -> String?) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let spoken = text(), !spoken.isEmpty else {
            return
        }
        AccessibilityNotification.Announcement(spoken).post()
    }
}

/// Speaks the row the arrow keys or type-select moved to. The app's lists keep the keyboard on the
/// scroll view and draw their own selection, so VoiceOver's focus never moves.
private struct IDESpokenSelection<ID: Equatable>: ViewModifier {
    let selection: ID?
    let isListFocused: Bool
    let title: (ID) -> String?

    func body(content: Content) -> some View {
        content.onChange(of: selection) { _, selection in
            guard isListFocused, let selection else {
                return
            }
            IDEListSpeech.say(title(selection))
        }
    }
}

extension View {
    /// For a focused list that draws its own selection: speaks `title` when `selection` changes.
    func ideSpeaksSelection<ID: Equatable>(
        _ selection: ID?, isListFocused: Bool, title: @escaping (ID) -> String?
    ) -> some View {
        modifier(IDESpokenSelection(selection: selection, isListFocused: isListFocused, title: title))
    }

    /// VoiceOver's actions for a row that is driven by tap gestures: pressing it does what a click
    /// does, and the named action does what a double-click does. Put it after the row's
    /// `accessibilityElement`, so the actions land on the row and not on its texts.
    func ideRowActions(
        openName: LocalizedStringKey = "Open",
        select: @escaping () -> Void,
        open: @escaping () -> Void
    ) -> some View {
        accessibilityAction(.default, select)
            .accessibilityAction(named: openName, open)
    }
}
