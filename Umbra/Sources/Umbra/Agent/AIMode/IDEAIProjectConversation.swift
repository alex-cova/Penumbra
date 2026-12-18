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
            if let owner {
                let panel = IDEAgentPanel(agent: owner.agent, placement: .aiMode)
                    .environment(owner)
                    .frame(minWidth: 0, maxWidth: IDEAgentLayoutMetrics.readingColumn)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
                if owner.presentsBackgroundAgent {
                    panel
                        .sheet(isPresented: Bindable(owner.aiMode).isModelsPresented) {
                            IDEAIModelsSheet(settings: owner.agent.settings)
                        }
                        .sheet(item: Bindable(owner.aiMode).modelSetup) { _ in
                            IDEAIModelSetupSheet(agent: owner.agent, mode: .code) {
                                owner.aiMode.selectModel($0, for: .code)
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
            } else if let (context, chat) = IDEAIProjectThreads.shared.resolve(address),
                      context.backgroundRoot != nil, context.agent.selectedID == chat.id {
                ProgressView()
            } else if let (context, _) = IDEAIProjectThreads.shared.resolve(address) {
                // A window's user keeps their own selection; a background project has no such user.
                let inWindow = IDEAIProjectThreads.shared.isShownToItsUser(context)
                Spacer()
                Text(context.backgroundRoot == nil
                     ? "The project window is showing another thread."
                     : "Another window is showing a different thread of this project.")
                Button(inWindow ? "Show in Project Window" : "Show This Thread Again") {
                    IDEAIProjectThreads.shared.present(address, in: viewer)
                }
                Spacer()
            } else {
                ContentUnavailableView("Thread Closed", systemImage: "bubble.left")
            }
        }
    }
}
