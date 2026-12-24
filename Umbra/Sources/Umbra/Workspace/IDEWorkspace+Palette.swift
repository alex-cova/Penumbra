import EditorIntelligence
import Foundation
import Penumbra

/// The window's side of `IDEPaletteController`: what goes into the palette (providers, actions and
/// commands read every feature of the window, so they stay glue here) and what the controller asks of it.
extension IDEWorkspace: IDEPaletteHost {
    var activeDocumentIsBinary: Bool {
        workbench.activePane.selectedDocument?.contentKind == .binary
    }

    func notifyNoToolWindows() {
        notifications.post("No tool windows available", detail: "Open a file or folder first.", category: .general, severity: .info)
    }

    func showStructureSidebar() {
        sidebar.showAndFocusSidebarTab(.structure)
    }

    /// Symbol providers (classes, packages, members, tool windows, file structure)
    /// and opening documents and symbols from the palette.
    func configurePaletteSymbolProviders(_ palette: CommandPaletteController) {
        palette.classesProvider = IDEJavaClassesPaletteProvider(
            javaIndex: intelligenceServices.javaSupport.javaIndex,
            fileIndex: { [weak self] in self?.fileIndexer.index },
            onOpen: { [weak self] url, nameRange, inSplit in
                self?.openClassDeclaration(in: url, utf8NameRange: nameRange, inRightSplit: inSplit)
            }
        )
        palette.packagesProvider = IDEJavaPackagesPaletteProvider(
            packages: { [weak self] in self?.fileIndexer.packageIndex ?? IDEJavaPackageIndex.empty },
            onReveal: { [weak self] url in self?.revealPackage(url) }
        )
        palette.symbolIndex = intelligenceServices.symbolIndex
        let membersSource = IDEJavaMembersPaletteSource(
            javaIndex: intelligenceServices.javaSupport.javaIndex,
            fileIndex: { [weak self] in self?.fileIndexer.index },
            onOpen: { [weak self] member, inSplit in self?.openJavaMember(member, inRightSplit: inSplit) }
        )
        palette.symbolsAdditionalItems = { [weak self] query, limit in
            let members = await membersSource.items(matching: query, limit: limit)
            guard let workspace = self else {
                return members
            }
            let sources = await MainActor.run {
                IDELanguageModules.all.flatMap { $0.symbolPaletteSources(for: workspace) }
            }
            var items = members
            for source in sources {
                items.append(contentsOf: await source.items(matching: query, limit: limit))
            }
            items.append(contentsOf: await MainActor.run { workspace.gitPaletteItems(matching: query, limit: limit) })
            return items
        }
        palette.symbolsExcludedDocuments = { [weak self] in await MainActor.run { self?.openJavaDocumentIDs() ?? [] } }
        palette.toolWindowEntriesProvider = { [weak self] in self?.toolWindowEntries() ?? [] }
        palette.fileStructureEntriesProvider = { [weak self] in await self?.structure.fileStructureEntries() }
        palette.activeDocumentIDProvider = { [weak self] in self?.workbench.activePane.selectedDocument?.documentID }
        configurePaletteDocumentActions(palette)
    }

    /// The workspace root and opening documents and symbols from the palette.
    func configurePaletteDocumentActions(_ palette: CommandPaletteController) {
        palette.workspaceRoot = project.rootURL
        palette.onOpenFile = { [weak self] url in
            guard let self else {
                return
            }
            Task { await self.openDocument(from: url) }
        }
        palette.onSelectSymbol = { [weak self] symbol in
            guard let self else {
                return
            }
            let location = Location(
                documentID: symbol.documentID,
                range: symbol.range,
                displayName: symbol.name
            )
            _ = IDEIntelligenceServices.openLocation(location, adapter: self.adapter)
        }
    }

