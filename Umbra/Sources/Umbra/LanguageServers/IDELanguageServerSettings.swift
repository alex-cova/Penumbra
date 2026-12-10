import SwiftUI

extension IDEPreferencesDomain {
    static let swift = IDEPreferencesDomain(
        id: "swift", title: "Swift", symbol: "swift",
        searchTerms: ["sourcekit", "sourcekit-lsp", "toolchain", "lsp"]
    )
}

extension IDESwiftModule {
    var preferencePanes: [IDEPreferencesPane] {
        [
            IDEPreferencesPane(domain: .swift) { _, _ in IDESwiftServerSettings() },
            IDEPreferencesPane(domain: .swiftUIPreview) { _, _ in IDESwiftUIPreviewSettingsPage() }
        ]
    }
}

private struct IDESwiftServerSettings: View {
    @AppStorage(IDELanguageServerHost.enabledDefaultsKey) private var enabled = true
    @AppStorage(IDESourceKitServer.pathKey) private var path = ""
    @AppStorage(IDESwiftToolchain.pathKey) private var toolchain = ""

    var body: some View {
        IDESettingsSection(
            "Toolchain",
            footer: "SwiftPM sync and build run this swift. Leave the path empty to use the first swift on PATH, then /usr/bin/swift."
        ) {
            IDEServerPathField(title: "swift", path: $toolchain)
        }
        IDESettingsSection(
            "SourceKit-LSP",
            footer: "Compiler completion, navigation and diagnostics. Leave the path empty to use xcrun, then /usr/bin/sourcekit-lsp. The server " +
                "starts only after you trust the folder."
        ) {
            IDESettingsToggle("Use SourceKit-LSP", isOn: $enabled)
            IDEServerPathField(title: "sourcekit-lsp", path: $path)
        }
        IDESwiftInspectionsSettings()
    }
}

struct IDETypeScriptServerSettings: View {
    @AppStorage(IDELanguageServerHost.enabledDefaultsKey) private var enabled = true
    @AppStorage(IDETypeScriptServer.pathKey) private var path = ""

    var body: some View {
        IDESettingsSection(
            "TypeScript Language Server",
            footer: "Uses the project's TypeScript when node_modules has one. Leave the path empty to use node_modules/.bin, then PATH. The server " +
                "starts only after you trust the folder."
        ) {
            IDESettingsToggle("Use TypeScript Language Server", isOn: $enabled)
            IDEServerPathField(title: "typescript-language-server", path: $path)
        }
    }
}

struct IDEPythonServerSettings: View {
    @AppStorage(IDELanguageServerHost.enabledDefaultsKey) private var enabled = true
    @AppStorage(IDEPythonServer.pathKey) private var path = ""

    var body: some View {
        IDESettingsSection(
            "Python Language Server",
            footer: "Completion, navigation and diagnostics through pylsp. Leave the path empty to use the folder's virtualenv (.venv or venv), " +
                "then PATH. The server starts only after you trust the folder."
        ) {
            IDESettingsToggle("Use Python Language Server", isOn: $enabled)
            IDEServerPathField(title: "pylsp", path: $path)
        }
    }
}

private struct IDEServerPathField: View {
    let title: String
    @Binding var path: String

    var body: some View {
        LabeledContent(title) {
            IDETextField(text: $path, placeholder: "Path", font: IDEAppearance.Typography.monoSmall)
        }
    }
}
