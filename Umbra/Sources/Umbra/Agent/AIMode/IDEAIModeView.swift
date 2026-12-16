import SwiftUI

/// AI mode: the window's whole content while `IDEWorkspace.mode.current == .ai`. A list on the left
/// (Chat and Code switch at its top) and the conversation on the right. The editor stays mounted
/// underneath, hidden, so switching back finds it as it was.
struct IDEAIModeView: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Binding var sidebarWidth: Double
    @Binding var inspectorWidth: Double

    /// Changes, Plan and Browser sit beside Code's conversation only.
    private var showsInspector: Bool { workspace.mode.aiTab == .code && workspace.mode.showsAIInspector }

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: IDEAppearance.Spacing.panelGap)
            if workspace.mode.showsAISidebar && !workspace.mode.showsChatEditor {
                IDEAISidebar()
                    .frame(width: sidebarWidth)
                    .idePanel()
                    .ideTransition(.opacity)
                IDESidebarResizeHandle(width: $sidebarWidth, edge: .leading)
            }
            IDEAIMainView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .idePanel()
            if showsInspector && !workspace.mode.showsChatEditor {
                IDESidebarResizeHandle(width: $inspectorWidth, edge: .trailing)
                IDEAIInspector()
                    .frame(width: inspectorWidth)
                    .idePanel()
                    .ideTransition(.opacity)
            }
            Color.clear.frame(width: IDEAppearance.Spacing.panelGap)
        }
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
