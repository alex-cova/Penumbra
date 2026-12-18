import Foundation

/// What closing a project window, or replacing or closing its folder, asks about the agent threads
/// still working in it. The window calls it and acts on the answer; the wording and the rule for when
/// Keep Running is offered live here, not in `IDEWorkspace`.
@MainActor
struct IDEAgentCloseConfirmation {
    enum Outcome: Equatable {
        /// Close the window and leave the threads running without it (`IDEAIProjectThreads.detach`).
        case keepRunning
        case stop
        case cancel
    }

    let presenter: any IDEAlertPresenting

    /// The project is about to lose its folder or its window, so its threads end. True when there is
    /// nothing to stop or the user agreed.
    func confirmStopping(_ agent: IDEAgentController) -> Bool {
        let count = agent.activeThreadCount
        guard count > 0 else { return true }
        var alert = IDEAlert.confirm(
            count == 1 ? "Stop the active agent thread?" : "Stop all \(count) active agent threads?",
            detail: "Closing this project stops its agents, including threads viewed in other windows.",
            confirm: "Stop and Close")
        return presenter.confirms(&alert)
    }

    /// A window with a project is closing. Keep Running is offered only when the threads can outlive
    /// the window: there is a folder, no background project already holds it, and no Gradle or Maven
    /// run depends on the window's tool windows. Otherwise it is the plain stop question.
    func confirmClosingWindow(agent: IDEAgentController, root: URL?) -> Outcome {
        guard agent.activeThreadCount > 0 else { return .stop }
        guard let root, IDEAIProjectThreads.shared.backgroundProject(at: root) == nil,
              !agent.isGradleRunActive, !agent.isMavenRunActive else {
            return confirmStopping(agent) ? .stop : .cancel
        }
        var alert = IDEAlert.choice(
            "Keep agents running in “\(root.lastPathComponent)”?",
            detail: "Background threads continue until they finish or Umbra quits. Open AI Mode to review them. Editor tools require reopening the project.",
            style: .informational,
            buttons: [.init(title: "Keep Running"), .init(title: "Stop and Close"), .init(title: "Cancel")])
        switch presenter.runModal(&alert) {
        case 0: return .keepRunning
        case 1: return .stop
        default: return .cancel
        }
    }
}
