import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import EditorIntelligenceLSP
import PenumbraLanguages
import SwiftIntelligence
import os

/// The window's life: wiring its services, asking for build trust, bootstrap and teardown.
extension IDEWorkspace {

    func configureGitStatusCallbacks() {
        gitStatus.saveUnsavedEditors = { [weak self] in
            await self?.saveUnsavedEditorsInRepository() ?? []
        }
        gitStatus.hasUnsavedEditors = { [weak self] in
            self?.hasUnsavedEditorsInRepository() ?? false
        }
        notifications.onPanelPresentedChange = { [weak self] isPresented in
            self?.notificationPanelChanged(isPresented: isPresented)
        }
        gitStatus.onWorkingTreeChanged = { [weak self] in
            self?.reloadOpenEditorsAfterGitChange()
        }
        gitStatus.onWorktreesChanged = { [weak self] in
            self?.gitWorkspace.reloadWorktrees()
        }
        gitStatus.onShowComparison = { [weak self] in
            self?.bottomTabs.show(.sourceControl)
        }
        gitStatus.onGitDirectory = { [weak self] url in
            self?.projectWatcher.setGitDirectory(url)
        }
        gitStatus.onRefreshed = { [weak self] in
            guard let self else {
                return
            }
            self.github.updateRepository(self.gitStatus.repository, upstream: self.gitStatus.workspaceSnapshot?.upstream?.name)
            self.refreshBlameInOpenEditors()
            if case .unavailable = self.gitStatus.refreshState {
                self.diffs.sessions.reloadAll()
            } else {
                self.diffs.sessions.reload(relativePaths: self.gitStatus.refreshedRelativePaths)
            }
            if self.gitStatus.headMoved {
                self.changeMarkers.invalidateHeadCache()
            }
            self.refreshChangedLinesInOpenEditors(force: true, delay: .zero)
        }
    }

    /// Wires the language-server host (documents, hints, diagnostics, trust) and keeps
    /// Swift's module resolver pointed at the winning model when packages change.
    private func configureLanguageServerHost() {
        languageServerHost.documentWorkspace = workspaceBridge.workspace
        languageServerHost.onInlayHintsChanged = { [weak self] _ in
            self?.javaInlayHintsPreferenceChanged()
        }
        languageServerHost.onDiagnostics = { [weak self] uri in
            self?.diagnostics.refreshEditors(matching: uri)
        }
        languageServerHost.requestTrust = { [weak self] definition, url in
            guard let self, self.window != nil else {
                return false
            }
            let name = url.lastPathComponent
            return await self.promptProjectTrust(
                message: "Trust and run \(definition.configuration.name) for “\(name)”?",
                detail: "\(definition.configuration.name) is an external program. It can read this folder and run "
                    + "the project's tools. Trust this folder only if you trust its contents."
            )
        }
        swiftPM.onModelChanged = { [weak self] manifest, root in
            guard let self else {
                return
            }
            let resolver = manifest.flatMap { manifest in root.map { manifest.moduleResolver(root: $0) } }
            self.swiftSupport.setModuleResolver(resolver)
        }
        // A package's targets win when a folder has both a package and a project.
        xcode.onModelChanged = { [weak self] model, _ in
            guard let self, !self.swiftPM.isActive else {
                return
            }
            self.swiftSupport.setModuleResolver(model?.moduleResolver())
        }
        xcode.onDefinitionReloaded = { [weak self] in
            guard let self, let root = self.project.rootURL else {
                return
            }
            self.languageServerHost.projectDidChange(root: root, connections: self.intelligenceServices.languageServerConnections)
        }
    }

