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
            IDEPreferencesPane(domain: .swift) { preferences, _ in
                Group {
                    IDESwiftServerSettings()
                    IDESwiftCompletionSettings(preferences: preferences)
                }
            },
            IDEPreferencesPane(domain: .swiftUIPreview) { _, _ in IDESwiftUIPreviewSettingsPage() }
        ]
    }
}

private struct IDESwiftCompletionSettings: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection(
            "Postfix Completion",
            footer: "Type .if, .guardlet, .for, .let and so on after an expression. The expansion key is the one set on the Java page; ⌘J in the IntelliJ keymap lists what applies."
        ) {
            IDESettingsToggle("Enable Postfix Completion", isOn: $preferences.swiftPostfix)
        }
    }
}

private struct IDESwiftServerSettings: View {
    @AppStorage(IDELanguageServerHost.enabledDefaultsKey) private var enabled = true
    @AppStorage(IDESourceKitServer.pathKey) private var path = ""
    @AppStorage(IDESwiftToolchain.pathKey) private var toolchain = ""
    @AppStorage(IDESourceKitServer.semanticColoursKey) private var semanticColours = true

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
            IDESettingsToggle(
                "Semantic colours from SourceKit-LSP", isOn: $semanticColours,
                detail: "Painted over Umbra's own. Takes effect in windows opened afterwards.")
            IDEServerPathField(title: "sourcekit-lsp", path: $path)
        }
        IDESwiftToolSettings()
        IDESwiftInspectionsSettings()
    }
}

private struct IDESwiftToolSettings: View {
    @AppStorage(IDESwiftTools.formatterKey) private var formatter = IDESwiftTools.FormatterChoice.automatic.rawValue
    @AppStorage(IDESwiftTools.lintKey) private var lint = IDESwiftTools.LintChoice.automatic.rawValue
    @AppStorage(IDESwiftTools.hidesDuplicatesKey) private var hidesDuplicates = false
    @AppStorage(IDESwiftTools.swiftFormatPathKey) private var formatterPath = ""
    @AppStorage(IDESwiftTools.swiftLintPathKey) private var lintPath = ""

    var body: some View {
        IDESettingsSection(
            "Formatting and Linting",
            footer: "Automatic uses swift-format in a project with a .swift-format and SwiftLint in one with a .swiftlint.yml. " +
                "Both run only in a folder you have trusted. SwiftLint reads a file after you save or open it."
        ) {
            IDESettingsPicker("Formatter", selection: $formatter) {
                Text("Automatic").tag(IDESwiftTools.FormatterChoice.automatic.rawValue)
                Text("Built-in").tag(IDESwiftTools.FormatterChoice.builtIn.rawValue)
                Text("swift-format").tag(IDESwiftTools.FormatterChoice.swiftFormat.rawValue)
            }
            IDEServerPathField(title: "swift-format", path: $formatterPath)
            IDESettingsPicker("SwiftLint", selection: $lint) {
                Text("Automatic").tag(IDESwiftTools.LintChoice.automatic.rawValue)
                Text("Off").tag(IDESwiftTools.LintChoice.off.rawValue)
                Text("On").tag(IDESwiftTools.LintChoice.on.rawValue)
            }
            IDEServerPathField(title: "swiftlint", path: $lintPath)
            IDESettingsToggle("Hide built-in inspections that SwiftLint also reports", isOn: $hidesDuplicates)
        }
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
