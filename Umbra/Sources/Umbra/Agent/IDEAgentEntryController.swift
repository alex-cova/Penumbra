import AppKit
import EditorIntelligence
import Foundation
import Penumbra

/// What the agent entry points ask of their window: the project, the active editor and tab, the
/// agent that receives the prompt, and how a file is named to the model.
@MainActor
protocol IDEAgentEntryHost: IDEEditorAccess {
    var hasOpenProject: Bool { get }
    var agent: IDEAgentController { get }
    var activeSelectedDocument: WorkbenchDocument? { get }
    var projectRootURL: URL? { get }
    var mode: IDEWindowModeController { get }
    var alertPresenter: any IDEAlertPresenting { get }
    func focusActiveEditor()
    func showLocalHistory(project: Bool)
    func focusOpenDocument(_ url: URL, selecting range: NSRange?) -> Bool
    func openDocument(from url: URL, selecting range: NSRange?, inRightSplit: Bool, asHex: Bool) async
}

extension IDEAgentEntryHost {
    func showLocalHistory() { showLocalHistory(project: false) }
    func openDocument(from url: URL, selecting range: NSRange?) async {
        await openDocument(from: url, selecting: range, inRightSplit: false, asHex: false)
    }
}

/// The editor's "Ask Agent About Selection", "Run with Agent" and "Fix with Agent": they compose a
/// prompt (`IDEAgentPrompts`) from the active editor and hand it to the agent's composer. Owned by
/// `IDEWorkspace` as `agentEntry`.
@MainActor
final class IDEAgentEntryController {
    private weak var host: (any IDEAgentEntryHost)?
    weak var backgroundViewer: IDEWorkspace?

    /// Project-relative when the file is inside the project, as the model names files.
    func relativePath(_ url: URL) -> String {
        guard let root = host?.projectRootURL?.standardizedFileURL.path else {
            return url.path
        }
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }

    func attach(host: any IDEAgentEntryHost) {
        self.host = host
    }

    /// "Ask Agent About Selection": quotes the selected code in the composer for the user to add a question to.
    func askAboutSelection(in textView: TextView, url: URL?, range: NSRange) {
        guard host?.hasOpenProject == true, let url, range.length > 0, let selected = textView.text(in: range), !selected.isEmpty else {
            return
        }
        let start = (textView.textLocation(at: range.location)?.lineNumber ?? 0) + 1
        // A selection that ends right after a newline doesn't include the next line.
        let trimmed = selected.hasSuffix("\n") ? String(selected.dropLast()) : selected
        let end = start + trimmed.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        host?.agent.compose(
            IDEAgentPrompts.aboutSelection(path: relativePath(url), startLine: start, endLine: end, text: selected), send: false)
    }

    func askAboutActiveSelection() {
        guard let textView = host?.activeEditor?.textView, let url = host?.activeSelectedDocument?.url else {
            return
        }
        askAboutSelection(in: textView, url: url, range: textView.selectedRange)
    }

    /// Whether the active tab is a Markdown text file that "Run with Agent" can send.
    var canRunMarkdown: Bool {
        guard host?.hasOpenProject == true, let document = host?.activeSelectedDocument else {
            return false
        }
        return document.languageIdentifier == "markdown" && document.contentKind == .text
    }

    /// "Run with Agent": sends the selection, or the whole Markdown file, to the Agent chat. The live
    /// buffer is used, so unsaved edits count and nothing is saved.
    func runActiveMarkdown() {
        guard let prompt = activeMarkdownRunPrompt() else {
            return
        }
        host?.agent.compose(prompt, send: true)
    }

    /// What "Run with Agent" would send for the active tab, or `nil` when it cannot run or is empty.
    func activeMarkdownRunPrompt() -> String? {
        guard canRunMarkdown, let textView = host?.activeEditor?.textView else {
            return nil
        }
        let range = textView.selectedRange
        let selection = range.length > 0 ? textView.text(in: range) : nil
        return IDEAgentPrompts.markdownRun(text: textView.text, selection: selection)
    }

    /// "Fix with Agent" on a Problems row: starts a run at once, because the user asked for exactly that.
    func fixProblem(_ row: ProblemRow) {
        guard host?.hasOpenProject == true, let host else {
            return
        }
        let start = row.diagnostic.range.start
        host.agent.compose(
            IDEAgentPrompts.fixProblem(
                path: relativePath(row.url), line: start.line + 1, column: start.column + 1,
                severity: IDEProblemStyle.label(for: row.diagnostic.severity), source: row.diagnostic.source,
                message: row.diagnostic.message),
            send: true)
    }

    func contextMenuItems(context: EditorContextMenuContext, textView: TextView, url: URL?) -> [NSMenuItem] {
        guard host?.hasOpenProject == true, let url else {
            return []
        }
        var items: [NSMenuItem] = []
        if let range = context.selectedRange, range.length > 0 {
            items.append(IDEClosureMenuItem(title: "Ask Agent About Selection") { [weak self, weak textView] in
                guard let self, let textView else {
                    return
                }
                self.askAboutSelection(in: textView, url: url, range: range)
            })
        }
        if canRunMarkdown {
            items.append(IDEClosureMenuItem(title: "Run with Agent") { [weak self] in
                self?.runActiveMarkdown()
            })
        }
        return items.isEmpty ? [] : [.separator()] + items
    }

