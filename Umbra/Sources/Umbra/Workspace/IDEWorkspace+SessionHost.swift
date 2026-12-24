import AppKit
import Foundation
import Penumbra

/// The window's side of `IDESessionController`: what a stored `IDEWindowSession` holds, read from and
/// written back to the window's own state. Glue only; when a session is saved, and for whom, is the
/// controller's.
extension IDEWorkspace: IDESessionHost {
    func makeSession(
        sidebarWidth: Double? = nil,
        projectSidebarWidth: Double? = nil,
        terminalHeight: Double? = nil
    ) -> IDEWindowSession {
        // Only one shell comes back: the selected one, else the first. Split panes and the other
        // shells are not restored (the next launch opens one console).
        let allShells = bottomPanel.tabs.filter { $0.agentCommandID == nil && $0.commandLaunch == nil }
        let keptShell = allShells.first { $0.id == bottomPanel.selectedTabID } ?? allShells.first
        let shells = keptShell.map { [$0] } ?? []
        let selectedShell = keptShell?.id
        syncLiveTextForSession()
        storeMultiBufferRecipes()
        return IDEWindowSession(
            windowID: windowID,
            restoration: hasOpenDocuments && !hasOnlyUntouchedEmptyFile ? workbench.makeRestorationState() : nil,
            databaseConsoles: databaseSupport.consolesByDocumentID.isEmpty ? nil : databaseSupport.consolesByDocumentID,
            databaseExplorer: databaseSupport.explorerState,
            projectRootBookmark: project.makeBookmarkData(),
            sidebarWidth: sidebarWidth ?? self.sidebar.sidebarWidth,
            isSidebarVisible: sidebar.isSidebarVisible,
            projectSidebarWidth: projectSidebarWidth ?? self.sidebar.projectSidebarWidth,
            isProjectSidebarVisible: sidebar.isProjectSidebarVisible,
            isTerminalVisible: bottomPanel.isVisible,
            terminalHeight: terminalHeight ?? bottomPanel.height,
            terminalTabs: shells.isEmpty ? nil : shells,
            selectedTerminalTabID: selectedShell,
            dockerContext: dockerContext.isEmpty ? nil : dockerContext,
            sidebarTab: sidebar.selectedSidebarTab,
            closedSidebarTabs: sidebar.closedSidebarTabs.sorted { $0.rawValue < $1.rawValue },
            isAgentPanelVisible: agent.isPanelVisible && !agent.settings.opensAsPage,
            agentPanelWidth: agentPanelWidth,
            agentChats: agent.restorableTabs.ids,
            agentSelectedChat: agent.restorableTabs.selected,
            windowMode: mode.current,
            aiTab: mode.aiTab,
            isAIInspectorVisible: mode.showsAIInspector,
            aiInspectorTab: mode.aiInspectorTab,
            aiInspectorWidth: mode.aiInspectorWidth,
            aiChatSplitWidth: mode.aiChatSplitWidth
        )
    }

    /// A session stores a tab's text from `WorkbenchDocument.text`, which the live editor only
    /// refreshes after a debounce or when its tab is left. Quitting soon after an edit would
    /// otherwise restore the text the tab had before it. File-backed tabs store no text.
    ///
    /// Not gated on the buffer generation: other paths (mirroring edits to a split) advance
    /// `loadedBufferGeneration` without writing `document.text`, which hid stale text here.
    func syncLiveTextForSession() {
        for pane in workbench.panes {
            guard let document = pane.selectedDocument,
                  document.contentKind == .text,
                  !document.isFileBacked,
                  let host = editorHosts.peek(pane.id),
                  host.loadedDocumentID == document.id
            else { continue }
            syncTextViewToDocument(host.textView, document: document, from: host)
        }
    }