    /// Restores the saved preferences, recent lists, and window session: the first window
    /// of a launch takes the first stored session (or the recovery copies) and queues the rest.
    private func restoreSession() {
        // First use restores the saved preferences and recent lists.
        _ = IDEAppState.shared
        // Launch (or Dock reopen after closing the last window) restores every stored window: this
        // one takes the first and queues a window for each of the others. A window opened for one of
        // those takes its stored session; one opened next to another window starts empty, and so
        // does the first window when a folder or file was dropped on a closed app's Dock icon.
        let registry = IDEWindowRegistry.shared
        configureRecoveryJournal()
        if Self.isSessionPersistenceEnabled, let session = registry.takeRestoreSession() {
            restoredFromSessionJob = true
            persistence.adopt(session)
            loadSession(session)
        } else if registry.shouldRestoreLastWindow, Self.isSessionPersistenceEnabled {
            let stored = IDEWindowSessionStore.loadAll()
            let first = stored.first ?? .empty
            persistence.adopt(first)
            // The first window of a launch also takes the recovery copies of windows that have no
            // stored session (it was never written, or a write failed).
            adoptsOrphanedRecovery = Set(stored.compactMap(\.windowID))
            loadSession(first)
            registry.queueRestoredWindows(Array(stored.dropFirst()))
        } else {
            recoveryJournal.resume()
            startedAsExtraWindow = true
            // A window that does not restore still opens at the widths the user last used, which
            // is what `IDERootView` shows; the workspace must agree or its first save resets them.
            if Self.isSessionPersistenceEnabled {
                seedPanelWidths(from: IDEWindowSessionStore.load())
            }
        }
    }

    /// Wires the window's core services: blame annotations, change markers, inspections,
    /// git analysis, launch configuration, disk sync, the project watcher, debug, Problems,
    /// file mentions, database catalogs, and HTTP globals.
    private func configureCoreServices() {
        // The blame column and the profiler's line hints share the annotation column; a file with
        // hints is theirs until the user turns them off.
        blame.yieldsAnnotations = { [weak self] url in self?.profiler.hintsOwnAnnotations(of: url) ?? false }
        configureBlame()
        changeMarkers.onChangeClicked = { [weak self] textView, click in self?.showChangePopover(click, in: textView) }
        inspections.onChange = { [weak self] in self?.javaInspectionPreferencesChanged() }
        inspections.onSaveFailure = { [weak self] error in
            self?.notifications.post("Couldn't save the project's inspection profile", detail: error.localizedDescription, severity: .error)
        }
        gitStatus.codeAnalysisProvider = { [weak self] files in await self?.analyzeForCommit(files) }
        applyLaunchConfiguration()
        configureDiskSync()
        subscribeToProjectWatcher()
        debugger.attach(host: self)
        profiler.attach(host: self)
        problems.onShowTestResults = { [weak self] in
            self?.bottomTabs.show(.testResults)
        }
        intelligenceServices.markdownFileMentions.setSource { [weak self] query, limit in
            await MainActor.run { self?.agentBridge.agentFileSuggestions(query: query, limit: limit) ?? [] }
        }
        databaseSupport.sqlCompletionProvider = intelligenceServices.sqlCompletion
        databaseSupport.onSQLCatalogChange = { [weak self] connectionID in
            guard let self else {
                return
            }
            for pane in workbench.panes {
                guard let document = pane.selectedDocument,
                      databaseSupport.consoles[document.id]?.connectionID == connectionID else { continue }
                host(for: pane.id).intelligenceController?.refreshDiagnostics()
            }
        }
        let httpGlobals = httpSupport.globals
        let httpEnvironments = httpSupport.environments
        intelligenceServices.httpCompletion.setGlobals {
            var values = httpGlobals.snapshot()
            for (name, value) in httpEnvironments.selectedValues {
                values[name] = value
            }
            return values
        }
        intelligenceServices.httpCompletion.setEnvironment { fileURL in
            httpEnvironments.completionItems(fileURL: fileURL)
        }
        let httpNamedResponses = httpSupport.namedResponses
        intelligenceServices.httpCompletion.setNamedResponses {
            httpNamedResponses.snapshot()
        }
        intelligenceServices.httpCompletion.setSchemaStore(httpSupport.graphQLSchemas)
        intelligenceServices.httpSchemaHover.configure(store: httpSupport.graphQLSchemas) {
            var values = httpGlobals.snapshot()
            for (name, value) in httpEnvironments.selectedValues {
                values[name] = value
            }
            return values
        }
        intelligenceServices.httpGraphQLDiagnostics.configure(store: httpSupport.graphQLSchemas) {
            var values = httpGlobals.snapshot()
            for (name, value) in httpEnvironments.selectedValues {
                values[name] = value
            }
            return values
        }
    }

