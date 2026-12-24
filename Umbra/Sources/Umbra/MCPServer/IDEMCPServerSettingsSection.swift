import AppKit
import SwiftUI

/// Settings ▸ Agent ▸ Agents & Integrations: controls Umbra's own embedded IDE MCP Server,
/// letting external AI clients (Claude Code, Claude Desktop, Cursor, etc.) inspect live editor
/// state, diagnostics, symbol intelligence, and (optionally) edits/builds over localhost.
struct IDEMCPServerSettingsSection: View {
    @Bindable var controller: IDEMCPServerController
    @State private var portMode: PortMode = .automatic
    @State private var fixedPortDraft: String = "49152"
    @State private var copiedKind: CopiedKind?

    private enum PortMode: String, CaseIterable, Identifiable {
        case automatic = "Automatic"
        case fixed = "Fixed"
        var id: String { rawValue }
    }

    private enum CopiedKind: Equatable {
        case http
        case stdio
    }

    init(controller: IDEMCPServerController = .shared) {
        self.controller = controller
        let initialPort = controller.configuredPort
        _portMode = State(initialValue: initialPort == 0 ? .automatic : .fixed)
        _fixedPortDraft = State(initialValue: initialPort == 0 ? "49152" : String(initialPort))
    }

    var body: some View {
        Section("Umbra IDE MCP Server") {
            Text(
                "Lets AI tools outside Umbra, such as Claude Code or Codex, read your open files, problems, symbols and Git changes. " +
                    "Only programs on this Mac that have the access token can connect."
            )
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)

            Toggle("Enable Umbra IDE MCP Server", isOn: $controller.isEnabled)

            statusRow

            Picker("Port", selection: $portMode) {
                ForEach(PortMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: portMode) { _, newMode in
                switch newMode {
                case .automatic:
                    controller.configuredPort = 0
                case .fixed:
                    applyFixedPort()
                }
            }

            if portMode == .fixed {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    IDETextField(
                        text: $fixedPortDraft,
                        placeholder: "1024–65535",
                        font: IDEAppearance.Typography.monoSmall
                    )
                    .frame(width: 120)
                    Button("Apply Port") { applyFixedPort() }
                        .disabled(parsedFixedPort == nil || parsedFixedPort == controller.configuredPort)
                }
                Text("Fixed ports must be between 1024 and 65535. Changing the port restarts the server.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }

            Toggle("Allow File Edits and Renames", isOn: $controller.allowEdits)
            Text("""
                Adds the `edit_file` and `rename_symbol` tools. You can undo every edit, and Local History keeps the \
                earlier text. Files outside the project, protected files and files with secrets cannot be changed.
                """)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            Toggle("Allow Builds and Tests", isOn: $controller.allowBuilds)
            Text("Adds the `run_build` and `run_tests` tools. They run only in projects you have trusted.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            HStack(spacing: IDEAppearance.Spacing.sm) {
                Button(copiedKind == .stdio ? "Copied" : "Copy Command Setup") {
                    copyToPasteboard(controller.stdioClientConfigJSON(), kind: .stdio)
                }

                Button(copiedKind == .http ? "Copied" : "Copy HTTP Setup") {
                    if let snippet = controller.httpClientConfigJSON() {
                        copyToPasteboard(snippet, kind: .http)
                    }
                }
                .disabled(controller.httpClientConfigJSON() == nil)

                Spacer(minLength: 0)

                Button("Replace Token") {
                    controller.rotateToken()
                }
                .disabled(!controller.status.isRunning)
            }

            Text("""
                Paste a setup into the other tool's MCP settings. Command Setup starts the `umbra-mcp` helper and suits \
                most tools. Replacing the token disconnects tools that use HTTP Setup until you copy it again.
                """)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            switch controller.status {
            case .stopped:
                Text("Stopped")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            case .running(_, let endpoint):
                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                    Text("Listening on \(endpoint)")
                        .font(IDEAppearance.Typography.monoSmall)
                        .foregroundStyle(IDEAppearance.ColorToken.foreground)
                        .textSelection(.enabled)
                    Text("\(controller.activeSessionCount) connected \(controller.activeSessionCount == 1 ? "tool" : "tools")")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            case .failed(let message):
                Text("Could not start: \(message)")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
            Spacer(minLength: 0)
        }
    }

    private var statusColor: Color {
        switch controller.status {
        case .stopped:
            IDEAppearance.ColorToken.muted
        case .running:
            IDEAppearance.ColorToken.success
        case .failed:
            IDEAppearance.ColorToken.error
        }
    }

    private var parsedFixedPort: Int? {
        guard let value = Int(fixedPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1024...65535).contains(value)
        else { return nil }
        return value
    }

    private func applyFixedPort() {
        guard let port = parsedFixedPort else { return }
        controller.configuredPort = port
    }

    private func copyToPasteboard(_ text: String, kind: CopiedKind) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedKind = kind
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if copiedKind == kind {
                copiedKind = nil
            }
        }
    }
}
