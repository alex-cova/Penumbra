import SwiftUI

struct IDEDockerPreferencesPane: View {
    @AppStorage(IDEDockerCLI.executablePreferenceKey) private var executable = ""

    var body: some View {
        IDESettingsSection("Docker CLI", footer: "Leave the path blank to find Docker automatically.") {
            IDESettingsRow("Executable") {
                IDETextField(text: $executable, placeholder: "/usr/local/bin/docker", font: IDEAppearance.Typography.monoSmall)
                    .accessibilityLabel("Docker executable path")
            }
        }
    }
}
