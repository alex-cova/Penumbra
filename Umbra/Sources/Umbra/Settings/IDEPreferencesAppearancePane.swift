import Penumbra
import SwiftUI

struct IDEPreferencesAppearancePane: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection("Color Scheme") {
            IDESettingsToggle(
                "Match System",
                isOn: $preferences.matchesSystemAppearance,
                detail: "Switches the UI and editor themes when macOS changes between light and dark."
            )
            if preferences.matchesSystemAppearance {
                uiThemePicker("Light UI Theme", selection: $preferences.appearancePair.light.ui, dark: false)
                editorThemePicker("Light Editor Theme", selection: $preferences.appearancePair.light.editor, dark: false)
                uiThemePicker("Dark UI Theme", selection: $preferences.appearancePair.dark.ui, dark: true)
                editorThemePicker("Dark Editor Theme", selection: $preferences.appearancePair.dark.editor, dark: true)
            } else {
                IDESettingsPicker("UI Theme", selection: $preferences.uiColorSchemeID) {
                    ForEach(IDEUIColorSchemeCatalog.schemes(preferringDark: true)) { scheme in
                        Text(scheme.name).tag(scheme.id)
                    }
                }
            }
        }

        IDESettingsSection("Interface") {
            IDESettingsPicker("UI Font", selection: $preferences.uiFontName) {
                ForEach(IDEUIFonts.choices(including: preferences.uiFontName), id: \.self) { familyName in
                    Text(familyName).tag(familyName)
                }
            }

            IDEPreferencesStepper(
                title: "UI Font Size",
                value: $preferences.uiFontSize,
                range: 10...24,
                step: 1,
                fractionLength: 0,
                valueWidth: 24
            )
        }

        IDESettingsSection("Welcome Page") {
            IDESettingsPicker("Background", selection: $preferences.welcomeBackground) {
                Section("Built-in") {
                    ForEach(IDEWelcomeBackground.allCases.filter { !$0.isReactBits }) { background in
                        Text(background.title).tag(background)
                    }
                }
                Section("React Bits") {
                    ForEach(IDEWelcomeBackground.allCases.filter(\.isReactBits)) { background in
                        Text(background.title).tag(background)
                    }
                }
            }

            IDESettingsToggle("Disable animation", isOn: $preferences.welcomeAnimationDisabled)
        }
    }

    private func uiThemePicker(_ title: String, selection: Binding<String>, dark: Bool) -> some View {
        IDESettingsPicker(title, selection: selection) {
            ForEach(IDEUIColorSchemeCatalog.all.filter { $0.isDark == dark }) { scheme in
                Text(scheme.name).tag(scheme.id)
            }
        }
    }

    private func editorThemePicker(_ title: String, selection: Binding<String>, dark: Bool) -> some View {
        IDESettingsPicker(title, selection: selection) {
            ForEach(ThemeCatalog.palettes(preferring: dark).filter { $0.isDark == dark }) { palette in
                Text(palette.name).tag(palette.id)
            }
        }
    }
}
