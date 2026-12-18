import SwiftUI

/// Keep the viewer's editor, sidebar and split sizes local. The panel and its tools use the
/// project's existing controller, permissions, ACP connections and unsaved buffers.
struct IDEAIProjectConversation: View {
    @Environment(IDEWorkspace.self) private var viewer
    let address: IDEAIThreadAddress
    let owner: IDEWorkspace?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(URL(fileURLWithPath: address.root).lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
                    .help(address.root)
                if owner?.presentsBackgroundAgent == true {
                    Text("Background").foregroundStyle(.secondary)
                }
                Spacer()
                if owner != nil {
                    Button("Show Project Window", systemImage: "macwindow.on.rectangle") {
                        IDEAIProjectThreads.shared.focus(address)
                    }
                    .labelStyle(.iconOnly)
                    .help("Show Project Window")
                }
                Button("Return to Local Thread") { viewer.aiMode.presentedThread = nil }
            }
            .font(IDEAppearance.Typography.caption)
            .controlSize(.small)
            .padding(IDEAppearance.Spacing.sm)
            Divider()
            if let owner, let (_, chat) = IDEAIProjectThreads.shared.resolve(address) {
                // Pinned to this thread: the owner's selection, and any other viewer of the project, stay as they are.
                let panel = IDEAgentPanel(agent: owner.agent, placement: .aiMode)
                    .environment(owner)
                    .environment(\.pinnedConversation, chat)
                    .environment(\.showConversation) { other in
                        viewer.aiMode.presentedThread = IDEAIProjectThreads.shared.address(of: other, in: owner.agentContext)
                    }
                    .frame(minWidth: 0, maxWidth: IDEAgentLayoutMetrics.readingColumn)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
                if owner.presentsBackgroundAgent {
                    panel
                        .sheet(isPresented: Bindable(owner.aiMode).isModelsPresented) {
                            IDEAIModelsSheet(settings: owner.agent.settings)
                        }
                        .sheet(item: Bindable(owner.aiMode).modelSetup) { _ in
                            IDEAIModelSetupSheet(agent: owner.agent, mode: .code) {
                                owner.aiMode.selectModel($0, for: .code, in: chat)
                            }
                        }
                } else {
                    panel
                        .onChange(of: owner.aiMode.modelSetup) {
                            if owner.aiMode.modelSetup != nil { IDEAIProjectThreads.shared.focus(address) }
                        }
                        .onChange(of: owner.aiMode.isModelsPresented) {
                            if owner.aiMode.isModelsPresented { IDEAIProjectThreads.shared.focus(address) }
                        }
                }
            } else if IDEAIProjectThreads.shared.resolve(address) != nil {
                // The borrowed window of a background project is still being made.
                ProgressView()
            } else {
                ContentUnavailableView("Thread Closed", systemImage: "bubble.left")
            }
        }
    }
}