    /// Wires the language services back to the workspace: open documents, oversized-file
    /// notices, diagnostics, and re-analysis after index changes.
    private func configureIntelligenceCallbacks() {
        intelligenceServices.javaSupport.openJavaDocuments = { [weak self] in
            self?.diagnostics.openJavaDocuments() ?? []
        }
        intelligenceServices.swiftSupport.openSwiftDocuments = { [weak self] in
            self?.diagnostics.openSwiftDocuments() ?? []
        }
        intelligenceServices.swiftSupport.onToolFailure = { [weak self] message in
            self?.notifications.post("The built-in formatter was used", detail: message, category: .general)
        }
        intelligenceServices.swiftSupport.onOversizedFiles = { [weak self] urls in
            self?.noteOversizedSourceFiles(urls, language: "Swift")
        }
        intelligenceServices.typescriptSupport.onOversizedFiles = { [weak self] urls in
            self?.noteOversizedSourceFiles(urls, language: "TypeScript")
        }
        intelligenceServices.swiftSupport.onInspectionDiagnostics = { [weak self] url, diagnostics in
            self?.diagnostics.applySwiftInspectionDiagnostics(diagnostics, for: url)
        }
        intelligenceServices.javaSupport.onCompilerDiagnostics = { [weak self] url, diagnostics, analyzed in
            self?.diagnostics.applyCompilerDiagnostics(diagnostics, for: url, analyzed: analyzed)
        }
        intelligenceServices.javaSupport.onInspectionDiagnostics = { [weak self] url, diagnostics in
            self?.diagnostics.applyInspectionDiagnostics(diagnostics, for: url)
        }
        intelligenceServices.javaSupport.onCompilerConfigured = { [weak self] in
            self?.diagnostics.compilerDidReconfigure()
        }
        intelligenceServices.javaSupport.configureCodeVisionReadiness()
        intelligenceServices.javaSupport.onIndexSourcesPublished = { [weak self] in
            guard let self else {
                return
            }
            javaGutterIconsPreferenceChanged()
            for paneID in editorHosts.hostedPaneIDs {
                let controller = host(for: paneID).intelligenceController
                controller?.refreshInlayHints()
                controller?.refreshCodeVision()
            }
            // Inspection results are only current for the sources they were judged against.
            javaSupport.reanalyzeInspectionsAfterIndexChange(diagnostics.openJavaDocuments())
        }
        intelligenceServices.javaSupport.onInspectionConfigurationChanged = { [weak self] in
            guard let self else {
                return
            }
            javaSupport.reanalyzeInspections(diagnostics.openJavaDocuments())
        }
    }

    /// Each non-Gradle build system asks trust in its own words and reports its own
    /// diagnostics, so agreeing to one never agrees to another.
    private func configureBuildSystemTrust() {
        // Maven ignores `environment.requestTrust` too: that closure is worded for Gradle, and
        // reading a POM does not run Maven. Goals and downloads ask with Maven's own words.
        maven.trustPrompt = { [weak self] url in
            guard let self else {
                return false
            }
            let name = url.lastPathComponent
            return await self.promptProjectTrust(
                message: "Trust and run Maven for “\(name)”?",
                detail: "Maven plugins and goals can run arbitrary code. Trust this folder only if you trust its contents."
            )
        }
        maven.environment.syncFailed = { [weak self] in
            self?.showMavenOutput()
        }
        maven.environment.syncFinished = { [weak self] outcome in
            self?.notifyMavenSync(outcome)
        }
        maven.environment.tasksFinished = { [weak self] report in
            self?.runProviders.projectTasksDidFinish(report)
        }
        // npm ignores `environment.requestTrust`: that closure is worded for Gradle build scripts,
        // and agreeing to Gradle does not agree to npm.
        npm.trustPrompt = { [weak self] url in
            guard let self else {
                return false
            }
            let name = url.lastPathComponent
            return await self.promptProjectTrust(
                message: "Trust and run npm scripts for “\(name)”?",
                detail: "npm scripts can run arbitrary code. Trust this folder only if you trust its contents."
            )
        }
        npm.onActivity = { [weak self] in
            self?.bottomTabs.show(.npm)
        }
        configureSwiftPMAndXcodeTrust()
    }

    /// SwiftPM's and Xcode's own trust prompts and Problems sources.
    private func configureSwiftPMAndXcodeTrust() {
        configureSwiftPMTrust()
        configureXcodeTrust()
    }

