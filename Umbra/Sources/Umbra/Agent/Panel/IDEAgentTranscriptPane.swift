import SwiftUI

/// The conversation itself: the transcript rows, the minimap beside them and the empty state.
///
/// This is the one view that reads `agent.entries` while an answer streams. The newest message grows on every
/// flush (about every 50 ms), and a view that reads `entries` is evaluated again each time; it lives apart from
/// `IDEAgentPanel` so that the header, the tab strip, the checklist, the Changes line and the find bar are not
/// evaluated with it. The panel reads `entryCount` instead, which changes only when an entry is added or removed
/// (`IDEAgentStreamingCostTests` holds the counts). State the panel also needs (which groups are open, which
/// cards are on screen, where to scroll) stays on the panel and comes in as bindings.
struct IDEAgentTranscriptPane: View {
    let agent: IDEAgentController
    let openSettings: () -> Void
    /// Scrolls to an entry, opening the work group it is folded into first (the panel owns the group toggles).
    let reveal: (UUID) -> Void
    @Binding var groupToggles: [UUID: Bool]
    @Binding var pendingVisibility: [UUID: Bool]
    @Binding var scrollTarget: UUID?
    let findCurrent: UUID?
    let openWhileLive: IDEAgentOpenWhileLiveGroups
    let scrollPosition: IDEAgentScrollPosition

    @State private var transcriptWidth: CGFloat = 0
    @Environment(\.pinnedConversation) private var pinned

    private var chat: IDEAgentConversation { agent.shown(pinned) }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEAgentTranscriptPane")
        if chat.entries.isEmpty {
            IDEAgentEmptyState(agent: agent, openSettings: openSettings)
        } else {
            IDEAgentFollowingScrollView(
                resetKey: chat.id,
                pinKey: chat.entries.last { $0.kind == .user }?.id,
                attention: chat.isAwaitingUser ? "Waiting for you" : nil,
                scrollTarget: $scrollTarget,
                position: scrollPosition
            ) {
                let rows = IDEAgentTranscriptRows.make(chat.entries, isRunning: chat.isRunning, paths: chat.editedPaths)
                LazyVStack(alignment: .leading, spacing: IDEAgentLayoutMetrics.groupSpacing) {
                    ForEach(rows) { row in
                        Group {
                            switch row {
                            case .entry(let entry)
                                where entry.isWaitingForUser || chat.isWaitingOnSubagent(entry):
                                IDEAgentEntryView(entry: entry).id(entry.id)
                                    .ideFindHighlight(entry.id == findCurrent)
                                    .onScrollVisibilityChange(threshold: 0.3) { pendingVisibility[entry.id] = $0 }
                                    // A lazy row that is dropped reports no change; gone is out of view.
                                    .onDisappear { pendingVisibility[entry.id] = false }
                            case .entry(let entry):
                                IDEAgentEntryView(entry: entry).id(entry.id)
                                    .ideFindHighlight(entry.id == findCurrent)
                            case .work(let group):
                                IDEAgentWorkGroupView(group: group, isExpanded: expansion(of: group), highlightedID: findCurrent)
                                    .id(group.id)
                            }
                        }
                        // A new turn opens with more room than the rows inside one.
                        .padding(.top, row.startsTurn && row.id != rows.first?.id
                            ? IDEAgentLayoutMetrics.turnSpacing - IDEAgentLayoutMetrics.groupSpacing : 0)
                    }
                }
                .padding(IDEAgentLayoutMetrics.gutter)
                .padding(.trailing, showsMinimap ? IDEAgentMinimapRail.width : 0)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { transcriptWidth = $0 }
            .overlay(alignment: .trailing) {
                if showsMinimap {
                    IDEAgentMinimapRail(items: IDEAgentMinimapItems.make(chat.entries), position: scrollPosition, select: reveal)
                        .padding(.trailing, 2)
                }
            }
        }
    }

    /// From four messages on, and not in a docked panel too narrow to spare the width.
    private var showsMinimap: Bool {
        transcriptWidth >= 380
            && chat.entries.lazy.filter { $0.kind == .user }.prefix(IDEAgentMinimapItems.minimumTurns).count
                >= IDEAgentMinimapItems.minimumTurns
    }

    /// A group the user has not toggled is open while the run is adding to it, and closed after, unless the
    /// reader has scrolled up and was looking at it open (`IDEAgentWorkGroupExpansion`).
    private func expansion(of group: IDEAgentWorkGroup) -> Binding<Bool> {
        let memory = openWhileLive
        let position = scrollPosition
        let toggles = $groupToggles
        return Binding(
            get: {
                if group.isLive { memory.note(group.id) }
                let toggle: IDEAgentWorkGroupExpansion.Toggle = if let stored = toggles.wrappedValue[group.id] {
                    stored ? .expanded : .collapsed
                } else {
                    .automatic
                }
                return IDEAgentWorkGroupExpansion.isExpanded(
                    toggle: toggle, isLive: group.isLive,
                    wasOpenWhileLive: memory.contains(group.id), isPinned: position.isPinned)
            },
            set: { toggles.wrappedValue[group.id] = $0 })
    }
}
