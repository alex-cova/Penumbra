import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// Opening files and folders into the window, replacing or closing its project, and applying a new root.
extension IDEWorkspace {

    public func openFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url, let self else {
                return
            }
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            Task { await self.openDocument(from: url) }
        }
    }

    /// Open Folder…: the chosen folder goes through the router, so it opens here when this window is
    /// empty, focuses the window that already has it, or asks whether to replace this project or
    /// open a new window.
    public func openFolder() {
        IDEWindowRegistry.shared.chooseFolder(from: .window(windowID))
    }

    /// Makes `url` this window's project. The router calls it for an empty window; `replaceProject`
    /// calls it after clearing the old one.
    func openProjectFolder(_ url: URL) {
        sidebar.isSidebarVisible = true
        applyProjectRoot(url)
        showsWelcome = !hasOpenDocuments
        refreshPresentation()
        persistence.save()
        if let request = aiMode.pendingOpen {
            aiMode.pendingOpen = nil
            aiMode.applyOpen(request)
        }
        // A project the New Project wizard just made opens on its main file.
        if let file = IDENewProjectOpenRequests.take(for: url) {
            Task { await openDocument(from: file) }
        }
    }

    /// Replaces this window's project and tabs with `url`, after confirming if anything is unsaved.
    func replaceProject(with url: URL) {
        guard IDEAgentCloseConfirmation(presenter: alertPresenter).confirmStopping(agent) else { return }
        guard hasUnsavedDocuments else {
            finishReplacingProject(with: url)
            return
        }
        // The same question as Close Folder: closing the old project must offer to save it.
        Task { @MainActor [weak self] in
            guard let self, await self.confirmClosingFolder(), !self.isTornDown else {
                return
            }
            self.finishReplacingProject(with: url)
        }
    }

    private func finishReplacingProject(with url: URL) {
        closeAllOpenDocuments()
        dismissProjectChrome()
        stopProjectActivity()
        openProjectFolder(url)
    }

    /// This window already has a project: ask whether `url` replaces it or opens in a new window.
    /// "Remember my choice" writes the `Open folders in` setting.
    func askHowToOpenFolder(_ url: URL) {
        var alert = IDEAlert.choice(
            "Open “\(url.lastPathComponent)” in a new window?",
            detail: "This window already has “\(project.rootURL?.lastPathComponent ?? "a folder")” open.",
            style: .informational,
            buttons: [.init(title: "New Window"), .init(title: "Replace This Window's Project"), .init(title: "Cancel")])
        alert.suppressionTitle = "Remember my choice"
        Task { [weak self, alertPresenter] in
            let choice = await alertPresenter.present(&alert, in: self?.window)
            guard let self else {
                return
            }
            let remember = alert.suppressionIsChecked
            switch choice {
            case 0:
                if remember { self.preferences.openFoldersIn = .newWindow }
                IDEWindowRegistry.shared.openNewWindow(urls: [url])
            case 1:
                if remember { self.preferences.openFoldersIn = .replace }
                self.replaceProject(with: url)
            default:
                break
            }
        }
    }

    /// Brings this window forward, selecting its tab when it is in a tab group.
    func focusWindow() {
        guard let window else {
            return
        }
        if let group = window.tabGroup, group.windows.count > 1 {
            group.selectedWindow = window
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Files and folders dropped on this window. Files open here as tabs, wherever they live; a
    /// folder is an open request made from this window.
    func openURLsDropped(_ urls: [URL]) {
        var files: [URL] = []
        var folders: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(url) } else { files.append(url) }
        }
        if !files.isEmpty {
            openDroppedURLs(files)
        }
        if !folders.isEmpty {
            IDEWindowRegistry.shared.open(urls: folders, origin: .window(windowID))
        }
    }

    /// Returns whether the main window may close. Saves what it can first and asks only about
    /// what is still unsaved (untitled buffers, files that changed on disk, failed writes).
    func confirmCloseWindow() async -> Bool {
        agentContext.keepsRunningOnWindowClose = false
        if hasUnsavedDocuments { _ = await saveAll(reason: .closingWindow) }
        guard confirmDiscardingUnsavedChanges(messageText: "Close this window?", confirmButtonTitle: "Close Window") else {
            return false
        }
        switch IDEAgentCloseConfirmation(presenter: alertPresenter).confirmClosingWindow(agent: agent, root: projectRootURL) {
        case .keepRunning:
            agentContext.keepsRunningOnWindowClose = true
            return true
        case .stop:
            return true
        case .cancel:
            return false
        }
    }

    /// Closes the open project folder, all editor tabs, and project-scoped panels. An editor with
    /// unsaved changes asks first (Save, Don't Save, Cancel). Terminals leave the folder and start
    /// in the home directory, which is what a later reopen restores.
    public func closeFolder() {
        guard project.rootURL != nil else {
            return
        }
        guard IDEAgentCloseConfirmation(presenter: alertPresenter).confirmStopping(agent) else { return }
        guard hasUnsavedDocuments else {
            finishClosingFolder()
            return
        }
        Task { @MainActor [weak self] in
            guard let self, await self.confirmClosingFolder(), self.project.rootURL != nil else {
                return
            }
            self.finishClosingFolder()
        }
    }

    /// Save writes what it can (and asks again when a file cannot be saved). Don't Save drops the
    /// edits. Cancel leaves the folder open.
    private func confirmClosingFolder() async -> Bool {
        switch folderCloseResolver(unsavedPromptText()) {
        case .cancel:
            return false
        case .discard:
            return true
        case .save:
            return await saveForClosing(workbench.allDocuments())
        }
    }

    private func finishClosingFolder() {
        closeAllOpenDocuments()
        dismissProjectChrome()
        stopProjectActivity()
        dismissProjectBottomTabs()
        applyProjectRoot(nil)
        resetTerminalsToDefaultDirectory()
        openEmptyFileIfNeeded()
        showsWelcome = !hasOpenDocuments
        refreshPresentation()
        persistence.save()
    }

    /// Points every shell at the directory a new tab would use (the home directory once the folder
    /// is closed) and restarts a shell that was somewhere else.
    private func resetTerminalsToDefaultDirectory() {
        bottomPanel.resetShells(to: defaultTerminalDirectory())
    }

    func openDroppedURLs(_ urls: [URL]) {
        Task {
            for url in urls {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                    continue
                }
                if isDirectory.boolValue {
                    openProjectFolder(url)
                } else {
                    await openDocument(from: url)
                }
            }
        }
    }

    private func closeAllOpenDocuments() {
        let snapshots = workbench.panes.map { pane in
            (pane.id, pane.documents.map(\.id))
        }
        for (paneID, documentIDs) in snapshots {
            guard let pane = workbench.layout.findPane(id: paneID) else { continue }
            for documentID in documentIDs {
                closeDocument(documentID, in: pane)
            }
        }
    }

    /// Problems, Debug and what the project ran or produced (Run output, coverage, hierarchies, the
    /// SwiftUI canvas) belong to the project that was closed: the debugger goes back to idle (a
    /// finished session would keep its tab), and the panel falls back to the shell when it was
    /// showing a tab that is gone, so a later Untitled file does not show a blank Problems page.
    private func dismissProjectBottomTabs() {
        debugger.resetForClosedProject()
        // What the project started or produced goes with it, as when the window closes.
        runs.reset()
        runProviders.stopAll()
        coverage.clear()
        hierarchies.closeAllHierarchies()
        swiftUIPreview.reset()
        bottomTabs.fallBackFromUnavailableTabs()
    }

    private func dismissProjectChrome() {
        sidebar.isSidebarVisible = false
        findInFiles.isVisible = false
        closeUsages()
        hierarchies.closeTypeHierarchy()
        hierarchies.closeCallHierarchy()
        closeTestResults()
        problems.clearCompilerDiagnostics()
        problems.clearBuildDiagnostics()
        Task { await javaSupport.buildDiagnostics.clearAll() }
    }

    func reloadProject() {
        projectSystems.active?.reload()
    }

    /// Reloads the system the banner is about, which is the first active system whose build files
    /// changed. A Gradle-only project has one system, so this is the same reload as ``reloadProject``.
    func reloadPendingProject() {
        projectSystems.pendingReload?.reload()
    }

    func dismissProjectReloadBanner() {
        projectSystems.pendingReload?.dismissConfigurationChanges()
    }

    /// Everything in the window that reacts to disk changes, as one subscriber list of the one
    /// watcher. Installed at bootstrap (a window with no folder still watches its open files) and
    /// again whenever the folder changes.
    func subscribeToProjectWatcher() {
        projectWatcher.onBatch = [{ [weak self] batch in
            guard let self else {
                return
            }
            // Open files: text tabs and hex tabs, inside the folder or not.
            let openFiles = batch.paths.union(batch.openFilePaths)
            self.diskSync.handle(paths: openFiles)
            self.noteExternalChange(of: Array(openFiles))
            if !self.multiBuffers.isEmpty {
                self.noteMultiBufferSourcesChanged(openFiles.map { URL(fileURLWithPath: $0, isDirectory: false) })
            }
            if batch.gitConfigChanged { self.github.noteGitConfigChanged() }
            // The rest is about the folder; a batch of open files outside it leaves it alone.
            guard !batch.paths.isEmpty || batch.gitMetadataChanged
                || batch.gitRefsChanged || batch.gitOperationChanged
            else { return }
            self.project.applyChanges(in: batch.affectedDirectories)
            self.localHistory.recordExternalChanges(batch.paths)
            if batch.gitRefsChanged || batch.gitOperationChanged { self.gitStatus.noteRefsChanged() }
            self.gitStatus.refresh(invalidating: batch.paths)
            self.fileIndexer.handle(batch)
            // `isDirectory:` is stated so the initializer does not `stat` every path on the main
            // actor (measured ~3 µs each: 28 ms for a 10k-file checkout batch, 9 ms without).
            // Nothing downstream reads the flag; extension-less paths are treated as directories.
            // A change inside an excluded folder is not the indexes' business.
            let indexed = batch.paths.filter { !ExcludedSourceFolders.shared.contains($0) }
            self.languages.filesDidChange(indexed.map { URL(fileURLWithPath: $0, isDirectory: false) })
            self.projectSystems.filesDidChange(batch.paths)
            // A teammate's change (a pull) or a hand edit of the shared inspection profile.
            if batch.paths.contains(where: { $0.hasSuffix("/" + IDEInspectionProfiles.projectRelativePath) }),
               self.inspections.reloadProjectFile() {
                self.javaInspectionPreferencesChanged()
            }
            // A teammate's change (a pull) or a hand edit of a shared run configuration.
            if batch.paths.contains(where: { $0.contains("/\(JavaProjectRunConfigurationFolder.relativePath)/") }) {
                self.run.refreshLastRunConfiguration()
            }
        }]
    }

    func applyProjectRoot(_ requested: URL?) {
        IDELaunchSignposts.event("applyProjectRoot")
        // Git reports paths under the work tree's resolved spelling, so a project opened through a
        // symlink (`~/work` → `/Volumes/Data/work`) has the real folder as its root: every lookup
        // the Explorer, the gutter and the Changes list make then agrees with git's paths. Recents,
        // the window title and the saved session show that folder. The same rule as the open router's.
        let url = requested.map { URL(fileURLWithPath: IDEOpenRouter.normalizedPath($0), isDirectory: true) }
        // One held access per window, released when the project changes or the window closes. It is
        // taken on the URL the user granted, not on what it resolves to.
        if let previous = project.rootURL, previous.path != url?.path {
            aiMode.presentedThread = nil
            agent.detachProjectThreads()
        }
        projectAccess.begin(requested)
        inspections.setRoot(url)
        project.setRoot(url)
        httpSupport.setProjectRoot(url)
        if let url { IDEAIProjectThreads.shared.reattach(self, root: url) }
        // The Swift run provider is chosen from the folder: an Xcode project tests with xcodebuild,
        // anything else with SwiftPM. A folder opened after launch has to be able to change that.
        runProvidersStorage?.stopAll()
        runProvidersStorage = nil
        findInFiles.projectDidChange(root: url)
        externalLibraries.clear()
        localHistory.setRoot(url)
        github.updateRepository(nil, upstream: nil)
        gitStatus.setRoot(url)
        fileIndexer.setRoot(url)
        applyExcludedFolders()
        subscribeToProjectWatcher()
        if let url {
            recents.recordProject(url)
            // Only while analytics is on, and only the build system's name (`IDETelemetry`).
            IDETelemetry.shared.projectOpened(at: url)
        }
        projectWatcher.setRoot(url)
        // The project systems first: a language reads what they decided (Java skips its whole-tree
        // index when Gradle starts from a cached model). Both are synchronous, so what follows sees them.
        testResults.gradle.clear()
        projectSystems.projectDidChange(root: url)
        languages.projectDidChange(root: url)
        languageServerHost.projectDidChange(root: url, connections: intelligenceServices.languageServerConnections)
        run.refreshLastRunConfiguration()
        debugger.refreshBreakpoints()
        refreshBookmarks()
        debugger.loadWatches()
        palette.projectRootChanged(url)
    }

    func applyLaunchConfiguration() {
        let arguments = CommandLine.arguments
        if arguments.contains("--no-metal-deferred-present") {
            UserDefaults.standard.set(false, forKey: MetalDeferredPresent.defaultsKey)
        } else if arguments.contains("--metal-deferred-present") {
            UserDefaults.standard.set(true, forKey: MetalDeferredPresent.defaultsKey)
        }
        if arguments.contains("--sync-keystroke-parse") {
            UserDefaults.standard.set(true, forKey: PenumbraSyncKeystrokeParse.defaultsKey)
        } else if arguments.contains("--no-sync-keystroke-parse") {
            UserDefaults.standard.set(false, forKey: PenumbraSyncKeystrokeParse.defaultsKey)
        }
    }
}
