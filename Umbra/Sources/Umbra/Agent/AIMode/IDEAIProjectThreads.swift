import AgentKit
import Foundation
import Observation

/// Stable across window closure and reattachment. A viewer never owns the run.
struct IDEAIThreadAddress: Equatable, Hashable {
    let context: UUID
    let root: String
    let tab: UUID
    let session: UUID
}

@MainActor
@Observable
final class IDEAIProjectThreads {
    static let shared = IDEAIProjectThreads()

    private struct Owner {
        weak var workspace: IDEWorkspace?
    }

    private var owners: [Owner] = []

    func register(_ workspace: IDEWorkspace) {
        unregister(workspace)
        owners.append(Owner(workspace: workspace))
    }

    func unregister(_ workspace: IDEWorkspace) {
        owners.removeAll { $0.workspace == nil || $0.workspace === workspace }
    }

    private(set) var background: [IDEAgentProjectContext] = []

    var projects: [IDEAgentProjectContext] {
        owners.compactMap(\.workspace)
            .filter { !$0.isTornDown && $0.projectRootURL != nil && $0.agentContext.backgroundRoot == nil }
            .map(\.agentContext) + background
    }

    func backgroundProject(at root: URL) -> IDEAgentProjectContext? {
        let path = IDEOpenRouter.normalizedPath(root)
        return background.first { $0.backgroundRoot?.path == path }
    }

    /// Holding the controller and its bridge preserves pending approvals and in-flight sessions.
    /// Do this before the editor releases its folder access or changes roots.
    @discardableResult
    func detach(_ workspace: IDEWorkspace) -> Bool {
        guard let root = workspace.projectRootURL, !workspace.isTornDown,
              !workspace.presentsBackgroundAgent, backgroundProject(at: root) == nil else { return false }
        let context = workspace.agentContext
        context.runInBackground(root: root, grant: workspace.projectAccess.heldURL ?? root)
        background.append(context)
        return true
    }

    func reattach(_ workspace: IDEWorkspace, root: URL) {
        guard let context = backgroundProject(at: root), workspace.projectRootURL?.path == context.backgroundRoot?.path else { return }
        background.removeAll { $0 === context }
        workspace.installAgentContext(context)
    }

    func closeBackground(_ context: IDEAgentProjectContext) {
        guard background.contains(where: { $0 === context }) else { return }
        background.removeAll { $0 === context }
        context.close()
    }

    func shutdown() {
        for context in background { context.close() }
        background.removeAll()
    }

    /// A chosen folder needs no editor, indexing service, window registration or editor session.
    func open(_ url: URL, from viewer: IDEWorkspace, session: UUID? = nil) {
        let access = IDESecurityScopedAccess()
        access.begin(url)
        defer { access.end() }
        let path = IDEOpenRouter.normalizedPath(url)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
              FileManager.default.isReadableFile(atPath: path) else {
            viewer.notifications.post("Cannot open project", detail: path, category: .agent, severity: .warning)
            return
        }
        if viewer.projectRootURL?.path == path {
            viewer.aiMode.presentedThread = nil
            if let session { viewer.agent.resume(session) } else { viewer.agent.newConversation() }
            return
        }
        let existing = projects.first { $0.projectRootURL?.path == path }
        let context = existing ?? IDEAgentProjectContext()
        if existing == nil {
            context.runInBackground(root: root, grant: url)
            context.agent.newChatChoice = IDEAISettings.shared.codeChoice
            context.agent.selected.modelChoice = context.agent.newChatChoice
            context.agent.startFresh()
            background.append(context)
        }
        let agent = context.agent
        if let session {
            agent.resume(session)
            guard agent.selected.conversationID == session else {
                if existing == nil { closeBackground(context) }
                viewer.notifications.post("Could not restore thread", detail: path, category: .agent, severity: .warning)
                return
            }
        } else if existing != nil {
            agent.addConversation()
        }
        let address = IDEAIThreadAddress(context: context.id, root: path, tab: agent.selectedID, session: agent.conversationID)
        if existing != nil, isShownToItsUser(context) {
            focus(address)
        } else {
            viewer.aiMode.presentedThread = address
        }
    }

    /// A project window whose user is looking at `selected` (its window is in front, or its chat is on
    /// screen). Another window must not change that selection from the outside: it goes to the window
    /// instead. A background project has no user of its own, so a viewer may select in it.
    func isShownToItsUser(_ owner: IDEAgentProjectContext) -> Bool {
        guard let workspace = owner.bridge.workspace, !workspace.isTornDown else { return false }
        return owner.agent.isPanelVisible || owner.agent.isShownInAIMode || workspace.window?.isKeyWindow == true
    }

    /// Whether the key window is showing this chat in place of its own thread.
    func isPresented(context: UUID, tab: UUID) -> Bool {
        IDEWindowRegistry.shared.workspaces.contains { viewer in
            guard viewer.window?.isKeyWindow == true, let shown = viewer.aiMode.presentedThread else { return false }
            return shown.context == context && shown.tab == tab
        }
    }

