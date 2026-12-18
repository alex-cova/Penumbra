import AppKit
import Foundation
import Observation

/// What the AI mode controller asks of its window: the mode it is in, the agent and the plain chats
/// whose models it sets up, and where the project is.
@MainActor
protocol IDEAIModeHost: AnyObject {
    var mode: IDEWindowModeController { get }
    var agent: IDEAgentController { get }
    var aiChat: IDEAIChatController { get }
    var isTornDown: Bool { get }
    var projectRootURL: URL? { get }
    var windowID: UUID { get }
}

/// What AI mode keeps beside the window mode itself (`IDEWindowModeController`): the Browser tab's
/// page and the notes on it, what the Changes tab worked out, the model setup sheet, and opening a
/// project in AI mode. Owned by `IDEWorkspace` as `aiMode`; the agent reaches the Browser tab through
/// `IDEAgentHost.agentBrowserTab`.
@MainActor
@Observable
final class IDEAIModeController {
    /// What the Changes tab has worked out per file (diffs are computed off the main actor and kept here).
    @ObservationIgnored let changes = IDEAIChangesModel()
    /// The Browser tab's page, created when the tab first shows and dropped in `teardown()`. Observed, so
    /// the tab redraws once `ensureBrowser()` has made it.
    var browser: IDEAIBrowserModel?
    /// The Browser tab's address, readable from anywhere before the page object exists.
    @ObservationIgnored let browserPageInfo = IDEAIBrowserPageInfo()
    /// What to do in AI mode once the folder being opened here is the project; see `applyOpen`.
    var pendingOpen: IDEAIOpenRequest?
    var presentedThread: IDEAIThreadAddress?
    /// The Manage Models sheet of AI mode.
    var isModelsPresented = false
    /// The guided "Set up a model" sheet of AI mode, for the tab that asked.
    var modelSetup: IDEAITab?
    /// Set once the sheet has opened on its own, so it never opens by itself twice in a window.
    var hasOfferedModelSetup = false
    @ObservationIgnored private weak var host: (any IDEAIModeHost)?

    func attach(host: any IDEAIModeHost) {
        self.host = host
    }

    /// The window is closing: the page and the diffs go.
    func teardown() {
        browser?.teardown()
        browser = nil
        changes.reset()
    }

    // MARK: - Browser tab

    /// The notes the user wrote on the Browser tab's page that the agent has not answered, oldest first.
    /// A note the agent pinned itself is not the user's request, so it is not here.
    func browserNotes() -> [IDEAIAnnotation] {
        (browser?.annotations.items ?? []).filter { $0.status != .addressed && $0.author == .user }
    }

    /// Shows the Browser tab in AI mode so the user can watch the agent drive it. It never leaves the editor for
    /// AI mode on the agent's say-so: from the editor this is `false` and the agent does not act.
    func revealBrowser() -> Bool {
        guard let mode = host?.mode, mode.isAIMode else {
            return false
        }
        if mode.aiTab != .code { mode.aiTab = .code }
        mode.showsAIInspector = true
        mode.aiInspectorTab = .browser
        return true
    }

    func markBrowserNotesSent(_ ids: [UUID]) {
        guard !ids.isEmpty else {
            return
        }
        browser?.annotations.markSent(ids)
    }

    /// Shows the Browser tab and turns on select mode, if a page is open there.
    func startBrowserSelecting() {
        guard let mode = host?.mode else {
            return
        }
        mode.showAIMode(tab: .code)
        mode.showsAIInspector = true
        mode.aiInspectorTab = .browser
        ensureBrowser()?.setPicking(true)
    }

    /// The Browser tab's page, made on first use. Nil once the window is closing.
    @discardableResult
    func ensureBrowser() -> IDEAIBrowserModel? {
        guard host?.isTornDown == false else {
            return nil
        }
        if let browser {
            return browser
        }
        let model = IDEAIBrowserModel(pageInfo: browserPageInfo)
        browser = model
        return model
    }

    // MARK: - Opening a project

    /// Shows this window's project in AI mode, on the chat the request names. The project must be open.
    func applyOpen(_ request: IDEAIOpenRequest) {
        presentedThread = nil
        host?.mode.showAIMode(tab: .code)
        if let chat = request.resumeChat { host?.agent.resume(chat) }
    }

    /// A project from AI mode's list: it opens where the router puts it (an empty window, a window that
    /// already has it, or a new window) and that window shows AI mode.
    func openProject(_ url: URL, resumeChat: UUID? = nil) {
        guard let host else {
            return
        }
        let request = IDEAIOpenRequest(resumeChat: resumeChat)
        if host.projectRootURL?.standardizedFileURL == url.standardizedFileURL {
            applyOpen(request)
        } else {
            IDEWindowRegistry.shared.open(urls: [url], origin: .window(host.windowID), aiOpen: request)
        }
    }

    /// Open Folder… from AI mode.
    func chooseProject() {
        guard let host else {
            return
        }
        IDEWindowRegistry.shared.chooseFolder(from: .window(host.windowID), aiOpen: IDEAIOpenRequest())
    }

    // MARK: - Model setup

    /// What `tab` still needs before a message can be sent, or `nil` when its model is usable. An
    /// external agent does its own setup, so it never asks.
    func modelSetupHint(for tab: IDEAITab, in pinned: IDEAgentConversation? = nil) -> String? {
        guard let host else {
            return nil
        }
        switch tab {
        case .chat:
            return host.aiChat.selected.setupHint
        case .code:
            let agent = host.agent
            let chat = agent.shown(pinned)
            guard !chat.isACPConversation else {
                return nil
            }
            let choice = chat.effectiveChoice
            return agent.settings.setupHint(for: choice) ?? agent.settings.codeHint(for: choice)
        }
    }

    /// Makes `choice` the model of the chat or session `tab` shows, and the one new ones start with.
    func selectModel(_ choice: IDEAIModelChoice, for tab: IDEAITab, in pinned: IDEAgentConversation? = nil) {
        guard let host else {
            return
        }
        switch tab {
        case .chat:
            host.aiChat.choose(choice)
        case .code:
            host.agent.shown(pinned).modelChoice = choice
            IDEAISettings.shared.codeChoice = choice
            host.agent.newChatChoice = choice
        }
    }

    func requestModelSetup(for tab: IDEAITab) {
        modelSetup = tab
    }

    /// Opens the setup sheet the first time AI mode shows a tab with no usable model. External agents are
    /// looked for first, so the sheet has them on top as soon as it opens; none is chosen for the user.
    /// Then the installed models are read: Chat falls back to an Ollama or on-device model once the list
    /// is known, and the sheet must not flash up for a setup that already works.
    func offerModelSetupIfNeeded() async {
        guard !hasOfferedModelSetup, let host else {
            return
        }
        if host.mode.aiTab == .code {
            await host.agent.settings.refreshACPPath()
            await IDEACPAdapterManager.shared.load()
        }
        IDELocalModelsStore.shared.prepareIfNeeded()
        await host.agent.settings.refreshOllamaModels(adjustSelection: false)
        await host.agent.settings.refreshAppleModels()
        guard !hasOfferedModelSetup, host.mode.isAIMode, modelSetup == nil,
              modelSetupHint(for: host.mode.aiTab) != nil else { return }
        hasOfferedModelSetup = true
        modelSetup = host.mode.aiTab
    }
}
