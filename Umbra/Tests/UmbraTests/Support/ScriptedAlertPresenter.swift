import AppKit
@testable import Umbra

/// Answers a workspace's alerts from a script and records what was asked. Assign it to
/// `IDEWorkspace.alertPresenter`. A question past the end of the script gets the answer that does
/// not confirm.
@MainActor
final class ScriptedAlertPresenter: IDEAlertPresenting {
    enum Answer {
        case confirm
        case decline
        case button(Int)
        /// Types into the prompt's field and presses its first button.
        case text(String)
    }

    private(set) var asked: [IDEAlert] = []
    private var answers: [Answer]

    init(_ answers: [Answer] = []) {
        self.answers = answers
    }

    func present(_ alert: inout IDEAlert, in window: NSWindow?) async -> Int {
        runModal(&alert)
    }

    func runModal(_ alert: inout IDEAlert) -> Int {
        asked.append(alert)
        let declined = alert.buttons.count > 1 && alert.confirmIndex == 0 ? 1 : 0
        guard !answers.isEmpty else {
            return declined
        }
        switch answers.removeFirst() {
        case .confirm:
            return alert.confirmIndex
        case .decline:
            return declined
        case .button(let index):
            return index
        case .text(let text):
            (alert.accessory as? NSTextField)?.stringValue = text
            return 0
        }
    }
}
