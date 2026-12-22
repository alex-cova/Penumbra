import SwiftUI

/// Moves a pinned panel's view to another chat of the project, compared by its viewer and owner identities so
/// storing it in the environment does not invalidate dependent views on every render.
struct IDEAgentShowConversationAction: Equatable, Sendable {
    private let viewer: IDEWorkspace
    private let owner: IDEWorkspace

    init(viewer: IDEWorkspace, owner: IDEWorkspace) {
        self.viewer = viewer
        self.owner = owner
    }

    @MainActor
    func callAsFunction(_ conversation: IDEAgentConversation) {
        viewer.aiMode.presentedThread = IDEAIProjectThreads.shared.address(of: conversation, in: owner.agentContext)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewer === rhs.viewer && lhs.owner === rhs.owner
    }
}

extension EnvironmentValues {
    /// The chat a panel is pinned to: a thread of this project shown from another window, which keeps showing it
    /// when the project's own selection moves (`IDEAIProjectConversation`). Nil: the panel follows the selection.
    /// Read it through `IDEAgentController.shown(_:)`, which ignores a chat that is no longer one of the controller's.
    @Entry var pinnedConversation: IDEAgentConversation?

    /// What a panel does to move its view to another chat of the project. Nil: select it in the controller, which
    /// is what a panel that follows the selection shows. A pinned panel sets it to pin the other chat instead.
    @Entry var showConversation: IDEAgentShowConversationAction?
}