    /// SwiftPM is the same: its own trust, its own words. Compiler problems go to Problems
    /// under their own source, so a Gradle build does not replace them or the reverse.
    private func configureSwiftPMTrust() {
        swiftPM.trustPrompt = { [weak self] url in
            guard let self else {
                return false
            }
            let name = url.lastPathComponent
            return await self.promptProjectTrust(
                message: "Trust and run SwiftPM for “\(name)”?",
                detail: "Package.swift and build plugins run code when SwiftPM evaluates or builds the package. "
                    + "Trust this folder only if you trust its contents."
            )
        }
        swiftPM.onActivity = { [weak self] in
            self?.bottomTabs.show(.swiftPM)
        }
        swiftPM.bufferText = { [weak self] url in self?.openBufferText(for: url) }
        swiftPM.onBuildDiagnostics = { [weak self] diagnostics in
            guard let self else {
                return
            }
            self.problems.setBuildDiagnostics(diagnostics, source: IDEProblemsStore.swiftPMBuildSource)
            if diagnostics.values.contains(where: { $0.contains { $0.severity == .error } }) {
                self.showProblems()
            }
        }
        swiftPM.onDependencyDiagnostics = { [weak self] diagnostics in
            guard let self else {
                return
            }
            self.problems.setBuildDiagnostics(diagnostics, source: IDEProblemsStore.swiftPMDependencySource)
            if !diagnostics.isEmpty { self.showProblems() }
        }
    }

    /// Xcode: its own trust (build phases run scripts) and its own Problems source.
    private func configureXcodeTrust() {
        xcode.trustPrompt = { [weak self] url in
            guard let self else {
                return false
            }
            let name = url.lastPathComponent
            return await self.promptProjectTrust(
                message: "Trust and run xcodebuild for “\(name)”?",
                detail: "Build phases and build tool plugins can run scripts when xcodebuild builds the project. "
                    + "Trust this folder only if you trust its contents."
            )
        }
        xcode.onActivity = { [weak self] in
            self?.bottomTabs.show(.xcode)
        }
        xcode.bufferText = { [weak self] url in self?.openBufferText(for: url) }
        xcode.onBuildDiagnostics = { [weak self] diagnostics in
            guard let self else {
                return
            }
            self.problems.setBuildDiagnostics(diagnostics, source: IDEProblemsStore.xcodeBuildSource)
            if diagnostics.values.contains(where: { $0.contains { $0.severity == .error } }) {
                self.showProblems()
            }
        }
    }

