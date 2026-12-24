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
                "Expose Umbra's live editor buffers, diagnostics, code intelligence, and git state to external MCP clients " +
                    "over an authenticated loopback-only HTTP endpoint (127.0.0.1) or via the bundled `umbra-mcp` stdio bridge. " +
                    "Off by default."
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

            Toggle("Allow file edits and refactoring (`edit_file`, `rename_symbol`)", isOn: $controller.allowEdits)
            Text("Edits go through Umbra's undoable buffer pipeline, Local History, PathJail, SecretFilePolicy, and WriteProtection.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            Toggle("Allow project builds and tests (`run_build`, `run_tests`)", isOn: $controller.allowBuilds)
            Text("Runs through Umbra's Gradle, Maven, or active project system runner and still enforces Umbra's project trust store.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            HStack(spacing: IDEAppearance.Spacing.sm) {
                Button(copiedKind == .stdio ? "Copied Stdio Config" : "Copy Stdio (`umbra-mcp`) Config") {
                    copyToPasteboard(controller.stdioClientConfigJSON(), kind: .stdio)
                }

                Button(copiedKind == .http ? "Copied HTTP Config" : "Copy HTTP Config") {
                    if let snippet = controller.httpClientConfigJSON() {
                        copyToPasteboard(snippet, kind: .http)
                    }
                }
                .disabled(controller.httpClientConfigJSON() == nil)

                Spacer(minLength: 0)

                Button("Rotate Token") {
                    controller.rotateToken()
                }
                .disabled(!controller.status.isRunning)
            }

            Text("Rotating the token disconnects active HTTP sessions and updates `mcp-server.json` (`0600`) for `umbra-mcp`.")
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
                    Text("\(controller.activeSessionCount) active stateful \(controller.activeSessionCount == 1 ? "session" : "sessions")")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            case .failed(let message):
                Text("Failed: \(message)")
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
