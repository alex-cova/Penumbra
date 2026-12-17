import SwiftUI

/// AI mode: the window's whole content while `IDEWorkspace.mode.current == .ai`. A list on the left
/// (Chat and Code switch at its top) and the conversation on the right. The editor stays mounted
/// underneath, hidden, so switching back finds it as it was.
struct IDEAIModeView: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Binding var sidebarWidth: Double
    @Binding var inspectorWidth: Double
    @State private var rowWidth = 0.0

    private var showsSidebar: Bool { workspace.mode.showsAISidebar && !workspace.mode.showsChatEditor }

    private var fit: IDESidePanelFit {
        var panels: [IDESidePanelFit.Entry] = []
        if showsSidebar {
            panels.append(.init(panel: .aiSidebar, width: sidebarWidth))
        }
        if showsInspector && !workspace.mode.showsChatEditor {
            panels.append(.init(panel: .aiInspector, width: inspectorWidth))
        }
        return IDESidePanelFit(rowWidth: rowWidth, panels: panels)
    }

    /// Changes, Plan and Browser sit beside Code's conversation only.
    private var showsInspector: Bool { workspace.mode.aiTab == .code && workspace.mode.showsAIInspector }

    var body: some View {
        let fit = fit
        return HStack(spacing: 0) {
            Color.clear.frame(width: IDEAppearance.Spacing.panelGap)
            if showsSidebar {
                IDEAISidebar()
                    .frame(width: fit.width(of: .aiSidebar, stored: sidebarWidth))
                    .idePanel()
                    .ideTransition(.opacity)
                IDESidebarResizeHandle(
                    width: fit.binding(.aiSidebar, $sidebarWidth), edge: .leading,
                    maxWidth: { fit.maxWidth(of: .aiSidebar) }
                )
            }
            IDEAIMainView()
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .idePanel()
            if showsInspector && !workspace.mode.showsChatEditor {
                IDESidebarResizeHandle(
                    width: fit.binding(.aiInspector, $inspectorWidth), edge: .trailing,
                    maxWidth: { fit.maxWidth(of: .aiInspector) }
                )
                IDEAIInspector()
                    .frame(width: fit.width(of: .aiInspector, stored: inspectorWidth))
                    .idePanel()
                    .ideTransition(.opacity)
            }
            Color.clear.frame(width: IDEAppearance.Spacing.panelGap)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { rowWidth = $0 }
        // Same spring and fade as the editor's sidebars.
        .ideAnimation(IDEAppearance.Motion.pane, value: workspace.mode.showsAISidebar)
        .ideAnimation(IDEAppearance.Motion.pane, value: showsInspector)
        // No status bar in this mode, so the cards need their own gap at the bottom.
        .padding(.bottom, IDEAppearance.Spacing.panelGap)
        .sheet(isPresented: Bindable(workspace.aiMode).isModelsPresented) {
            IDEAIModelsSheet(settings: workspace.agent.settings)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(item: Bindable(workspace.aiMode).modelSetup) { tab in
            IDEAIModelSetupSheet(
                agent: workspace.agent, mode: tab == .code ? .code : .chat) { workspace.aiMode.selectModel($0, for: tab) }
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
    }
}

/// The right-hand card: Chat or Code.
struct IDEAIMainView: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        Group {
            switch workspace.mode.aiTab {
            case .chat:
                IDEAIChatView()
            case .code:
                IDEAICodeView()
            }
        }
        // The first time a tab shows with no usable model, the setup sheet opens by itself.
        .task(id: workspace.mode.aiTab) { await workspace.aiMode.offerModelSetupIfNeeded() }
    }
}