    func resolve(_ address: IDEAIThreadAddress) -> (owner: IDEAgentProjectContext, chat: IDEAgentConversation)? {
        guard let owner = projects.first(where: { $0.id == address.context }),
              owner.projectRootURL?.path == address.root,
              let chat = owner.agent.conversations.first(where: {
                  $0.id == address.tab && $0.conversationID == address.session
              }) else { return nil }
        return (owner, chat)
    }

    func address(root: String, session: UUID, excluding agent: IDEAgentController) -> IDEAIThreadAddress? {
        for owner in projects where owner.agent !== agent && owner.projectRootURL?.path == root {
            if let chat = owner.agent.conversations.first(where: { $0.conversationID == session }) {
                return .init(context: owner.id, root: root, tab: chat.id, session: session)
            }
        }
        return nil
    }

    func focus(_ address: IDEAIThreadAddress) {
        guard let (owner, chat) = resolve(address) else { return }
        owner.agent.select(chat.id)
        if let workspace = owner.bridge.workspace {
            workspace.aiMode.presentedThread = nil
            workspace.mode.showAIMode(tab: .code)
            workspace.focusWindow()
        } else if let root = owner.backgroundRoot {
            IDEWindowRegistry.shared.openNewWindow(urls: [root], aiOpen: .init(resumeChat: chat.conversationID))
        }
    }

    static func openChats(in agent: IDEAgentController, query: String) -> [IDEAgentConversation] {
        let live = agent.conversations.filter { $0.entryCount > 0 || $0.pendingLoadID != nil || $0.isRunning }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return live }
        return live.filter {
            let row = SessionSummary(id: $0.id, title: $0.title, updatedAt: .distantPast)
            return !IDEAgentHistorySearch.rank([row], query: query, requiresMatch: true).isEmpty
        }
    }

    /// Include live tabs even before the first save and outside the disk history limit. Preserve
    /// tab order regardless of token arrival. Grouping, search and keyboard navigation share this list.
    func groups(in viewer: IDEWorkspace, query: String) -> [IDEAISessionGroup] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = viewer.agent
        let current = local.projectRoot?.path
        var groups = IDEAISessions.groups(
            current: local.history, currentRoot: current, others: viewer.aiSessions.summaries, query: query)
        for owner in projects where owner !== viewer.agentContext {
            guard let root = owner.projectRootURL?.path else { continue }
            let tabs = owner.agent.conversations.filter {
                $0.entryCount > 0 || $0.pendingLoadID != nil || $0.isRunning || $0.id == viewer.aiMode.presentedThread?.tab
                    || (owner.backgroundRoot != nil && (!$0.draft.isEmpty || $0.id == owner.agent.selectedID))
            }
            let ids = Set(tabs.map(\.conversationID))
            let live = tabs.map {
                SessionSummary(id: $0.conversationID, title: $0.title, updatedAt: .distantFuture, projectRoot: root)
            }
            let matches = query.isEmpty ? live : IDEAgentHistorySearch.rank(live, query: query, requiresMatch: true)
            if let index = groups.firstIndex(where: { $0.projectRoot == root }) {
                groups[index].rows.removeAll { ids.contains($0.id) }
                groups[index].rows.insert(contentsOf: matches, at: 0)
            } else if !matches.isEmpty || query.isEmpty {
                groups.append(.init(projectRoot: root, rows: matches))
            }
        }
        if !query.isEmpty {
            groups.removeAll { $0.rows.isEmpty }
            if let current, !groups.contains(where: { $0.projectRoot == current }),
               !Self.openChats(in: local, query: query).isEmpty {
                groups.insert(.init(projectRoot: current, rows: []), at: 0)
            }
        }
        return groups
    }

    /// Closed tabs become saved rows and archived tabs disappear in other windows too.
    var historyKey: [[SessionSummary]] { projects.map { $0.agent.history } }

    /// Select in the attached project without replacing the viewer's project, tabs, or local draft.
    func present(_ address: IDEAIThreadAddress, in viewer: IDEWorkspace) {
        guard let (owner, chat) = resolve(address), owner !== viewer.agentContext else { return }
        if isShownToItsUser(owner), owner.agent.selectedID != chat.id {
            focus(address)
            return
        }
        owner.agent.select(chat.id)
        guard chat.conversationID == address.session else { return }
        viewer.aiMode.presentedThread = address
    }

    func start(in root: String, from viewer: IDEWorkspace) -> Bool {
        guard let owner = projects.first(where: { $0 !== viewer.agentContext && $0.projectRootURL?.path == root }) else { return false }
        let chat = owner.agent.addConversation()
        let address = IDEAIThreadAddress(context: owner.id, root: root, tab: chat.id, session: chat.conversationID)
        if isShownToItsUser(owner) {
            // Its window already shows the new thread; show that window rather than a second view.
            focus(address)
        } else {
            viewer.aiMode.presentedThread = address
        }
        return true
    }
}
