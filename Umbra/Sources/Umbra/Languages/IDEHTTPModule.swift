import Penumbra
import SwiftUI

/// `.http` files: Send Request / Show Response commands, the HTTP menu and the HTTP Response tool
/// window. Completion and the gutter send buttons are the `umbra.http` language service and
/// `IDEWorkspace.refreshHTTPGutter`.
struct IDEHTTPModule: IDELanguageModule {
    static let id = "http"
    var id: String { Self.id }

    func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
        [
            EditorCommand(id: "app.http.sendRequest", title: "HTTP: Send Request", group: "HTTP", menu: .sendHTTPRequest,
                          action: { [weak workspace] in workspace?.sendActiveHTTPRequest() }),
            EditorCommand(id: "app.http.repeatRequests", title: "HTTP: Repeated Requests", group: "HTTP",
                          action: { [weak workspace] in workspace?.presentActiveHTTPLoadSheet(.repeated) }),
            EditorCommand(id: "app.http.benchmark", title: "HTTP: Benchmark", group: "HTTP",
                          action: { [weak workspace] in workspace?.presentActiveHTTPLoadSheet(.benchmark) }),
            EditorCommand(id: "app.http.runAll", title: "HTTP: Run All Requests", group: "HTTP",
                          action: { [weak workspace] in workspace?.runAllHTTPRequests() }),
            EditorCommand(id: "app.http.copyAsCurl", title: "HTTP: Copy as cURL", group: "HTTP",
                          action: { [weak workspace] in workspace?.copyActiveHTTPRequestAsCurl() }),
            EditorCommand(id: "app.http.showResponse", title: "HTTP: Show Response", group: "HTTP",
                          action: { [weak workspace] in workspace?.showHTTPResponse() }),
            EditorCommand(id: "app.http.compareWithPrevious", title: "HTTP: Compare with Previous", group: "HTTP",
                          action: { [weak workspace] in workspace?.compareHTTPResponseWithPrevious() }),
            EditorCommand(id: "app.http.compareWithSavedFile", title: "HTTP: Compare with Saved File", group: "HTTP",
                          action: { [weak workspace] in workspace?.compareHTTPResponseWithSavedFile() }),
            EditorCommand(id: "app.http.copyBenchmarkMarkdown", title: "HTTP: Copy Benchmark Markdown", group: "HTTP",
                          action: { [weak workspace] in workspace?.copyHTTPBenchmarkMarkdown() }),
            EditorCommand(id: "app.http.saveBenchmarkJSON", title: "HTTP: Save Benchmark JSON", group: "HTTP",
                          action: { [weak workspace] in workspace?.saveHTTPBenchmarkJSON() }),
            EditorCommand(id: "app.http.saveBenchmarkCSV", title: "HTTP: Save Benchmark CSV", group: "HTTP",
                          action: { [weak workspace] in workspace?.saveHTTPBenchmarkCSV() }),
            EditorCommand(id: "app.http.refreshGraphQLSchema", title: "HTTP: Refresh GraphQL Schema", group: "HTTP",
                          action: { [weak workspace] in workspace?.refreshGraphQLSchema() })
        ]
    }

    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] {
        guard workspace.statusLanguage == "http", workspace.runEligibility.httpFileCanSend else { return [] }
        return [.button(
            id: "http.send", order: IDEToolbarItem.Order.send, systemImage: "paperplane.fill", help: "Send HTTP Request",
            tint: IDEAppearance.ColorToken.accent, action: { [weak workspace] in workspace?.sendActiveHTTPRequest() }
        )]
    }

    func statusItems(for workspace: IDEWorkspace) -> [IDEStatusItem] {
        guard workspace.statusLanguage == "http", workspace.httpSupport.isSending else { return [] }
        return [IDEStatusItem(id: "http.sending", placement: .leading, order: 100, content: AnyView(
            Button("Sending HTTP request…") { [weak workspace] in workspace?.showHTTPResponse() }
                .buttonStyle(.borderless)
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        ))]
    }

    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
        guard workspace.bottomTabs.isAvailable(.http) else { return [] }
        return [workspace.bottomToolWindow(.http, "network", "HTTP Response", nil, .blue, .trailingBottom, order: IDEToolWindow.Order.httpResponse)]
    }

    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard workspace.bottomTabs.isAvailable(.http) else { return [] }
        return [IDEBottomTabContribution(
            tab: .http, order: IDEBottomPanelTab.Order.http,
            item: { workspace in
                AnyView(IDEHTTPTabItem(
                    isSelected: workspace.bottomTabs.isSelected(.http),
                    isSending: workspace.httpSupport.isSending,
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.http) }
                ))
            },
            content: { workspace in
                if workspace.httpSupport.showsBenchmark {
                    AnyView(IDEHTTPBenchmarkView(
                        support: workspace.httpSupport,
                        fontName: workspace.preferences.fontName,
                        fontSize: workspace.preferences.fontSize
                    ))
                } else {
                    AnyView(IDEHTTPResponseView(
                        log: workspace.httpSupport.responseLog,
                        fontName: workspace.preferences.fontName,
                        fontSize: workspace.preferences.fontSize,
                        themeID: workspace.preferences.themeID
                    ))
                }
            },
            controls: { _ in AnyView(IDEHTTPConsoleControls()) }
        )]
    }

    /// Tools ▸ HTTP exists while an `.http` file is the selected tab.
    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] {
        guard workspace.statusLanguage == "http" else { return [] }
        return [IDEMenuContribution(id: "http.commands", menu: .tools, order: 200) { ref in
            AnyView(Menu("HTTP") { IDEHTTPCommands(ref: ref) })
        }]
    }
}