    /// Project search and the open actions: results, splits, line targets.
    func configurePaletteOpenActions(_ palette: CommandPaletteController) {
        palette.projectSearchEngine = ProjectSearchEngine()
        // ⌘⇧F keeps Umbra's own Find in Files panel; the palette's Text tab stays a tab.
        palette.handlesFindInFilesAction = false
        palette.onOpenProjectSearchResult = { [weak self] result in
            self?.openFindInFilesHit(result)
        }
        palette.onOpenFileInSplit = { [weak self] url in
            guard let self else {
                return
            }
            Task { await self.openDocument(from: url, inRightSplit: true) }
        }
        palette.onOpenFileAtLine = { [weak self] url, target in
            guard let self else {
                return
            }
            Task {
                let range = await Task.detached {
                    Self.utf16Range(ofLine: target.line, column: target.column ?? 1, in: url)
                }.value
                await self.openDocument(from: url, selecting: range)
            }
        }
    }

    /// Recent locations (caret and edited) and the navigation destinations (tool
    /// windows, Recent Locations, Go to File).
    func configurePaletteNavigation(_ palette: CommandPaletteController) {
        palette.recentLocationsProvider = { [weak self] in
            self?.recents.backLocationEntries() ?? []
        }
        palette.recentEditedLocationsProvider = { [weak self] in
            self?.recents.editLocationEntries() ?? []
        }
        palette.onRemoveRecentLocation = { [weak self] entry in
            self?.workbench.navigationHistory.forget(url: entry.url, line: entry.line - 1)
        }
        palette.navigationDestinationsProvider = { [weak self] in
            guard let self else {
                return []
            }
            var destinations = self.toolWindows.map { window in
                let id = window.id
                return RecentFilesDestination(
                    id: id,
                    title: window.title,
                    shortcut: window.shortcut,
                    icon: PaletteIcon(systemName: window.systemImage, tint: window.tint),
                    action: { [weak self] in self?.setToolWindow(id, open: true) },
                    close: { [weak self] in self?.setToolWindow(id, open: false) }
                )
            }
            destinations.append(
                RecentFilesDestination(
                    id: "recentLocations",
                    title: "Recent Locations",
                    shortcut: self.preferences.keymap.stroke(for: .recentLocations)?.displayString,
                    icon: PaletteIcon(systemName: "clock.arrow.circlepath", tint: .secondary)
                ) { [weak self] in self?.palette.showRecentLocations() }
            )
            destinations.append(
                RecentFilesDestination(
                    id: "goToFile",
                    title: "Go to File",
                    shortcut: "⌘P",
                    icon: PaletteIcon(systemName: "doc.text.magnifyingglass", tint: .accent)
                ) { [weak self] in self?.palette.showQuickOpen() }
            )
            return destinations
        }
    }

    /// Recent files (open + closed, with edited markers) and the active document.
    func configurePaletteRecentFiles(_ palette: CommandPaletteController) {
        palette.recentFileEntriesProvider = { [weak self] in
            guard let self else {
                return []
            }
            let edited = Set(self.recents.editedFiles)
            let openDocs = self.workbench.recentDocuments(limit: 30)
            let openURLs = openDocs.compactMap(\.url)
            let ordered = IDERecentsController.paletteFiles(open: openURLs, closed: self.recents.files, root: self.project.rootURL)
            let docsByURL = Dictionary(
                openDocs.compactMap { document in document.url.map { ($0, document) } }
            ) { first, _ in first }
            return ordered.map { url in
                PaletteFileEntry(
                    url: url,
                    displayName: url.lastPathComponent,
                    isEdited: (docsByURL[url]?.isDirty ?? false) || edited.contains(url),
                    status: self.paletteStatus(for: url)
                )
            }
        }
        palette.activeDocumentURLProvider = { [weak self] in
            self?.workbench.activePane.selectedDocument?.url
        }
        palette.onRemoveRecentFile = { [weak self] url in
            self?.recents.forgetFile(url)
        }
        palette.fileIndex = fileIndexer.index
        fileIndexer.onIndexChanged = { [weak palette] index in
            palette?.fileIndex = index
        }
        palette.fileBoostsProvider = { [weak self] in
            guard let self else {
                return []
            }
            var seen = Set<URL>()
            let open = self.workbench.recentDocuments(limit: 30).compactMap(\.url)
            return (open + self.recents.files).filter { seen.insert($0).inserted }
        }
    }

