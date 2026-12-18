import SwiftUI

extension EnvironmentValues {
    /// The chat a panel is pinned to: a thread of this project shown from another window, which keeps showing it
    /// when the project's own selection moves (`IDEAIProjectConversation`). Nil: the panel follows the selection.
    /// Read it through `IDEAgentController.shown(_:)`, which ignores a chat that is no longer one of the controller's.
    @Entry var pinnedConversation: IDEAgentConversation?

    /// What a panel does to move its view to another chat of the project. Nil: select it in the controller, which
    /// is what a panel that follows the selection shows. A pinned panel sets it to pin the other chat instead.
    @Entry var showConversation: ((IDEAgentConversation) -> Void)?
}
