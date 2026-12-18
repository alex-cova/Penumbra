import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI

/// The chips in the composer card's bar (project and branch sit on the tray above it in AI mode): permission mode,
/// ACP mode, model/effort/speed (`IDEACPModelPicker`) and other options, context meter and model picker.
/// Restart Agent is in the header's provider menu. Extracted from `IDEAgentPanel`.
struct IDEAgentPanelChipRow: View {
    let agent: IDEAgentController
    let settings: IDEAgentSettings
    let isAIMode: Bool
    let openSettings: () -> Void

    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned

    private var chat: IDEAgentConversation { agent.shown(pinned) }
    private var choice: IDEAIModelChoice { chat.effectiveChoice }

    private func compactConversation() {
        let chat = chat
        Task { await chat.compact(focus: nil) }
    }

    /// How much the bar shows, from everything to what cannot be left out.
    enum Density: CaseIterable {
        /// Permission, the agent's options, the context ring and the model, as in Codex's message box.
        case full
        /// The options and the context ring fold into one `…` menu; the model's name is cut shorter.
        case compact
        /// As compact, with the permission shown as its icon only.
        case minimal
    }

    var density: Density = .full

    private var contextTint: Color {
        switch chat.contextFraction ?? 0 {
        case ..<0.75:
            IDEAppearance.ColorToken.muted
        case ..<0.9:
            .orange
        default:
            IDEAppearance.ColorToken.error
        }
    }

    /// The agent's options and the context ring behind one menu, when there is no room for them in the bar.
    private var overflow: some View {
        Menu {
            if let fraction = chat.contextFraction {
                Text("Context: \(Int((fraction * 100).rounded()))% · "
                    + "\(IDEAgentFormat.tokens(chat.contextTokens ?? 0)) of "
                    + "\(IDEAgentFormat.tokens(settings.contextWindow(for: choice) ?? 0)) tokens")
                Button("Summarize the Earlier Conversation", action: compactConversation)
                    .disabled(chat.isRunning || chat.isCompacting)
            }
            if chat.isACPConversation, !chat.acpDisplayedConfigOptions.isEmpty {
                Divider()
                IDEACPConfigItems(conversation: chat)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(contextTint)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More options and the context window")
        .accessibilityLabel("More options")
    }

    private var hasOverflow: Bool {
        chat.contextFraction != nil
            || (chat.isACPConversation && !chat.acpDisplayedConfigOptions.isEmpty)
    }

    /// Left: how the agent may act (permission, the agent's own mode, its other options). Right, beside send:
    /// the context ring and what answers (the model picker). The permission chip and the model picker stay in
    /// every density; only their size and the rest give way (`ViewThatFits` in `IDEAgentFieldRowView`).
    var body: some View {
        HStack {
            IDEAgentPermissionChip(mode: chat.mode, showsTitle: density != .minimal) { chat.setMode($0) }
            if chat.isACPConversation {
                IDEACPModeChip(conversation: chat)
                if density == .full, !chat.acpDisplayedConfigOptions.isEmpty {
                    IDEACPConfigChip(conversation: chat)
                }
            }
            if !isAIMode {
                IDEAgentRepositoryPicker(conversation: chat).id(chat.id)
            }
            Spacer(minLength: IDEAppearance.Spacing.sm)
            if density == .full {
                if let fraction = chat.contextFraction {
                    IDEAgentContextMeter(
                        fraction: fraction, tokens: chat.contextTokens ?? 0,
                        window: settings.contextWindow(for: choice) ?? 0,
                        isBusy: chat.isRunning || chat.isCompacting,
                        compact: compactConversation
                    )
                }
            } else if hasOverflow {
                overflow
            }
            if chat.isACPConversation {
                if chat.acpShowsModelPicker {
                    IDEACPModelPicker(conversation: chat)
                }
            } else if isAIMode {
                IDEAIModelPicker(
                    settings: settings, choice: choice, mode: .code,
                    onSelect: { workspace.aiMode.selectModel($0, for: .code, in: pinned) },
                    onManage: { workspace.aiMode.isModelsPresented = true },
                    maxLabelWidth: density == .full ? 220 : density == .compact ? 130 : 90)
            } else {
                IDEAgentModelChip(
                    settings: settings, openSettings: openSettings,
                    maxWidth: density == .full ? 180 : density == .compact ? 110 : 80)
            }
        }
    }
}