private struct IDEHTTPCommands: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Button("Send Request", systemImage: "paperplane.fill", action: { workspace?.sendActiveHTTPRequest() })
            .menuShortcut(.sendHTTPRequest, in: preset)
            .disabled(!(workspace?.runEligibility.httpFileCanSend ?? false))
        Button("Repeated Requests…", action: { workspace?.presentActiveHTTPLoadSheet(.repeated) })
            .disabled(!(workspace?.runEligibility.httpFileCanSend ?? false) || (workspace?.httpSupport.isSending ?? false))
        Button("Benchmark…", action: { workspace?.presentActiveHTTPLoadSheet(.benchmark) })
            .disabled(!(workspace?.runEligibility.httpFileCanSend ?? false) || (workspace?.httpSupport.isSending ?? false))
        Button("Run All Requests", action: { workspace?.runAllHTTPRequests() })
            .disabled(!(workspace?.runEligibility.httpFileCanSend ?? false) || (workspace?.httpSupport.isSending ?? false))
        Button("Copy as cURL", action: { workspace?.copyActiveHTTPRequestAsCurl() })
            .disabled(!(workspace?.runEligibility.httpFileCanSend ?? false))
        Button("Stop", action: { workspace?.httpSupport.cancel() })
            .disabled(!(workspace?.httpSupport.isSending ?? false))
        Button("Show Response", action: { workspace?.showHTTPResponse() })
            .disabled((workspace?.httpSupport.responseLog.lines.isEmpty ?? true) && !(workspace?.httpSupport.showsBenchmark ?? false))
        Button("Compare with Previous", action: { workspace?.compareHTTPResponseWithPrevious() })
            .disabled(!(workspace?.httpSupport.canCompareWithPrevious ?? false))
        Button("Compare with Saved File", action: { workspace?.compareHTTPResponseWithSavedFile() })
            .disabled(!(workspace?.httpSupport.canCompareWithSavedFile ?? false))
        Button("Copy Benchmark Markdown", action: { workspace?.copyHTTPBenchmarkMarkdown() })
            .disabled(!(workspace?.httpSupport.canExportBenchmark ?? false))
        Button("Save Benchmark JSON", action: { workspace?.saveHTTPBenchmarkJSON() })
            .disabled(!(workspace?.httpSupport.canExportBenchmark ?? false))
        Button("Save Benchmark CSV", action: { workspace?.saveHTTPBenchmarkCSV() })
            .disabled(!(workspace?.httpSupport.canExportBenchmark ?? false))
        Button("Refresh GraphQL Schema", action: { workspace?.refreshGraphQLSchema() })
    }
}

extension IDEBottomPanelTab {
    /// The response of the last `.http` request.
    static let http = IDEBottomPanelTab("http")
}