    /// Starts the project systems with the workspace's trust prompts and sync hooks.
    private func configureProjectEnvironment() {
        projectSystems.start(environment: IDEProjectEnvironment(
            requestTrust: { [weak self] url in
                guard let self else {
                    return false
                }
                return await self.promptGradleTrust(for: url)
            },
            syncFailed: { [weak self] in
                self?.showGradleOutput()
            },
            syncFinished: { [weak self] outcome in
                self?.notifyGradleSync(outcome)
            },
            tasksFinished: { [weak self] report in
                self?.runProviders.projectTasksDidFinish(report)
            },
            prepareToRun: { [weak self] in
                await self?.saveAllBeforeRun()
            }
        ))
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func bootstrap() {
        IDELaunchSignposts.event("bootstrap")
        configureCoreServices()
        configureProjectEnvironment()
        runs.beforeLaunch = { [weak self] in
            await self?.saveAllBeforeRun()
        }
        autosave.canSaveNow = { [weak self] in self?.canAutosaveNow ?? false }
        autosave.save = { [weak self] in await self?.autosaveAll(reason: .autosaveIdle) }
        autosave.settings = { [weak self] in
            guard let preferences = self?.preferences else {
                return .init(isEnabled: false)
            }
            return .init(isEnabled: preferences.saveWhenIdle, idleDelay: .seconds(preferences.idleSaveSeconds))
        }
        configureBuildSystemTrust()
        configureLanguageServerHost()
        IDEUserFiles.report(IDEUserFiles.takeProblems(), to: notifications)
        gitStatus.onActionReport = { [weak self] message, isFailure in
            self?.notifications.post(
                isFailure ? "Git action failed" : "Git",
                detail: message,
                category: .git,
                severity: isFailure ? .error : .success,
                action: .showSourceControl
            )
        }
        externalLibraries.jdkProvider = { [weak self] in
            guard let self, self.javaSupport.isJavaBuildActive else {
                return nil
            }
            return self.javaSupport.jdk.current?.installation
        }
        gradle.onModelChanged = { [weak self] _ in
            guard let self else {
                return
            }
            let model = self.javaSupport.projectModel
            self.fileIndexer.setGradleModel(model)
            self.refreshExternalLibraries()
            if model != nil { self.diagrams.reload(classes: false) }
        }
        maven.onModelChanged = { [weak self] _ in
            guard let self else {
                return
            }
            let model = self.javaSupport.projectModel
            self.fileIndexer.setGradleModel(model)
            self.refreshExternalLibraries()
            if model != nil { self.diagrams.reload(classes: false) }
        }
        configureIntelligenceCallbacks()
        restoreSession()
        wireAdapter()
        rebuildLayoutHosts()
        activatePane(workbench.activePaneID)
        refreshPresentation()
        openEmptyFileIfNeeded()
        showsWelcome = !hasOpenDocuments
        showsFirstRunGuide = !Self.suppressesFirstRunGuide && !preferences.hasCompletedFirstRunGuide

        // True for the first window of the process whether or not it was launched with `--open`.
        var openedLaunchTargets = false
        if IDEWindowRegistry.shared.consumeLaunchArguments() {
            openedLaunchTargets = CommandLine.arguments.contains("--open") || CommandLine.arguments.contains("--open-folder")
            openLaunchArgumentTargets()
        }
        // A window told what to open shows it; one with a saved mode keeps it. Any other has nothing to
        // take its mode from, so it opens as the user chose to open new windows.
        if !openedLaunchTargets, !restoredSavedWindowMode {
            mode.applyStartupModeIfNeeded()
        }

        navigationBuffers.workspace = self
        let languages = self.languages
        let environment = languageEnvironment()
        // Tracked so a window that closes before it finishes does not connect services after its
        // teardown (F12); each step checks for that, since the steps are awaits.
        bootstrapConnectTask = Task { [weak self] in
            await languages.start(environment: environment)
            guard let self, !Task.isCancelled, !self.isTornDown else {
                return
            }
            await self.workspaceBridge.syncWorkbench(self.workbench)
            guard !Task.isCancelled, !self.isTornDown else {
                return
            }
            await self.workspaceBridge.workspace.connect(to: adapter)
            guard !Task.isCancelled, !self.isTornDown else {
                return
            }
            await self.intelligenceServices.indexingService.connect(to: self.workspaceBridge.workspace)
            guard !Task.isCancelled, !self.isTornDown else {
                return
            }
            await self.intelligenceServices.javaSupport.connect(to: self.workspaceBridge.workspace)
        }

        IDEWindowRegistry.shared.register(self, restoredFromJob: restoredFromSessionJob)
    }

    /// `--open <file>` and `--open-folder <dir>`; only the first window of the process calls this.
    private func openLaunchArgumentTargets() {
        if let index = CommandLine.arguments.firstIndex(of: "--open"),
           index + 1 < CommandLine.arguments.count {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            Task { await openDocument(from: url) }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--open-folder"),
           index + 1 < CommandLine.arguments.count {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            applyProjectRoot(url)
        }
    }

    /// The window is going away: stop being a target for menu commands and external opens, then
    /// stop everything it started.
    func windowWillClose() {
        if agentContext.keepsRunningOnWindowClose, !IDEWindowRegistry.shared.isTerminating {
            IDEAIProjectThreads.shared.detach(self)
        }
        IDEWindowRegistry.shared.unregister(self)
        teardown()
    }

    /// The window is closing: stop everything this workspace started, so a closed project leaves no
    /// file watcher, git or index work, Gradle run, debug session, `javac` configuration or held
    /// folder access behind, and nothing keeps the workspace alive. The layout was saved before the
    /// window closed (`IDEWindowCloseGuard`); this does not save. Safe to call twice.
    func teardown() {
        guard !isTornDown else {
            return
        }
        isTornDown = true
        recoveryJournal.stop()
        dependencyAudit.cancel()
        // The services drop what they took from the environment (open-buffer lookups, consent).
        Task { [languages] in await languages.stop() }
        breakpointPopover.dismiss()
        debugger.teardown()
        aiMode.teardown()
        stopProjectActivity()
        terminal.terminateAll()
        runs.stopAll()
        projectWatcher.onBatch = []
        projectWatcher.stop()
        github.deactivate()
        github.updateRepository(nil, upstream: nil)
        gitStatus.setRoot(nil)
        fileIndexer.setRoot(nil)
        ExcludedSourceFolders.shared.set([], owner: excludedOwner)
        stopProjectServices()
        window = nil
    }

    /// Stops the project-facing services: runs, previews, language services, sessions and panes.
    private func stopProjectServices() {
        runProviders.stopAll()
        diagnostics.stop()
        swiftUIPreview.stop()
        projectSystems.stop()
        intelligenceServices.javaSupport.teardown()
        languageServerHost.stop()
        overlays.cancelAll()
        // The loops that follow the shared workspace end with the window, not with the process.
        bootstrapConnectTask?.cancel()
        bootstrapConnectTask = nil
        Task { [workspace = workspaceBridge.workspace, indexing = intelligenceServices.indexingService] in
            await workspace.disconnect()
            await indexing.disconnect()
        }
        blame.cancelAll()
        changeMarkers.cancelAll()
        if !presentsBackgroundAgent, agentContext.backgroundRoot == nil { agentContext.close() }
        aiChat.teardown()
        databaseSupport.closeAll()
        diffs.closeAllDiffSessions()
        diagrams.closeAll()
        profiler.sessions.closeAll()
        closeAllHeapDumpSessions()
        closeAllHexSessions()
        notifications.dismissToast()
        projectAccess.end()
    }

    /// Stops what the current project has running: both debug sessions and any Gradle task. Used when
    /// the project goes away, whether the window closes, the folder closes or another replaces it.
    /// The DAP session needs the explicit stop: nothing else on the close path retires it, and its
    /// adapter process and event pumps would otherwise outlive the window.
    func stopProjectActivity() {
        debugger.stopForProjectClose()
        for system in projectSystems.systems { system.cancelTasks() }
    }

    func configureAnnotations(on controller: EditorIntelligenceController, for document: WorkbenchDocument?) {
        let language = document?.intelligenceLanguageIdentifier
        let supported = languages.services(for: language).contains { service in
            service.providers.inlayHints != nil && !service.unavailableFeatures.contains(.inlayHints)
        }
        let visible = preferences.inlayHintsOverride(for: project.rootURL) ?? preferences.inlayHintsEnabled
        controller.inlayHintsEnabled = visible && supported
            && (language == "java" ? preferences.areInlayHintsEnabled : preferences.showsServerInlayHints(language: language))
        let configuration = IDEJDKConfigurationCodeVision.supports(document?.url, in: javaSupport.jdk.projectRoot)
        // Lenses from a language server, for any language but Java (whose own labels are native).
        let lensesSupported = languages.services(for: language).contains { service in
            service.providers.codeVision != nil && !service.unavailableFeatures.contains(.codeVision)
        }
        controller.codeVisionEnabled = visible && (
            configuration
                ? preferences.jdkConfigurationHintsEnabled
                : language == "java" ? preferences.areCodeVisionLensesEnabled : lensesSupported && preferences.lspCodeLensEnabled
        )
    }

    /// What every language service reads from this window: the buffers the user has open, the editor's
    /// indentation, and the user's agreements. The closures hold the workspace weakly.
    private func languageEnvironment() -> LanguageEnvironment {
        LanguageEnvironment(
            openBufferText: { [navigationBuffers] url in
                await MainActor.run { navigationBuffers.workspace?.openBufferText(for: url) }
            },
            indentUnit: { await IDEPreferences.currentIndentUnit() },
            formattingStyle: { url in await IDEPreferences.currentFormattingStyle(for: url) },
            hasConsent: { [navigationBuffers] topic in
                await MainActor.run { navigationBuffers.workspace?.hasConsent(to: topic) ?? false }
            },
            requestConsent: { [navigationBuffers] topic in
                await navigationBuffers.workspace?.requestConsent(to: topic) ?? false
            }
        )
    }
}
