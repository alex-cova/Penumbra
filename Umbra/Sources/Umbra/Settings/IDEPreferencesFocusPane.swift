import SwiftUI

/// The "Writing Modes" section of Settings ▸ Editor.
struct IDEPreferencesFocusPane: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection("Writing Modes") {
            IDESettingsToggle(
                "Typewriter Scrolling",
                isOn: $preferences.isTypewriterScrollingEnabled,
                detail: "Keeps the active line vertically centered."
            )
            IDESettingsToggle(
                "Distraction-Free Mode",
                isOn: $preferences.isDistractionFreeModeEnabled,
                detail: "Fades everything around the text after a short idle period."
            )
            IDESettingsToggle(
                "Focus Mode",
                isOn: $preferences.isFocusModeEnabled,
                detail: "Dims text outside the current sentence or paragraph."
            )
            IDESettingsToggle(
                "Fade Toolbars in Focus Mode",
                isOn: $preferences.isFocusModeToolbarFadeEnabled,
                detail: "While Focus Mode is on, typing fades the toolbar and status bar out; moving the mouse or pausing brings them back."
            )
            .disabled(!preferences.isFocusModeEnabled)
        }
    }
}
