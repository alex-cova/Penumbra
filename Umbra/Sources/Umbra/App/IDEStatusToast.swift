import SwiftUI

/// The window's top-right cards: live Gradle sync and background-indexing progress (read straight
/// from `IDEJavaSupport`, gone when the work finishes) above the latest notification, which the
/// notification center announces and later keeps in the bell's list.
struct IDEStatusToast: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var expandedNotificationID: UUID?
    private var projectSystems: IDEProjectSystems { workspace.projectSystems }

    /// The first busy system, otherwise the sidebar's system. A Gradle-only window follows Gradle.
    private var statusSystem: (any IDEProjectSystem)? { projectSystems.statusSystem }

    private enum Content: Equatable {
        case syncing(message: String)
        case working(message: String)
    }

    private var content: Content? {
        guard let message = workspace.projectStatus.message else { return nil }
        return statusSystem?.syncState.isSyncing == true ? .syncing(message: message) : .working(message: message)
    }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEStatusToast")
        VStack(alignment: .trailing, spacing: IDEAppearance.Spacing.sm) {
            if let content {
                card(content)
                    .ideTransition(.move(edge: .top).combined(with: .opacity))
            }
            if let notification = workspace.notifications.toast {
                notificationCard(notification)
                    .ideTransition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .ideAnimation(IDEAppearance.Motion.standard, value: content)
        .ideAnimation(IDEAppearance.Motion.standard, value: workspace.notifications.toast)
    }

    @ViewBuilder
    private func card(_ content: Content) -> some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            switch content {
            case .syncing(let message):
                let name = statusSystem?.displayName ?? "Project"
                Button {
                    if let tab = statusSystem?.consoleTab {
                        workspace.bottomTabs.show(tab)
                    }
                } label: {
                    HStack(spacing: IDEAppearance.Spacing.sm) {
                        spinner
                        TimelineView(.periodic(from: statusSystem?.console.startedAt ?? .now, by: 1)) { context in
                            Text(syncingSummary(message, now: context.date))
                                .foregroundStyle(IDEAppearance.ColorToken.muted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Show \(name) output")
                .accessibilityLabel("\(name) sync in progress")
                .accessibilityHint(message)
            case .working(let message):
                spinner
                Text(message)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .font(IDEAppearance.Typography.monoSmall)
        .toastChrome()
    }

    private func notificationCard(_ notification: IDENotification) -> some View {
        HStack(alignment: .top, spacing: IDEAppearance.Spacing.sm) {
            Button {
                if notification.action != nil { workspace.activate(notification) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: IDEAppearance.Spacing.sm) {
                    Image(systemName: notification.severity.symbolName)
                        .foregroundStyle(notification.severity.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                        Text(notification.title)
                            .foregroundStyle(notification.severity == .error ? notification.severity.tint : IDEAppearance.ColorToken.foreground)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let detail = notification.detail {
                            Text(detail)
                                .foregroundStyle(IDEAppearance.ColorToken.muted)
                                .lineLimit(expandedNotificationID == notification.id ? nil : 2)
                                .truncationMode(.tail)
                            HStack(spacing: IDEAppearance.Spacing.sm) {
                                Text(expandedNotificationID == notification.id ? "Show Less" : "Show More")
                                    .foregroundStyle(IDEAppearance.ColorToken.accent)
                                    .onTapGesture {
                                        expandedNotificationID = expandedNotificationID == notification.id ? nil : notification.id
                                    }
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityLabel(expandedNotificationID == notification.id ? "Show Less" : "Show More")
                                Text("View in Notifications")
                                    .foregroundStyle(IDEAppearance.ColorToken.accent)
                                    .onTapGesture { workspace.notifications.setPanelPresented(true) }
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityLabel("View in Notifications")
                            }
                        }
                        if let link = notification.action?.linkTitle {
                            Text(link)
                                .foregroundStyle(IDEAppearance.ColorToken.accent)
                                .underline()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not disabled without an action: that dims the text and turns off Show More inside it.
            .accessibilityRemoveTraits(notification.action == nil ? .isButton : [])
            .help(notification.detail ?? notification.title)
            Button {
                workspace.notifications.dismissToast()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: IDEAppearance.IconSize.breadcrumbChevron, weight: .semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .font(IDEAppearance.Typography.monoSmall)
        .toastChrome()
    }

    private var spinner: some View {
        ProgressView()
            .controlSize(.small)
            .scaleEffect(0.65)
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }

    /// "Resolving Gradle project… · 0:42 · > Task :app:umbraProjectModelFragment" -- the status
    /// message plus elapsed time plus the latest console line, all in the one truncating label.
    private func syncingSummary(_ message: String, now: Date) -> String {
        var parts = [message]
        if let startedAt = statusSystem?.console.startedAt {
            let elapsed = max(0, Int(now.timeIntervalSince(startedAt)))
            parts.append(Duration.seconds(elapsed).formatted(.time(pattern: .minuteSecond)))
        }
        if let latest = statusSystem?.console.latestLine {
            parts.append(latest)
        }
        return parts.joined(separator: "  ·  ")
    }
}

private extension View {
    /// The card every toast shares.
    func toastChrome() -> some View {
        HuggingWidthLayout(maxWidth: 380) {
            padding(.horizontal, IDEAppearance.Spacing.md)
                .padding(.vertical, IDEAppearance.Spacing.sm)
        }
            .background(
                IDEAppearance.ColorToken.card,
                in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.panel, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.panel, style: .continuous)
                    .strokeBorder(IDEAppearance.ColorToken.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: IDEAppearance.Shadow.cardColor, radius: 10, y: 4)
            .accessibilityElement(children: .contain)
    }
}

/// Sizes its one child to its natural width, capped at `maxWidth`, then lets the child wrap and
/// truncate inside that width. `.frame(maxWidth:)` would grow to the cap whatever the content.
private struct HuggingWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let width = fittedWidth(proposal: proposal, subview: subview)
        let height = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }

    private func fittedWidth(proposal: ProposedViewSize, subview: LayoutSubview) -> CGFloat {
        let natural = subview.sizeThatFits(.unspecified).width
        let cap = min(maxWidth, proposal.width ?? .infinity)
        return min(natural, cap)
    }
}