    // swiftlint:disable:next function_body_length
    func loadSession(_ session: IDEWindowSession) {
        databaseSupport.explorerState = session.databaseExplorer ?? .init()
        sidebar.isSidebarVisible = false
        sidebar.selectedSidebarTab = session.sidebarTab ?? .explorer
        sidebar.closedSidebarTabs = Set(session.closedSidebarTabs ?? []).subtracting([.explorer])
        seedPanelWidths(from: session)
        sidebar.isProjectSidebarVisible = session.isProjectSidebarVisible
        // The bottom panel always starts collapsed, whatever the window was showing when it was
        // closed or the app quit; its height and shell are still restored for the next open.
        bottomPanel.isVisible = false
        bottomPanel.isExpanded = false
        bottomPanel.height = session.terminalHeight
        bottomPanel.tabs = session.terminalTabs ?? []
        dockerContext = session.dockerContext ?? ""
        bottomPanel.selectedTabID = session.selectedTerminalTabID
        if let selectedID = bottomPanel.selectedTabID,
           !bottomPanel.tabs.contains(where: { $0.id == selectedID }) {
            bottomPanel.selectedTabID = bottomPanel.tabs.first?.id
        }
        // Same path as Open Folder, so a restored Gradle project syncs instead of only rebuilding
        // the sidebar. `restoreRoot` alone never reached `javaSupport.setProjectRoot`.
        // A bookmark that no longer resolves falls back to the most recent project. No bookmark
        // means the folder was closed, so nothing is reopened.
        var restoredRoot = project.rootURL(from: session.projectRootBookmark)
        if restoredRoot == nil, session.projectRootBookmark != nil {
            restoredRoot = recents.projects.first { FileManager.default.fileExists(atPath: $0.path) }
        }
        applyProjectRoot(restoredRoot)
        if hasOpenProject {
            // A reopened project shows its Explorer, as Open Folder does.
            sidebar.isSidebarVisible = true
            sidebar.selectedSidebarTab = .explorer
        }
        agentPanelWidth = session.agentPanelWidth ?? IDEAppearance.Spacing.agentPanelWidth
        mode.isRestoring = true
        restoredSavedWindowMode = session.windowMode != nil
        // The Git workspace is not restored: a window comes back in the editor.
        mode.current = session.windowMode == .git ? .editor : (session.windowMode ?? .editor)
        mode.aiTab = session.aiTab ?? .code
        mode.showsAIInspector = session.isAIInspectorVisible ?? false
        mode.aiInspectorTab = session.aiInspectorTab ?? .changes
        mode.aiInspectorWidth = session.aiInspectorWidth ?? IDEAIInspector.defaultWidth
        mode.aiChatSplitWidth = session.aiChatSplitWidth ?? IDEWindowModeController.defaultChatSplitWidth
        mode.isRestoring = false
        if mode.current == .terminal { restoreTerminalMode() }
        if hasOpenProject {
            // Restoring is not a change worth saving: the rest of the window is not back yet.
            agent.withoutLayoutNotifications {
                agent.restoreTabs(session.agentChats ?? [], selected: session.agentSelectedChat)
                agent.isPanelVisible = session.isAgentPanelVisible == true && !agent.settings.opensAsPage
            }
        }

        guard let restoration = session.restoration else {
            sessionRestoreTask = Task {
                await restoreRecoveredDocuments()
                rebuildLayoutHosts()
                refreshPresentation()
                showsWelcome = !hasOpenDocuments
            }
            return
        }
        do {
            workbench.restore(from: restoration, languageResolver: IDELanguageSupport.languageResolver)
            markRestoredMultiBuffersClean()
            // Restored files were not opened through `openDocument`, so give each its starting point too.
            for document in workbench.allDocuments() where document.contentKind == .text {
                if let url = document.url { localHistory.recordBaseline(url) }
                if let binding = session.databaseConsoles?[document.documentID.uuid] {
                    databaseSupport.bindConsole(workbenchID: document.id, documentID: document.documentID, binding: binding)
                }
            }
            for case let url? in workbench.allDocuments().map(\.url) {
                diskSync.noteLoading(path: url.standardizedFileURL.path)
            }
            isRestoringFileBackedDocuments = true
            sessionRestoreTask = Task {
                try? await workbench.reloadFileBackedDocuments(
                    languageResolver: IDELanguageSupport.fileBackedLanguageResolver,
                    languageProvider: Self.languageProvider,
                    // The label tells the policy from `languageResolver`, which is a closure too.
                    // swiftlint:disable:next trailing_closure
                    largeFilePolicy: { largeFilePolicy(for: $0) }
                )
                // The unsaved text of the previous run goes back over what the files hold.
                await restoreRecoveredDocuments()
                isRestoringFileBackedDocuments = false
                IDELaunchSignposts.event("sessionFilesRestored")
                rebuildLayoutHosts()
                refreshPresentation()
                // Tabs whose files vanished while Umbra was closed reload to empty buffers with
                // no watcher event; mark them so the tab shows the deleted-on-disk banner.
                markRestoredMissingFiles()
                showsWelcome = !hasOpenDocuments
            }
        }
    }

    /// A window saved in Terminal mode comes back covered by its shell. This sets the state directly
    /// instead of calling `mode.showTerminalMode()`: the toggles save the session, and the window is only
    /// half restored here.
    func restoreTerminalMode() {
        bottomPanel.selectedTab = .terminal
        if !bottomPanel.tabs.contains(where: { $0.agentCommandID == nil }) {
            bottomPanel.append(makeTerminalTab(cwd: nil))
        }
        bottomPanel.isVisible = true
        bottomPanel.isExpanded = true
        terminal.requestTerminalFocus()
    }

    func saveSharedState() {
        appState.save()
    }

    func forgetsFolderWhenClosing() -> Bool {
        IDEWindowRegistry.shared.forgetsFolderWhenClosing(self)
    }

    var isAppTerminating: Bool { IDEWindowRegistry.shared.isTerminating }

    func discardRecoveryCopies() {
        recoveryJournal.discardAllNow()
    }
}
