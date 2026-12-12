import AppKit
import Penumbra

/// What the find router asks of its window: who has the keyboard, the active tab, and the editor's
/// own find and replace panels.
@MainActor
protocol IDEBufferFindHost: IDEWindowAccess {
    var mode: IDEWindowModeController { get }
    var agent: IDEAgentController { get }
    var activeSelectedDocument: WorkbenchDocument? { get }
    func showHexFind()
    /// Moves the keyboard to the active pane's table search, when a table preview is showing.
    func focusCSVSearchIfVisible() -> Bool
    func toggleEditorFindPanel()
    func toggleEditorReplacePanel()
}

/// Find (⌘F) and Replace (⌥⌘F): where they go depends on what has the keyboard. The agent's message
/// field, a terminal, a hex tab, a read-only log and a table preview each have their own find;
/// otherwise the editor's panel opens. Owned by `IDEWorkspace` as `bufferFind`.
@MainActor
final class IDEBufferFindController {
    private weak var host: (any IDEBufferFindHost)?

    func attach(host: any IDEBufferFindHost) {
        self.host = host
    }

    func showFind() {
        guard let host else { return }
        let responder = host.window?.firstResponder
        // The agent's message field (or its find field) has the keyboard: find in the chat. AI mode's
        // Chat tab has its own conversation and no find bar.
        let isAIChat = host.mode.current == .ai && host.mode.aiTab == .chat
        if !isAIChat, responder is IDEAgentComposerTextView || host.agent.isFindFieldFocused {
            host.agent.isFindBarOpen = true
            host.agent.findRequest += 1
            return
        }
        // The terminal (or its find bar) has the keyboard: find in that session's output, not in the
        // editor behind it.
        if let terminal = IDETerminalHostView.owning(responder) {
            terminal.showFindBar()
            return
        }
        if host.activeSelectedDocument?.contentKind == .binary {
            host.showHexFind()
            return
        }
        // A read-only log with focus (the HTTP response) has its own find bar; the editor's
        // would open on a view the user is not looking at.
        if let log = NSApp.keyWindow?.firstResponder as? NSTextView, log.usesFindBar, !log.isEditable {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            log.performFindPanelAction(item)
            return
        }
        // A table preview has no editor find bar; ⌘F goes to the table's own search field.
        if host.focusCSVSearchIfVisible() { return }
        host.toggleEditorFindPanel()
    }

    func showReplace() {
        host?.toggleEditorReplacePanel()
    }
}
