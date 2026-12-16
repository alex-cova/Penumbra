import AgentKit
import SwiftUI

/// The strip above the composer: the one thing `IDEAgentRunPresentation` picked (an approval whose card is out of
/// view, a request waiting to be retried, a failed run, what the run is doing, helpers still working after the
/// reply, a stopped run with changes). Nothing shows when none applies. VoiceOver is told once when the lane
/// changes to one that is news; progress is never announced.
struct IDEAgentRunStatusLane: View {
    let presentation: IDEAgentRunPresentation
    let decide: (String, ApprovalDecision) -> Void
    let stop: () -> Void
    let retryNow: () -> Void
    let retryFailed: () -> Void
    let resume: () -> Void
    let showEntry: (UUID) -> Void

    var body: some View {
        Group {
            switch presentation.lane {
            case .decision(let entry):
                IDEAgentDecisionBar(entry: entry, decide: decide, show: { showEntry(entry.id) })
                    .id(entry.id)
            case .retry(let retry):
                IDEAgentRetryBanner(state: retry, stop: stop, retryNow: retryNow)
            case .failed(_, let text, let canRetry, let canResume):
                IDEAgentFailedBanner(text: text, canRetry: canRetry, canResume: canResume, retry: retryFailed, resume: resume)
            case .working(let text):
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    IDEATypingDots()
                    Text(text)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
            case .lingering(let count, let isStopping):
                IDEAgentLingeringBanner(count: count, isStopping: isStopping, stop: stop)
            case .stopped(let files):
                Label(
                    "Stopped. \(files) \(files == 1 ? "file" : "files") changed and kept.",
                    systemImage: "stop.circle")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            case .none:
                EmptyView()
            }
        }
        .ideTransition(.opacity.combined(with: .move(edge: .bottom)))
        .onChange(of: presentation.kind) {
            if let text = presentation.announcement { AccessibilityNotification.Announcement(text).post() }
        }
    }
}

/// The run ended with an error. The transcript's error row has the full text; this is where it can be acted on
/// without scrolling, and the only place the buttons are.
struct IDEAgentFailedBanner: View {
    let text: String
    let canRetry: Bool
    let canResume: Bool
    let retry: () -> Void
    let resume: () -> Void

    var body: some View {
        IDEAgentBanner(
            systemImage: "exclamationmark.triangle.fill", tint: IDEAppearance.ColorToken.error,
            title: canResume ? "Interrupted" : "Failed", detail: text
        ) {
            if canRetry {
                Button("Retry", action: retry)
                    .buttonStyle(.borderedProminent)
                    .help("Send this message again. What you are typing stays as it is.")
            }
            if canResume {
                Button("Resume", action: resume)
                    .buttonStyle(.borderedProminent)
                    .help("Carry on from the last saved step")
            }
        }
    }
}

/// What the agent is waiting on, for when its card has scrolled away: an approval can be answered here;
/// a question or a plan needs its card, so the bar takes you there.
struct IDEAgentDecisionBar: View {
    let entry: IDEAgentEntry
    let decide: (String, ApprovalDecision) -> Void
    let show: () -> Void

    var body: some View {
        if let request = entry.approval {
            IDEAgentBanner(
                systemImage: request.diff == nil ? "terminal" : "doc.badge.gearshape", tint: .orange,
                title: request.title, detail: request.command, detailIsCode: true
            ) {
                Button("Show", action: show)
                    .help("Scroll to the approval card for Edit…, a note or an Always… rule")
                Button(request.diff == nil ? "Deny" : "Reject") { decide(request.callID, .deny(note: "")) }
                Button(request.diff == nil ? "Run" : "Apply") { decide(request.callID, .approve) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        } else if let question = entry.question?.question ?? entry.elicitation.map({ $0.message.isEmpty ? $0.title : $0.message }) {
            IDEAgentBanner(systemImage: "questionmark.bubble", tint: .orange, title: "The agent is asking", detail: question) {
                Button("Answer…", action: show).buttonStyle(.borderedProminent)
            }
        } else if entry.plan != nil {
            IDEAgentBanner(systemImage: "list.bullet.clipboard", tint: .orange, title: "A plan is waiting for your approval", detail: nil) {
                Button("Review…", action: show).buttonStyle(.borderedProminent)
            }
        }
    }
}

/// A request that failed and is waiting to be sent again, with a live countdown.
struct IDEAgentRetryBanner: View {
    let state: IDEAgentRetryState
    let stop: () -> Void
    let retryNow: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            IDEAgentBanner(
                systemImage: state.exhaustedLimit == nil ? "wifi.exclamationmark" : "hourglass", tint: .orange,
                title: state.title, detail: state.countdown(now: context.date)
            ) {
                Button("Stop", action: stop)
                    .help("Stop the run instead of waiting")
                Button("Retry Now", action: retryNow)
                    .buttonStyle(.borderedProminent)
                    .disabled(state.nextAttemptAt <= context.date)
                    .help("Send the request again now instead of waiting")
            }
        }
    }
}

/// The reply has ended and helpers it started have not: the message box shows no Stop then, so this does.
struct IDEAgentLingeringBanner: View {
    let count: Int
    let isStopping: Bool
    let stop: () -> Void

    var body: some View {
        IDEAgentBanner(
            systemImage: "person.2", tint: .orange,
            title: isStopping ? "Stopping subagents…" : count == 1 ? "1 subagent is still working" : "\(count) subagents are still working",
            detail: "The reply has ended, but they can still change files."
        ) {
            Button("Stop All", action: stop)
                .disabled(isStopping)
                .help("Stop every subagent and the commands they started")
        }
    }
}

/// The look every banner shares: an icon, a title, one line of detail and up to three buttons, on one row
/// when it fits and with the buttons below when the panel is narrow.
struct IDEAgentBanner<Actions: View>: View {
    let systemImage: String
    let tint: Color
    let title: String
    let detail: String?
    var detailIsCode = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                label
                Spacer(minLength: IDEAppearance.Spacing.sm)
                buttons
            }
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                label
                HStack {
                    Spacer(minLength: 0)
                    buttons
                }
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs + 2)
        .background(IDEAppearance.ColorToken.card)
        .overlay(
            RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous)
                .strokeBorder(tint.opacity(0.55)))
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: IDEAppearance.Spacing.xs) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(IDEAppearance.Typography.caption.weight(.semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail)
                        .font(detailIsCode ? IDEAppearance.Typography.monoSmall : IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) { actions() }
            .controlSize(.small)
            .fixedSize()
    }
}
