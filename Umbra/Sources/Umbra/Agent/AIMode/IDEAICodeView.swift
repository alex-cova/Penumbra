import SwiftUI

/// Code: the agent working in a project, in a readable column. The conversations are the window's own
/// (`IDEWorkspace.agent`), so permissions, plan mode, checkpoints, commands and @ mentions are the
/// ones the docked panel has. A new session starts empty, with the message field in the middle.
struct IDEAICodeView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var agent: IDEAgentController { workspace.agent }

    var body: some View {
        IDEAgentPanel(agent: agent, placement: .aiMode)
            .frame(maxWidth: IDEAgentLayoutMetrics.readingColumn)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, IDEAppearance.Spacing.lg)
            .ideAnimation(IDEAppearance.Motion.panel, value: agent.selected.entryCount == 0)
            .onAppear {
                // AI mode begins with a new session; it does not continue the project's latest one.
                agent.startFresh()
                agent.refreshHistory()
                agent.isShownInAIMode = true
                if let choice = IDEAISettings.shared.codeChoice {
                    agent.newChatChoice = choice
                    // A session that has not begun starts with the model last picked here.
                    if agent.selected.isEmpty, agent.selected.modelChoice == nil { agent.selected.modelChoice = choice }
                }
                agent.composerFocusRequest += 1
            }
            .onDisappear { agent.isShownInAIMode = false }
    }
}

/// The project's current git branch, as a chip next to `IDEAIProjectChip`: it opens the same popup as the
/// titlebar's branch label (switch, create, update, push). Hidden outside a repository. Disabled while
/// any chat runs in the current checkout, because a checkout would change files under the agent.
struct IDEAIBranchChip: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var isPresented = false

    var body: some View {
        if let checkout = workspace.agent.selected.rootOverride {
            Label(checkout.lastPathComponent, systemImage: "folder")
                .font(IDEAppearance.Typography.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(checkout.path)
        } else if let branch = workspace.gitStatus.currentBranch {
            let isBusy = workspace.agent.conversations.contains {
                $0.changingWorktree || ($0.rootOverride == nil && $0.isRunning)
            }
            Button { isPresented.toggle() } label: {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(isBusy)
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                IDEGitBranchPopup(isPresented: $isPresented)
            }
            .help(isBusy ? "Wait for the run to finish before switching branches" : "Branches: switch, create, update and push")
            .accessibilityLabel("Git branch \(branch)")
            .accessibilityHint("Show branches")
        }
    }
}

/// The project a session works in, as a chip in the message box: a menu of recent projects and Open Folder….
struct IDEAIProjectChip: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var name: String { workspace.project.rootURL?.lastPathComponent ?? "Project or folder" }

    var body: some View {
        Menu {
            if let root = workspace.project.rootURL {
                Text(root.path)
                Divider()
            }
            ForEach(workspace.recents.projects.prefix(8), id: \.self) { url in
                Button(url.lastPathComponent) { workspace.aiMode.openProject(url) }
            }
            if !workspace.recents.projects.isEmpty { Divider() }
            Button("Open Folder…", action: workspace.aiMode.chooseProject)
        } label: {
            Label(name, systemImage: "folder")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(workspace.hasOpenProject ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(workspace.project.rootURL?.path ?? "Choose the folder this session works in (none: it uses a scratch folder)")
        .accessibilityLabel("Project: \(name)")
    }
}