    // MARK: - Panel, chats and commands

    func togglePanel() {
        guard host?.hasOpenProject == true, let host else {
            return
        }
        if host.agent.isPanelVisible {
            hidePage()
        } else {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { host.agent.showPanel() }
        }
    }

    /// A new chat tab (an empty one is reused), with the caret in its message field.
    func newChat() {
        guard host?.hasOpenProject == true, let host else {
            return
        }
        host.agent.newConversation()
        host.agent.showPanel()
    }

    func selectChat(_ step: Int) {
        guard host?.hasOpenProject == true, let host else {
            return
        }
        host.agent.selectNeighbor(step)
        host.agent.showPanel()
    }

    /// A built-in command from the palette. Chat commands open the panel first. `/rename` without a
    /// name stays a notice; the palette asks for the name instead.
    func runCommand(_ command: IDEAgentBuiltInCommand) {
        guard host?.hasOpenProject == true, let host else {
            return
        }
        switch command {
        case .history:
            host.showLocalHistory()
        case .rename:
            host.agent.showPanel()
            promptRename()
        default:
            host.agent.showPanel()
            host.agent.runBuiltIn(command)
        }
    }

    func promptRename() {
        guard let host, let name = host.alertPresenter.promptForText(
            "Rename Chat", detail: "Leave it empty to use the first message.",
            initial: host.agent.selected.title, confirm: "Rename") else { return }
        host.agent.rename(host.agent.selected.id, to: name)
    }

    /// Closes the chat page and puts the caret back in the editor.
    func hidePage() {
        guard let host, host.agent.isPanelVisible else {
            return
        }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { host.agent.isPanelVisible = false }
        host.focusActiveEditor()
    }

    /// Where a "files changed" card's Review changes (and the Activity list's) goes: that chat's changes, in the
    /// placement the window is in. In AI mode it is the inspector's Changes tab, beside the conversation;
    /// docked or expanded it is the Changes popover under the panel's header. Either way the chat is selected first,
    /// so the diffs come from its own worktree, and each file's diff opens beside the chat without leaving it.
    func reviewChanges(conversationID: UUID) {
        guard let host else {
            return
        }
        host.agent.select(conversationID)
        if let backgroundViewer {
            backgroundViewer.mode.aiInspectorTab = .changes
            backgroundViewer.mode.showsAIInspector = true
            return
        }
        if host.mode.current == .ai {
            host.mode.aiInspectorTab = .changes
            host.mode.showsAIInspector = true
        } else {
            host.agent.showPanel()
            host.agent.changesRequest += 1
        }
    }

    /// Puts the conversation back at full width in AI mode and the caret in its message field. The editor stays
    /// mounted, so its tabs, unsaved edits and carets are there when a file is opened again.
    func collapseChatEditor() {
        guard let host, host.mode.showsChatEditor else {
            return
        }
        host.mode.showsChatEditor = false
        host.agent.composerFocusRequest += 1
    }

    /// Called when the editor's tabs change: closing the last one while the editor shows beside the chat
    /// gives the chat the whole width again.
    func syncChatEditor(hasDocuments: Bool) {
        guard let host, host.mode.showsChatEditor else {
            return
        }
        if hasDocuments {
            host.mode.chatEditorSawDocument = true
        } else if host.mode.chatEditorSawDocument {
            collapseChatEditor()
        }
    }

    /// Opens a file the model cited. An already-open file is focused without reloading, so unsaved
    /// edits stay, and the caret is placed from that buffer rather than the copy on disk.
    func openCitedFile(_ reference: IDEAgentFileLinks.Reference) async {
        guard let host else {
            return
        }
        if backgroundViewer != nil {
            host.agent.showToast(.init(title: "Open the project window to view this file.", detail: reference.path))
            return
        }
        let root = host.projectRootURL
        // A file outside the project opens too: the link was clicked, so the user wants it.
        guard let url = IDEAgentFileLinks.resolveAnywhere(reference.path, under: root) else {
            host.agent.showToast(IDEAgentToast(title: "\(reference.path) is not a file in this project", kind: .error))
            return
        }
        host.mode.showEditorBesideChat()
        host.agent.dockTemporarily()
        host.activeEditor?.textView.recordNavigationCheckpoint()
        let range = await citedSelection(reference, in: url)
        if host.focusOpenDocument(url, selecting: range) {
            return
        }
        await host.openDocument(from: url, selecting: range)
    }

    func citedSelection(_ reference: IDEAgentFileLinks.Reference, in url: URL) async -> NSRange? {
        guard let line = reference.line else {
            return nil
        }
        let column = max(reference.column ?? 1, 1)
        if let live = host?.openBufferText(for: url) {
            return IDEWorkspace.utf16Range(ofLine: line, column: column, in: live)
        }
        return await Task.detached { IDEWorkspace.utf16Range(ofLine: line, column: column, in: url) }.value
    }
}
