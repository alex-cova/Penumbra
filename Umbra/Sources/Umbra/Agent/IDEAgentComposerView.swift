import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI

/// The agent panel's composer: status, queued messages, suggestions and the field row (whose card holds the
/// image chips and the browser-notes chip). Extracted from `IDEAgentPanel` so the panel body stays a
/// composition of subviews.
struct IDEAgentComposerView: View, Equatable {
    let agent: IDEAgentController
    let settings: IDEAgentSettings
    let isAIMode: Bool
    let composerState: IDEAgentComposerState
    @Binding var composerHeight: CGFloat
    @Binding var acceptRequest: Int
    @Binding var lastEscape: Date?
    let openSettings: () -> Void
    /// Whether the card of the decision the chat waits on is on screen (the banner lane stands in for it when not).
    var isPendingCardVisible = true
    /// The chat the panel is pinned to, or nil when it follows the selection. Part of `==`: the environment value the
    /// views below read cannot be seen from there.
    var pinned: IDEAgentConversation?
    /// Scrolls the transcript to an entry.
    var showEntry: (UUID) -> Void = { _ in }

    @Environment(IDEWorkspace.self) private var workspace

    /// The panel's body runs for every streamed flush, because it reads the transcript, and builds this view again
    /// each time with new closures. Only what is passed by value decides whether the message box has anything new;
    /// the bindings and everything it reads from `agent` and `composerState` notify it themselves. Without this
    /// the box was redrawn for every flush (`IDEAgentStreamingCostTests`).
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agent === rhs.agent && lhs.settings === rhs.settings && lhs.composerState === rhs.composerState
            && lhs.isAIMode == rhs.isAIMode && lhs.isPendingCardVisible == rhs.isPendingCardVisible && lhs.pinned === rhs.pinned
    }

    private var chat: IDEAgentConversation { agent.shown(pinned) }
    private var choice: IDEAIModelChoice { chat.effectiveChoice }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            let _ = IDEBodyDiagnostics.note("IDEAgentComposerView")
            let presentation = chat.runPresentation(isPendingCardVisible: isPendingCardVisible)
            IDEAgentToastLane(agent: agent, isHeld: !presentation.allowsToast)
            if !chat.hasConsent {
                IDEAgentDisclosureCard(settings: settings, provider: choice.provider)
            }
            IDEAgentRunStatusLane(
                presentation: presentation,
                decide: { chat.decide(callID: $0, $1) }, stop: { chat.stop() }, retryNow: { chat.retryNow() },
                retryFailed: { chat.retry() }, resume: { chat.resume() }, showEntry: showEntry)
            if !chat.queue.isEmpty {
                IDEAgentQueuedMessages(conversation: chat) { agent.showToast($0) }
            }
            if composerState.isShowingSuggestions {
                IDEAgentSuggestionList(state: composerState) { index in
                    composerState.selectedIndex = index
                    acceptRequest += 1
                }
            }
            if isAIMode {
                // Codex's "This computer / Choose project" strip: the project and branch sit on a tray that the
                // message box overlaps.
                VStack(spacing: -IDEAgentComposerMetrics.cornerRadius) {
                    HStack(spacing: IDEAppearance.Spacing.md) {
                        IDEAIProjectChip()
                        IDEAIBranchChip()
                        IDEAgentRepositoryPicker(conversation: chat).id(chat.id)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, IDEAppearance.Spacing.md)
                    .padding(.top, IDEAppearance.Spacing.snug)
                    .padding(.bottom, IDEAppearance.Spacing.snug + IDEAgentComposerMetrics.cornerRadius)
                    .background(
                        UnevenRoundedRectangle(
                            topLeadingRadius: IDEAgentComposerMetrics.cornerRadius,
                            topTrailingRadius: IDEAgentComposerMetrics.cornerRadius,
                            style: .continuous)
                            .fill(IDEAppearance.ColorToken.controlHover))
                    .padding(.horizontal, IDEAppearance.Spacing.md)
                    fieldRow
                }
            } else {
                fieldRow
            }
            if let warning = IDEAgentComposerLimits.validationMessage(for: chat.draft) {
                Text(warning)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, IDEAppearance.Spacing.xs)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("agent.composer.lengthWarning")
            }
        }
        .padding(.horizontal, IDEAgentLayoutMetrics.gutter)
        .padding(.vertical, IDEAppearance.Spacing.sm)
    }

    private var fieldRow: some View {
        IDEAgentFieldRowView(
            agent: agent, settings: settings, isAIMode: isAIMode, composerState: composerState,
            composerHeight: $composerHeight, acceptRequest: acceptRequest, lastEscape: $lastEscape,
            openSettings: openSettings)
    }
}
