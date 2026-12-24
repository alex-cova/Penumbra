import SwiftUI

struct IDETerminalTabsBar: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        // A view builder needs the `let`.
        // swiftlint:disable:next redundant_discardable_let
        let _ = IDEBodyDiagnostics.note("IDETerminalTabsBar")
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                ForEach(workspace.bottomPanel.tabs) { tab in
                    IDETerminalTabItem(
                        tab: tab,
                        isSelected: workspace.bottomPanel.isShellSelected
                            && tab.id == workspace.bottomPanel.selectedTabID,
                        isShown: workspace.bottomPanel.visibleTabIDs.contains(tab.id),
                        onSelect: { workspace.terminal.selectTerminalTab(tab.id) },
                        onClose: { workspace.terminal.closeTerminalTab(tab.id) }
                    )
                }
                ForEach(stripItems) { item in
                    item.view
                }
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
        }
        .frame(height: IDEAppearance.Spacing.tabHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct StripItem: Identifiable {
        let id: String
        let order: Int
        let view: AnyView
    }

    /// The items after the shells: the built-in Problems, Usages and History tabs and every language
    /// module's, in ``IDEBottomPanelTab/Order``.
    private var stripItems: [StripItem] {
        typealias Order = IDEBottomPanelTab.Order
        var items = [StripItem(id: "docker", order: Order.docker, view: AnyView(
            IDEChromeTabItem(
                title: "Docker",
                isSelected: workspace.bottomTabs.isSelected(.docker),
                onSelect: { workspace.bottomTabs.show(.docker) }
            ) {
                Image(systemName: "shippingbox")
                    .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } trailing: {
                EmptyView()
            }
        ))]
        if workspace.bottomTabs.isAvailable(.problems) {
            items.append(StripItem(id: "problems", order: Order.problems, view: AnyView(IDEProblemsTabItem(
                isSelected: workspace.bottomTabs.isSelected(.problems),
                errorCount: workspace.problems.errorCount,
                warningCount: workspace.problems.warningCount,
                onSelect: { workspace.bottomTabs.show(.problems) }
            ))))
        }
        if workspace.bottomTabs.isAvailable(.usages) {
            items.append(StripItem(id: "usages", order: Order.usages, view: AnyView(IDEUsagesTabItem(
                title: workspace.usages.isSearching ? "Usages · …" : "Usages · \(workspace.usages.count)",
                isSelected: workspace.bottomTabs.isSelected(.usages),
                onSelect: { workspace.bottomTabs.show(.usages) }
            ))))
        }
        if workspace.bottomTabs.isAvailable(.sourceControl) {
            items.append(StripItem(id: "sourceControl", order: Order.sourceControl, view: AnyView(IDESourceControlTabItem(
                isSelected: workspace.bottomTabs.isSelected(.sourceControl),
                onSelect: { workspace.bottomTabs.show(.sourceControl) }
            ))))
        }
        for contribution in workspace.languageModuleBottomTabs() {
            items.append(StripItem(
                id: contribution.tab.id, order: contribution.order,
                view: AnyView(IDEBottomTabContributionView(build: contribution.item))
            ))
        }
        return items.sorted { $0.order < $1.order }
    }
}

private struct IDETerminalTabItem: View {
    @Environment(IDEWorkspace.self) private var workspace
    let tab: IDETerminalTab
    let isSelected: Bool
    /// In a pane next to the focused one.
    let isShown: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    private let trailingSlotSide: CGFloat = 14

    var body: some View {
        IDEChromeTabItem(title: tab.title, isSelected: isSelected, isShown: isShown, onSelect: onSelect) {
            Image(systemName: "terminal")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } trailing: {
            IDEChromeTabCloseButton(side: trailingSlotSide, onClose: onClose)
        }
        .onDrag {
            workspace.bottomPanel.draggedTabID = tab.id
            return NSItemProvider(object: (IDETerminalPanes.dragPrefix + tab.id.uuidString) as NSString)
        }
        .contextMenu { IDETerminalTabMenu(tabID: tab.id) }
        .accessibilityAction(named: "Close Tab", onClose)
    }
}

/// The bottom panel's read-only "Gradle" console tab -- always last, no close button (it comes and
/// goes with `IDEWorkspace.showsGradleConsoleTab`, not by user action).
struct IDEHTTPTabItem: View {
    let isSelected: Bool
    let isSending: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(
            title: "HTTP",
            isSelected: isSelected,
            accessibilityLabel: isSending ? "HTTP, sending" : "HTTP",
            onSelect: onSelect
        ) {
            Group {
                if isSending {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                } else {
                    Image(systemName: "paperplane")
                        .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            }
        } trailing: {
            EmptyView()
        }
    }
}

/// The bottom panel's History tab (the commit graph); the working tree's changes are in the sidebar.
private struct IDESourceControlTabItem: View {
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(
            title: "Git History",
            isSelected: isSelected,
            accessibilityLabel: "Git History",
            onSelect: onSelect
        ) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } trailing: {
            EmptyView()
        }
    }
}
