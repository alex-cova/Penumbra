import Foundation
import Observation

/// Lifetime of a project's live sessions. Tools retain weak handles to the same bridge across
/// detach and reattach. Neither an NSWindow nor an editor workspace is required to run a turn.
@MainActor
@Observable
final class IDEAgentProjectContext {
    let id = UUID()
    let agent: IDEAgentController
    let bridge = IDEAgentBridge()
    private let access = IDESecurityScopedAccess()
    private(set) var backgroundRoot: URL?
    private(set) var isClosed = false
    var projectRootURL: URL? { backgroundRoot ?? bridge.workspace?.projectRootURL }

    init(settings: IDEAgentSettings = .shared) {
        let persist = IDEWorkspace.isSessionPersistenceEnabled
        agent = IDEAgentController(
            settings: settings, fileClaims: .shared,
            store: persist ? IDEAgentController.appStore() : nil,
            appPermissionsFile: persist ? IDEAgentPermissionFiles.appFile() : nil,
            commandsHome: persist ? FileManager.default.homeDirectoryForCurrentUser : nil,
            commandsAppSupport: persist
                ? (IDESharedServices.testStoreDirectory ?? IDEAgentPermissionFiles.appFile()?.deletingLastPathComponent()) : nil)
        // A viewer in another window may be showing one of this project's threads.
        agent.isPresentedElsewhere = { [weak self] tab in
            guard let self else { return false }
            return IDEAIProjectThreads.shared.isPresented(context: id, tab: tab)
        }
    }

    /// Set by the window's close confirmation (Keep Running): when that window closes, the context goes on
    /// without it (`IDEAIProjectThreads.detach`). Cleared whenever a window takes the context, so a window
    /// that closes later never inherits an old answer.
    var keepsRunningOnWindowClose = false

    func attach(to workspace: IDEWorkspace) {
        keepsRunningOnWindowClose = false
        bridge.workspace = workspace
        bridge.backgroundRoot = nil
        backgroundRoot = nil
        access.end()
        agent.attach(host: bridge)
    }

    func runInBackground(root: URL, grant: URL) {
        access.begin(grant)
        backgroundRoot = root
        bridge.backgroundRoot = root
        bridge.workspace = nil
        agent.onLayoutChanged = nil
        agent.onPanelVisibilityChanged = nil
        agent.onOpenSettings = nil
        agent.isShownInAIMode = false
        agent.isUserWatching = { false }
        agent.onNotify = { [weak self] chat, title, detail, severity in
            guard let self, backgroundRoot != nil, let viewer = IDEWindowRegistry.shared.activeWorkspace else { return }
            // Clicking it shows the thread, the way a window's own notification shows its chat.
            let action = agent.conversations.first { $0.id == chat }.map {
                IDENotificationAction.showProjectThread(
                    .init(context: id, root: root.path, tab: chat, session: $0.conversationID))
            }
            viewer.notifications.post(
                title, detail: [root.lastPathComponent, detail].compactMap { $0 }.joined(separator: " · "),
                category: .agent, severity: severity, action: action)
        }
        // Keep existing jobs alive, but do not start new scheduled jobs for a closed folder.
        if agent.host == nil { agent.attach(host: bridge) }
        agent.scheduler.stop()
        agent.refreshHistory()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        agent.teardown()
        bridge.workspace = nil
        bridge.backgroundRoot = nil
        backgroundRoot = nil
        access.end()
    }
}
