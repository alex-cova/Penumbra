import AppKit
import Observation

/// What the window-mode controller asks of its window: the shells and panel the terminal mode
/// covers it with, the editor's key-view loop and focus, and when to save.
@MainActor
protocol IDEWindowModeHost: AnyObject {
    var isEmpty: Bool { get }
    var startupMode: IDEStartupMode { get }
    var terminal: IDETerminalController { get }
    var bottomPanel: IDEBottomPanelModel { get }
    func saveSession()
    /// AI mode covers the editor, so its text view must leave the key-view loop.
    func prepareForAIMode()
    func refreshEditorKeyLoop()
    func focusActiveEditor()
    /// Takes the keyboard from the editor (a covering mode has none of its own text view yet).
    func releaseKeyFocus()
}

/// Which mode the window is in: the editor, AI mode over it, or Terminal mode over it, and AI mode's
/// own state (its tab, the chat list, the Changes / Plan / Browser panel). The editor stays mounted
/// underneath either mode. Owned by `IDEWorkspace` as `mode`; the session saves and restores it.
@MainActor
@Observable
final class IDEWindowModeController {
    /// Editor, or AI mode or Terminal mode over the whole window.
    var current: IDEWindowMode = .editor {
        didSet {
            if oldValue != current {
                showsChatEditor = false
                noteChanged()
            }
        }
    }
    /// Reveal the existing editor beside the conversation without changing window mode.
    var showsChatEditor = false {
        didSet {
            if oldValue && !showsChatEditor {
                chatEditorSawDocument = false
                if isAIMode { host?.releaseKeyFocus() }
            }
        }
    }
    /// A document has been open while the editor showed beside the chat, so an empty editor now means the last
    /// tab was closed (and the editor goes away), not that the file is still on its way.
    var chatEditorSawDocument = false

    /// A file, diff or text is shown beside AI mode's conversation instead of leaving the mode. Outside AI
    /// mode there is nothing to do: the editor is already there.
    func showEditorBesideChat() {
        if isAIMode { showsChatEditor = true }
    }

    /// Which half of AI mode shows.
    var aiTab: IDEAITab = .code {
        didSet { if oldValue != aiTab { noteChanged() } }
    }
    /// Whether AI mode's list of chats is shown.
    var showsAISidebar = true
    /// Whether the Changes / Plan / Browser panel shows to the right of Code's conversation, and which tab.
    var showsAIInspector = false {
        didSet { if oldValue != showsAIInspector { noteChanged() } }
    }
    var aiInspectorTab: IDEAIInspectorTab = .changes {
        didSet { if oldValue != aiInspectorTab { noteChanged() } }
    }
    /// The panel's width; `IDERootView` owns the drag and mirrors it here, like `agentPanelWidth`.
    var aiInspectorWidth = IDEAIInspector.defaultWidth
    /// The conversation's width while a file is open beside it (`showsChatEditor`); `IDERootView` owns the
    /// drag and mirrors it here, like `aiInspectorWidth`.
    var aiChatSplitWidth = IDEWindowModeController.defaultChatSplitWidth
    static let defaultChatSplitWidth = 460.0
    /// Set while a saved window comes back, which is not a change worth saving.
    @ObservationIgnored var isRestoring = false
    @ObservationIgnored private weak var host: (any IDEWindowModeHost)?

    func attach(host: any IDEWindowModeHost) {
        self.host = host
    }

    var isAIMode: Bool { current == .ai }
    var isTerminalMode: Bool { current == .terminal }
    var isGitMode: Bool { current == .git }

    private func noteChanged() {
        guard !isRestoring else {
            return
        }
        host?.saveSession()
    }

    // MARK: - AI mode

    /// Shows AI mode over the window, on `tab` when given. The editor keeps its state underneath.
    func showAIMode(tab: IDEAITab? = nil) {
        if let tab { aiTab = tab }
        guard current != .ai else {
            return
        }
        host?.prepareForAIMode()
        current = .ai
    }

    /// Back to the editor from AI mode or Terminal mode, with the caret where it was.
    func showEditorMode() {
        switch current {
        case .editor:
            return
        case .ai:
            current = .editor
            host?.focusActiveEditor()
        case .terminal:
            leaveTerminalModeForEditor(focusEditor: true)
        case .git:
            current = .editor
            host?.refreshEditorKeyLoop()
            host?.focusActiveEditor()
        }
    }