    /// Palette commands for Go to Package and the File group.
    func paletteGoFileCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "go.package", title: "Go to Package…", group: "Go") { [weak self] in self?.palette.showGoToPackage() },
            EditorCommand(id: "file.newProject", title: "New Project…", group: "File") { [weak self] in self?.showNewProject() },
            EditorCommand(id: "file.saveAll", title: "Save All", group: "File") { [weak self] in Task { await self?.saveAllDocuments() } },
            EditorCommand(id: "file.reloadFromDisk", title: "Reload from Disk", group: "File") { [weak self] in self?.reloadActiveFromDisk() },
            EditorCommand(id: "file.reloadAllFromDisk", title: "Reload All from Disk", group: "File") { [weak self] in
                Task { await self?.reloadAllFromDisk() }
            }
        ]
    }

    /// Palette commands for editor splits, sidebars, and AI mode.
    func paletteViewToggleCommands() -> [EditorCommand] {
        let commands: [EditorCommand] = [
            EditorCommand(id: "app.splitRight", title: "Split Editor Right", group: "View") { [weak self] in self?.tabs.splitRight() },
            EditorCommand(id: "app.splitDown", title: "Split Editor Down", group: "View") { [weak self] in self?.tabs.splitDown() },
            EditorCommand(id: "app.toggleSidebar", title: "Toggle Sidebar", group: "View") { [weak self] in self?.sidebar.toggleSidebar() },
            EditorCommand(id: "app.toggleStructure", title: "Toggle Structure", group: "View",
                          shortcutDisplay: "⌘7") { [weak self] in self?.toggleStructureSidebar() },
            EditorCommand(id: "app.toggleGradleSidebar", title: "Toggle Gradle Sidebar", group: "View") { [weak self] in
                self?.sidebar.toggleProjectSidebar()
            },
            EditorCommand(id: "app.toggleAgent", title: "Toggle Agent", group: "View") { [weak self] in self?.agentEntry.togglePanel() },
            EditorCommand(id: "app.toggleAIMode", title: "Toggle AI Mode", group: "View") { [weak self] in self?.mode.toggleAIMode() },
            EditorCommand(id: "app.toggleTerminalMode", title: "Toggle Terminal Mode", group: "View") { [weak self] in self?.mode.toggleTerminalMode() },
            EditorCommand(id: "app.aiChat", title: "AI Mode: Chat", group: "View") { [weak self] in self?.mode.showAIMode(tab: .chat) },
            EditorCommand(id: "app.aiCode", title: "AI Mode: Code", group: "View") { [weak self] in self?.mode.showAIMode(tab: .code) },
            EditorCommand(id: "app.toggleAIInspector", title: "AI Mode: Toggle Changes, Plan and Browser Panel", group: "View") { [weak self] in
                self?.mode.toggleAIInspector()
            },
            EditorCommand(id: "app.aiChanges", title: "AI Mode: Show Changes", group: "View") { [weak self] in
                self?.mode.toggleAIInspector(tab: .changes)
            },
            EditorCommand(id: "app.aiPlan", title: "AI Mode: Show Plan", group: "View") { [weak self] in self?.mode.toggleAIInspector(tab: .plan) },
            EditorCommand(id: "app.aiBrowser", title: "AI Mode: Show Browser", group: "View") { [weak self] in
                self?.mode.toggleAIInspector(tab: .browser)
            },
            EditorCommand(id: "app.aiBrowserSelect", title: "AI Mode: Select an Element in the Browser", group: "View") { [weak self] in
                self?.aiMode.startBrowserSelecting()
            }
        ]
        // Offered only while the preview setting is on and the window has a repository.
        guard gitWorkspace.isAvailable else { return commands }
        return commands + [
            EditorCommand(id: "git.toggleWorkspace", title: "Toggle Git Workspace", group: "Git") { [weak self] in self?.gitWorkspace.toggle() }
        ]
    }

    /// Palette commands for structural search and local history.
    func paletteFindHistoryCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "structural.search", title: "Search Structurally…", group: "Find") { [weak self] in self?.showStructuralSearch() },
            EditorCommand(id: "structural.replace", title: "Replace Structurally…", group: "Find") { [weak self] in
                self?.showStructuralSearch(replace: true)
            },
            EditorCommand(id: "history.show", title: "Show Local History", group: "Local History") { [weak self] in self?.showLocalHistory() },
            EditorCommand(id: "history.recent", title: "Recent Changes", group: "Local History") { [weak self] in
                self?.showLocalHistory(project: true)
            },
            EditorCommand(id: "history.label", title: "Put Label on This Version…", group: "Local History") { [weak self] in
                self?.putLocalHistoryLabel()
            }
        ]
    }

    /// Palette commands for the agent: chats and slash commands.
    func paletteAgentCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "agent.askAboutSelection", title: "Ask Agent About Selection", group: "Agent") { [weak self] in
                self?.agentEntry.askAboutActiveSelection()
            },
            EditorCommand(id: "agent.runMarkdownFile", title: "Run Markdown with Agent", group: "Agent",
                          shortcutDisplay: "⌃⌘↩") { [weak self] in self?.agentEntry.runActiveMarkdown() },
            EditorCommand(id: "agent.newConversation", title: "New Agent Chat", group: "Agent",
                          shortcutDisplay: "⌥⌘T") { [weak self] in self?.agentEntry.newChat() },
            EditorCommand(id: "agent.nextChat", title: "Next Agent Chat", group: "Agent",
                          shortcutDisplay: "⌥⌘]") { [weak self] in self?.agentEntry.selectChat(1) },
            EditorCommand(id: "agent.previousChat", title: "Previous Agent Chat", group: "Agent",
                          shortcutDisplay: "⌥⌘[") { [weak self] in self?.agentEntry.selectChat(-1) },
            EditorCommand(id: "agent.clear", title: "Agent: Clear", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.clear) },
            EditorCommand(id: "agent.resume", title: "Agent: Resume", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.resume) },
            EditorCommand(id: "agent.rewind", title: "Agent: Rewind", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.rewind) },
            EditorCommand(id: "agent.fork", title: "Agent: Fork", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.fork) },
            EditorCommand(id: "agent.compact", title: "Agent: Compact", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.compact) },
            EditorCommand(id: "agent.plan", title: "Agent: Plan", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.plan) },
            EditorCommand(id: "agent.mode", title: "Agent: Mode", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.mode) },
            EditorCommand(id: "agent.permissions", title: "Agent: Permissions", group: "Agent") { [weak self] in
                self?.agentEntry.runCommand(.permissions)
            },
            EditorCommand(id: "agent.model", title: "Agent: Model", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.model) },
            EditorCommand(id: "agent.export", title: "Agent: Export", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.export) },
            EditorCommand(id: "agent.init", title: "Agent: Init", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.initialize) },
            EditorCommand(id: "agent.cost", title: "Agent: Cost", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.cost) },
            EditorCommand(id: "agent.rename", title: "Agent: Rename", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.rename) },
            EditorCommand(id: "agent.help", title: "Agent: Help", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.help) },
            EditorCommand(id: "agent.history", title: "Agent: History", group: "Agent") { [weak self] in self?.agentEntry.runCommand(.history) }
        ]
    }

    /// Palette commands for the Explorer-adjacent View toggles (reveal, inlay hints,
    /// minimap, wrapping, focus and distraction modes, notifications, terminal).
    func paletteViewTerminalCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.revealActiveFile", title: "Reveal Active File in Explorer", group: "View") { [weak self] in
                self?.revealActiveFileInExplorer()
            },
            EditorCommand(id: "app.toggleInlayHints", title: "Toggle Inlay Hints", group: "View") { [weak self] in self?.toggleInlayHints() },
            EditorCommand(id: "app.configureInlayHints", title: "Configure Inlay Hints…", group: "View") { [weak self] in
                self?.showInlayHintSettings()
            },
            EditorCommand(id: "app.toggleMinimap", title: "Toggle Minimap", group: "View") { [weak self] in self?.toggleMinimap() },
            EditorCommand(id: "app.toggleLineNumbers", title: "Toggle Line Numbers", group: "View") { [weak self] in self?.toggleLineNumbers() },
            EditorCommand(id: "app.toggleFolding", title: "Toggle Code Folding", group: "View") { [weak self] in self?.toggleFolding() },
            EditorCommand(id: "app.toggleWrap", title: "Toggle Word Wrap", group: "View") { [weak self] in self?.toggleWordWrap() },
            EditorCommand(id: "app.toggleTypewriter", title: "Toggle Typewriter Scrolling", group: "View") { [weak self] in
                self?.toggleTypewriterScrolling()
            },
            EditorCommand(id: "app.toggleDistractionFree", title: "Toggle Distraction Free", group: "View") { [weak self] in
                self?.toggleDistractionFreeMode()
            },
            EditorCommand(id: "app.toggleFocusMode", title: "Toggle Focus Mode", group: "View") { [weak self] in self?.toggleFocusMode() },
            EditorCommand(id: "app.toggleFocusModeToolbarFade", title: "Toggle Focus Mode Toolbar Fade", group: "View") { [weak self] in
                self?.toggleFocusModeToolbarFade()
            },
            EditorCommand(id: "app.showNotifications", title: "Show Notifications", group: "View") { [weak self] in self?.showNotifications() },
            EditorCommand(id: "app.toggleTerminal", title: "Toggle Terminal", group: "View") { [weak self] in self?.terminal.toggleTerminal() },
            EditorCommand(id: "app.showDocker", title: "Show Docker", group: "View") { [weak self] in self?.bottomTabs.show(.docker) },
            EditorCommand(id: "app.toggleProblems", title: "Toggle Problems", group: "View") { [weak self] in self?.toggleProblems() },
            EditorCommand(id: "app.toggleSourceControl", title: "Toggle Source Control", group: "View") { [weak self] in
                self?.toggleSourceControl()
            }
        ]
    }

    /// Palette commands for terminal tabs, splits, layouts, and zoom.
    func paletteTerminalCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.newTerminalTab", title: "New Terminal Tab", group: "View") { [weak self] in self?.terminal.addTerminalTab() },
            EditorCommand(id: "app.closeTerminalTab", title: "Close Terminal Tab", group: "View") { [weak self] in
                              guard let self, let id = self.bottomPanel.selectedTabID else {
                                  return
                              }
                              self.terminal.closeTerminalTab(id)
                          },
            EditorCommand(id: "app.nextTerminalTab", title: "Next Terminal Tab", group: "View") { [weak self] in self?.terminal.selectNextTerminalTab() },
            EditorCommand(id: "app.previousTerminalTab", title: "Previous Terminal Tab", group: "View") { [weak self] in
                self?.terminal.selectPreviousTerminalTab()
            },
            EditorCommand(id: "app.splitTerminalRight", title: "Split Terminal Right", group: "View") { [weak self] in
                self?.terminal.splitTerminal(.trailing)
            },
            EditorCommand(id: "app.splitTerminalDown", title: "Split Terminal Down", group: "View") { [weak self] in self?.terminal.splitTerminal(.bottom) },
            EditorCommand(id: "app.zoomTerminalPane", title: "Zoom Terminal Pane", group: "View") { [weak self] in self?.terminal.toggleTerminalPaneZoom() }
        ] + IDETerminalTiling.Preset.allCases.map { preset in
            EditorCommand(id: "app.terminalLayout.\(preset)", title: "Terminal Layout: \(preset.title)", group: "View") { [weak self] in
                self?.terminal.applyTerminalLayout(preset)
            }
        }
    }

    /// Palette commands: Replace in Files, GitHub, pull/push, history for file, and the Run/Evaluate entry points.
    func paletteGitHubRunCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.replaceInFiles", title: "Replace in Files…", group: "Edit") { [weak self] in self?.showReplaceInFiles() },
            EditorCommand(id: "app.github.settings", title: "GitHub: Manage Accounts…", group: "Git") { [weak self] in self?.showGitHubSettings() },
            EditorCommand(id: "app.github.clone", title: "GitHub: Browse and Clone…", group: "Git") { [weak self] in self?.browseGitHub() },
            EditorCommand(id: "app.github.publish", title: "GitHub: Publish Repository…", group: "Git") { [weak self] in self?.publishToGitHub() },
            EditorCommand(id: "app.github.repository", title: "GitHub: Show Repository", group: "Git") { [weak self] in
                              guard let self, self.isSidebarTabAvailable(.github) else {
                                  return
                              }
                              self.sidebar.showAndFocusSidebarTab(.github)
                          },
            EditorCommand(id: "app.git.pull", title: "Git: Update Project (Pull)", group: "Git") { [weak self] in self?.pullProject() },
            EditorCommand(id: "app.git.push", title: "Git: Push", group: "Git") { [weak self] in self?.pushProject() },
            EditorCommand(id: "app.git.fileHistory", title: "Git: Show History for File", group: "Git") { [weak self] in self?.showFileHistory() },
            EditorCommand(id: "app.run.inContext", title: "Run: Run in Context", group: "Run") { [weak self] in self?.run.runInContext(debug: false) },
            EditorCommand(id: "app.run.debugInContext", title: "Run: Debug in Context", group: "Run") { [weak self] in
                self?.run.runInContext(debug: true)
            },
            EditorCommand(id: "app.debug.evaluate", title: "Run: Evaluate Expression…", group: "Run") { [weak self] in
                self?.debugger.showEvaluateExpression()
            },
            EditorCommand(id: "app.debug.quickEvaluate", title: "Run: Quick Evaluate Expression", group: "Run") { [weak self] in
                self?.debugger.quickEvaluate()
            }
        ]
    }

    /// Palette commands: Blame, declaration history, staging, commits, and change/conflict navigation.
    func paletteGitChangeCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.git.blame", title: "Git: Annotate with Git Blame (Toggle)", group: "Git") { [weak self] in
                self?.toggleGitBlame()
            },
            EditorCommand(id: "app.git.historyMethod", title: "Git: Show History for Method", group: "Git") { [weak self] in
                self?.showDeclarationHistory(.method)
            },
            EditorCommand(id: "app.git.historyClass", title: "Git: Show History for Class", group: "Git") { [weak self] in
                self?.showDeclarationHistory(.type)
            },
            EditorCommand(id: "app.git.revert", title: "Git: Discard Changes in File…", group: "Git") { [weak self] in self?.revertActiveFile() },
            EditorCommand(id: "app.git.stage", title: "Git: Stage", group: "Git") { [weak self] in self?.stageSelectedChanges() },
            EditorCommand(id: "app.git.unstage", title: "Git: Unstage", group: "Git") { [weak self] in self?.unstageSelectedChanges() },
            EditorCommand(id: "app.git.openDiff", title: "Git: Show Diff", group: "Git") { [weak self] in self?.showSelectedChangeDiff() },
            EditorCommand(id: "app.git.focusCommit", title: "Git: Focus Commit Message", group: "Git") { [weak self] in self?.focusCommitMessage() },
            EditorCommand(id: "app.git.commit", title: "Git: Commit Staged", group: "Git") { [weak self] in self?.commitStagedChanges() },
            EditorCommand(id: "app.git.nextChange", title: "Git: Next Change", group: "Git") { [weak self] in
                self?.performEditorAction(.nextChange)
            },
            EditorCommand(id: "app.git.previousChange", title: "Git: Previous Change", group: "Git") { [weak self] in
                self?.performEditorAction(.previousChange)
            },
            EditorCommand(id: "app.git.nextConflict", title: "Git: Next Conflict", group: "Git") { [weak self] in self?.openNextConflict() }
        ]
    }

    /// Palette commands: Tabs, splits, zoom, terminal clear, and the debugger stepping commands.
    func paletteViewDebugCommands() -> [EditorCommand] {
        [
            EditorCommand(id: "app.view.nextTab", title: "View: Next Tab", group: "View") { [weak self] in self?.tabs.selectAdjacentTab(forward: true) },
            EditorCommand(id: "app.view.previousTab", title: "View: Previous Tab", group: "View") { [weak self] in
                self?.tabs.selectAdjacentTab(forward: false)
            },
            EditorCommand(id: "app.view.nextSplit", title: "View: Next Editor Group", group: "View") { [weak self] in
                self?.tabs.focusAdjacentPane(forward: true)
            },
            EditorCommand(id: "app.view.previousSplit", title: "View: Previous Editor Group", group: "View") { [weak self] in
                self?.tabs.focusAdjacentPane(forward: false)
            },
            EditorCommand(id: "app.view.hideAllToolWindows", title: "View: Hide All Tool Windows", group: "View") { [weak self] in
                self?.sidebar.toggleAllToolWindows()
            },
            EditorCommand(id: "app.view.zoomIn", title: "View: Zoom In", group: "View") { [weak self] in self?.zoomIn() },
            EditorCommand(id: "app.view.zoomOut", title: "View: Zoom Out", group: "View") { [weak self] in self?.zoomOut() },
            EditorCommand(id: "app.view.resetZoom", title: "View: Actual Size", group: "View") { [weak self] in self?.resetZoom() },
            EditorCommand(id: "app.terminal.clear", title: "Terminal: Clear", group: "View") { [weak self] in self?.terminal.clearTerminal() },
            EditorCommand(id: "app.debug.resume", title: "Debug: Resume", group: "Run") { [weak self] in self?.debugger.resume() },
            EditorCommand(id: "app.debug.pause", title: "Debug: Pause", group: "Run") { [weak self] in self?.debugger.pause() },
            EditorCommand(id: "app.debug.stepOver", title: "Debug: Step Over", group: "Run") { [weak self] in self?.debugger.stepOver() },
            EditorCommand(id: "app.debug.stepInto", title: "Debug: Step Into", group: "Run") { [weak self] in self?.debugger.stepInto() },
            EditorCommand(id: "app.debug.stepOut", title: "Debug: Step Out", group: "Run") { [weak self] in self?.debugger.stepOut() },
            EditorCommand(id: "app.debug.stop", title: "Debug: Stop", group: "Run") { [weak self] in self?.debugger.stop() }
        ]
    }

    func configurePalette(_ palette: CommandPaletteController) {
        configurePaletteRecentFiles(palette)
        configurePaletteNavigation(palette)
        configurePaletteOpenActions(palette)
        configurePaletteSymbolProviders(palette)
        palette.commandRegistry.register(textToolsPaletteCommands())
        palette.commandRegistry.register(
            paletteGoFileCommands() + paletteViewToggleCommands() + paletteFindHistoryCommands()
                + paletteAgentCommands() + paletteViewTerminalCommands() + paletteTerminalCommands()
        )
        // Language modules add their own (Java, HTTP) where Java's used to be.
        palette.commandRegistry.register(languageModuleCommands())
        palette.commandRegistry.register(
            paletteGitHubRunCommands() + paletteGitChangeCommands() + paletteViewDebugCommands()
        )
        palette.commandRegistry.register(paletteMenuCommands())
        syncHexPaletteCommands()
    }

    func paletteStatus(for url: URL) -> PaletteFileStatus? {
        switch gitStatus.status(for: url, isDirectory: false) {
        case .modified:
            .modified
        case .added:
            .added
        case .untracked:
            .untracked
        case .conflicted:
            .conflicted
        case .ignored:
            .ignored
        case nil:
            nil
        }
    }
}