    func toggleAIMode() {
        if isAIMode { showEditorMode() } else { showAIMode() }
    }

    /// Shows or hides the Changes / Plan / Browser panel beside Code's conversation. From the editor it
    /// opens AI mode on Code first, since the panel is Code's.
    func toggleAIInspector(tab: IDEAIInspectorTab? = nil) {
        showsChatEditor = false
        if !isAIMode || aiTab != .code { showAIMode(tab: .code) }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) {
            if let tab {
                // Asking for the tab that is already showing hides the panel; any other tab switches to it.
                if showsAIInspector, aiInspectorTab == tab { showsAIInspector = false } else {
                    aiInspectorTab = tab
                    showsAIInspector = true
                }
            } else {
                showsAIInspector.toggle()
            }
        }
    }

    /// What the editor-side opens do first: a file, a diff or Settings is shown in the editor, so AI
    /// mode steps aside.
    func leaveAIModeForEditor() {
        guard current == .ai else {
            return
        }
        current = .editor
    }

    // MARK: - Git mode

    /// Shows the Git workspace over the window. The editor stays mounted underneath, so its tabs, carets
    /// and scroll positions survive. Does nothing without a repository to show.
    func showGitMode() {
        guard current != .git else {
            return
        }
        if current == .terminal { leaveTerminalModeForEditor() }
        host?.prepareForAIMode()
        current = .git
        host?.releaseKeyFocus()
    }

    func toggleGitMode() {
        if isGitMode { showEditorMode() } else { showGitMode() }
    }

    /// What the editor-side opens do first: a file or a diff tab is shown in the editor, so the Git
    /// workspace steps aside.
    func leaveGitModeForEditor() {
        guard current == .git else {
            return
        }
        current = .editor
        host?.refreshEditorKeyLoop()
    }

    // MARK: - Terminal mode

    /// Covers the window with the terminal, opening a shell when there is none. Safe to call again.
    /// It is `IDEWindowMode.terminal` over the panel's existing "expanded" state rather than a second
    /// terminal surface, so the shells are the same views as the docked panel's and none restarts
    /// when the window changes mode.
    func showTerminalMode() {
        guard let host else {
            return
        }
        host.bottomPanel.selectedTab = .terminal
        host.terminal.showTerminal()
        if !host.bottomPanel.tabs.contains(where: { $0.agentCommandID == nil }) {
            host.terminal.addTerminalTab(saveSession: false)
        }
        // Expand before the mode changes: collapsing is what leaves the mode (see
        // `toggleBottomPanelExpanded`), expanding is not.
        host.terminal.showTerminalFullscreen()
        current = .terminal
        host.refreshEditorKeyLoop()
        host.releaseKeyFocus()
        host.terminal.requestTerminalFocus()
    }

    /// Back to the editor with the terminal docked under it, as it was before it covered the window.
    /// `focusEditor` is for a switch the user asked for; a file being opened focuses itself.
    func leaveTerminalModeForEditor(focusEditor: Bool = false) {
        guard current == .terminal, let host else {
            return
        }
        current = .editor
        // Set directly, not through `toggleBottomPanelExpanded`: its `withAnimation` renders the pending mode
        // change halfway, and the panel could then miss the collapse and stay over the editor. The root view
        // animates `isExpanded` by itself.
        host.bottomPanel.isExpanded = false
        host.refreshEditorKeyLoop()
        if focusEditor { host.focusActiveEditor() }
    }

    func toggleTerminalMode() {
        if isTerminalMode { showEditorMode() } else { showTerminalMode() }
    }

    // MARK: - Startup

    /// Applies the startup mode to a window that has nothing to restore. `.ide` leaves the window as
    /// it is, so Welcome and "Open with empty file" behave as they always did.
    func applyStartupModeIfNeeded() {
        guard current == .editor, host?.isEmpty == true, let mode = host?.startupMode else {
            return
        }
        applyStartupMode(mode)
    }

    private func applyStartupMode(_ mode: IDEStartupMode) {
        switch mode {
        case .ide:
            break
        case .agentic:
            showAIMode(tab: .code)
        case .terminal:
            showTerminalMode()
        }
    }

    /// The first-run guide's choice reaches the window it was made in, once the guide closes. Only a
    /// window that is still blank changes: one that already has a folder or files stays as it is.
    func applyChosenStartupModeAfterFirstRun() {
        applyStartupModeIfNeeded()
    }
}
