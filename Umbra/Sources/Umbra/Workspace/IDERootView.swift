import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// How many times SwiftUI has evaluated the `body` of the views that call ``note(_:)``. A root
/// re-evaluation re-reads every property the body touches and re-diffs the whole window, so what makes
/// it happen (F21) is worth being able to count in a test, without Instruments. One dictionary
/// increment per evaluation, on the main actor, in the views that matter most.
@MainActor
enum IDEBodyDiagnostics {
    private(set) static var counts: [String: Int] = [:]

    static func note(_ view: String) {
        counts[view, default: 0] &+= 1
    }

    static func count(_ view: String) -> Int { counts[view] ?? 0 }
}

public struct IDERootView: View {
    @State private var agentPanelWidth: Double
    @State private var aiInspectorWidth: Double
    @State private var aiChatSplitWidth: Double
    @State private var swiftUIPreviewWidth: Double = 380
    @Environment(IDEWorkspace.self) private var workspace
    @State private var sidebarWidth: Double
    @State private var projectSidebarWidth: Double
    @State private var didRecordPanelSizes = false
    @State private var didBootstrap = false
    /// The row holding the panels and the editor, which the side panels are fitted to.
    @State private var panelRow = IDEPanelRowMeasure()
    /// Bumped when a resize changes what the side panels fit at.
    @State private var panelFitRevision = 0
    /// The window's top safe-area inset: the system titlebar, plus the native tab bar while it
    /// shows. `toolbarRowHeight` and `topChromeHeight` derive from it.
    @State private var topInset = IDEAppearance.Spacing.titlebarMinHeight

    private var chrome: IDEWindowChrome {
        IDEWindowChrome(topInset: topInset, isFullScreen: workspace.isFullScreen)
    }

    /// Everything above the panels: the toolbar row plus the native tab bar's strip.
    private var topChromeHeight: CGFloat {
        chrome.toolbarRowHeight + chrome.tabBarHeight
    }

    public init() {
        let session = IDEWindowSessionStore.load()
        _sidebarWidth = State(initialValue: session.sidebarWidth)
        _projectSidebarWidth = State(initialValue: session.projectSidebarWidth)
        _agentPanelWidth = State(initialValue: session.agentPanelWidth ?? IDEAppearance.Spacing.agentPanelWidth)
        _aiInspectorWidth = State(initialValue: session.aiInspectorWidth ?? IDEAIInspector.defaultWidth)
        _aiChatSplitWidth = State(initialValue: session.aiChatSplitWidth ?? IDEWindowModeController.defaultChatSplitWidth)
    }

    private var sidePanelFit: IDESidePanelFit {
        var panels: [IDESidePanelFit.Entry] = []
        if splitChat {
            panels.append(.init(panel: .chatSplit, width: aiChatSplitWidth))
        }
        if workspace.sidebar.showsSidebar, !coversWindow, !splitChat {
            panels.append(.init(panel: .sidebar, width: sidebarWidth))
        }
        if workspace.swiftUIPreview.isVisible, !splitChat, !coversWindow, workspace.swiftUIPreview.session != nil {
            panels.append(.init(panel: .swiftUIPreview, width: swiftUIPreviewWidth))
        }
        if isAgentDocked {
            panels.append(.init(panel: .agent, width: agentPanelWidth, minWidth: IDEAgentLayoutMetrics.dockMinWidth))
        }
        if workspace.sidebar.showsProjectSidebar, !splitChat, !coversWindow, workspace.projectSystems.active != nil {
            panels.append(.init(panel: .project, width: projectSidebarWidth))
        }
        return IDESidePanelFit(rowWidth: panelRow.width, panels: panels)
    }

    private var splitChat: Bool { isAIMode && workspace.mode.showsChatEditor }
    private var isAIMode: Bool { workspace.mode.isAIMode }
    /// The terminal covers the window: the sidebars, side panels and status bar step aside, and the
    /// expanded bottom panel (below) is the content.
    private var isTerminalMode: Bool { workspace.mode.isTerminalMode }
    /// The Git workspace covers the window like AI mode: the editor stays mounted and invisible underneath.
    private var isGitMode: Bool { workspace.mode.isGitMode }
    /// Terminal mode and the Git workspace both take the whole window: the sidebars, side panels and
    /// status bar step aside.
    private var coversWindow: Bool { isTerminalMode || isGitMode }
    private var isAgentPageShown: Bool { workspace.agent.coversEditor && workspace.hasOpenProject && !isAIMode }
    private var isAgentDocked: Bool {
        workspace.agent.isPanelVisible && workspace.agent.isDocked && workspace.hasOpenProject
            && !isAIMode && !coversWindow
    }

    public var body: some View {
        IDEBodyDiagnostics.note("IDERootView")
        _ = workspace.editorHosts.layoutEpoch
        _ = workspace.mode.current
        _ = workspace.showsWelcome
        return windowSheets
            .environment(\.colorScheme, IDEAppearance.preferredColorScheme)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
            .onReceive(NotificationCenter.default.publisher(for: IDEAppearance.didChangeNotification)) { _ in
                workspace.refreshUIColorScheme()
            }
            .task {
                guard !didBootstrap else {
                    return
                }
                didBootstrap = true
                workspace.bootstrap()
                // A restored window arrives with its own panel widths, not the first window's that
                // `init` read; the size-saving task below would otherwise store those over them.
                sidebarWidth = workspace.sidebar.sidebarWidth
                projectSidebarWidth = workspace.sidebar.projectSidebarWidth
                agentPanelWidth = workspace.agentPanelWidth
                aiInspectorWidth = workspace.mode.aiInspectorWidth
                aiChatSplitWidth = workspace.mode.aiChatSplitWidth
                // A window that comes back in AI, Terminal or Git mode covers the editor: typing there
                // would edit a file nobody can see.
                if workspace.mode.current == .editor { workspace.focusActiveEditor() }
            }
            .onChange(of: sidebarWidth) { _, newWidth in
                workspace.sidebar.sidebarWidth = newWidth
            }
            .onChange(of: projectSidebarWidth) { _, newWidth in
                workspace.sidebar.projectSidebarWidth = newWidth
            }
            .onChange(of: agentPanelWidth) { _, newWidth in
                workspace.agentPanelWidth = newWidth
            }
            .onChange(of: aiInspectorWidth) { _, newWidth in
                workspace.mode.aiInspectorWidth = newWidth
            }
            .onChange(of: aiChatSplitWidth) { _, newWidth in
                workspace.mode.aiChatSplitWidth = newWidth
            }
            // Building and writing the session is far too heavy to do on every tick of a resize drag,
            // so it waits for the sizes to settle. `task(id:)` cancels the pending save on each change.
            .task(id: panelSizes) { await savePanelSizesWhenSettled() }
            .focusable(false)
    }

    // The body is split in three so each expression stays within the type checker's limits.
    private var windowContent: some View {
        _ = panelFitRevision
        let fit = sidePanelFit
        panelRow.drawn = fit.widths
        let fittedSidebarWidth = fit.width(of: .sidebar, stored: sidebarWidth)
        let fittedChatWidth = fit.width(of: .chatSplit, stored: aiChatSplitWidth)
        return VStack(spacing: 0) {
            // Full screen: the native tab bar is the topmost strip and the toolbar row sits under it.
            if chrome.hasTabBarAboveToolbar {
                Color.clear.frame(height: chrome.tabBarHeight)
            }
            IDEToolbarPanel()
                .frame(height: chrome.toolbarRowHeight)
                .padding(.bottom, chrome.hasTabBarBelowToolbar ? 0 : IDEAppearance.Spacing.xs)
                .opacity(workspace.chromeOpacity)
                .allowsHitTesting(workspace.chromeOpacity > 0.05)
            // Windowed: the native tab bar hangs right under the system titlebar, over this strip.
            if chrome.hasTabBarBelowToolbar {
                Color.clear.frame(height: chrome.tabBarHeight + IDEAppearance.Spacing.xs)
            }

            HStack(spacing: 0) {
                if splitChat {
                    Color.clear.frame(width: fittedChatWidth)
                    IDESidebarResizeHandle(
                        width: fit.binding(.chatSplit, $aiChatSplitWidth), edge: .leading,
                        maxWidth: { sidePanelFit.maxWidth(of: .chatSplit) }
                    )
                }
                Color.clear.frame(width: IDEAppearance.Spacing.panelGap)

                if workspace.hasSidebarContent {
                    // Mounted while there is something to show, hidden or not, like the terminal
                    // panel: hiding it clips it to no width while its content keeps its own width,
                    // so showing it again is a resize of the editor, not a new Explorer (building
                    // one cost ~40 ms per toggle), and the Explorer keeps its filter and scroll.
                    let shown = workspace.sidebar.showsSidebar && !coversWindow && !splitChat
                    IDELeftSidebar()
                        .frame(width: fittedSidebarWidth)
                        .idePanel()
                        .frame(width: shown ? fittedSidebarWidth : 0, alignment: .leading)
                        .clipped()
                        .opacity(shown ? workspace.chromeOpacity : 0)
                        .allowsHitTesting(shown && workspace.chromeOpacity > 0.05)
                        .accessibilityHidden(!shown)
                        // Hidden, it also leaves the Tab loop.
                        .disabled(!shown)

                    if shown {
                        IDESidebarResizeHandle(
                            width: fit.binding(.sidebar, $sidebarWidth), edge: .leading,
                            maxWidth: { sidePanelFit.maxWidth(of: .sidebar) }
                        )
                    }
                }

                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if splitChat {
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                IDEIconButton(systemImage: "arrow.left.to.line", help: "Collapse Editor: give the chat the full width") {
                                    workspace.agentEntry.collapseChatEditor()
                                }
                                .accessibilityLabel("Collapse editor")
                            }
                            .padding(.horizontal, IDEAppearance.Spacing.xs)
                            .padding(.top, IDEAppearance.Spacing.xxs)
                        }
                        if workspace.findInFiles.isVisible {
                            FindInFilesPanel()
                                .opacity(workspace.chromeOpacity)
                                .allowsHitTesting(workspace.chromeOpacity > 0.05)
                        }

                        if workspace.projectSystems.pendingReload != nil {
                            IDEProjectReloadBanner()
                                .opacity(workspace.chromeOpacity)
                                .allowsHitTesting(workspace.chromeOpacity > 0.05)
                        }

                        ZStack {
                            // A folder alone is not a document. The workbench always has an empty
                            // pane, so showing it here paints a text editor with no tab and no text.
                            if workspace.hasOpenDocuments {
                                IDEEditorLayoutNode(layout: workspace.editorLayout, epoch: workspace.editorHosts.layoutEpoch, isRoot: true)
                                    .coordinateSpace(name: IDEEditorTabsBar.panesSpace)
                                    // The tab being dragged, over the panes it can be dropped on.
                                    .overlay(alignment: .topLeading) { IDETabDragGhostLayer() }
                            } else {
                                // The welcome page, or in a project the quieter empty editor.
                                IDENoDocumentView()
                            }
                        }
                        .allowsHitTesting(!isAgentPageShown)
                        .accessibilityHidden(isAgentPageShown)
                        .overlay {
                            if isAgentPageShown {
                                // Expanded chat covers the editor, which stays mounted. Side Panel docks it.
                                IDEAgentPage(agent: workspace.agent, onClose: workspace.agentEntry.hidePage)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .ideTransition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onDrop(of: [.fileURL], isTargeted: nil, perform: handleDrop)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .idePanel()
                    .allowsHitTesting(!workspace.bottomPanel.isExpanded)
                    .accessibilityHidden(workspace.bottomPanel.isExpanded)
                    .disabled(workspace.bottomPanel.isExpanded)

                    if workspace.bottomPanel.isVisible {
                        IDETerminalResizeHandle(height: Binding(
                            get: { workspace.bottomPanel.height },
                            set: {
                                workspace.bottomPanel.sizePreset = nil
                                workspace.bottomPanel.height = $0
                            }
                        ))
                        .allowsHitTesting(!workspace.bottomPanel.isExpanded)

                        // The panel itself is drawn by the overlay below, so it can grow over the
                        // editor without resizing it; this only keeps its space.
                        Color.clear.frame(height: workspace.bottomPanel.height)
                    }
                }
                .overlay(alignment: .bottom) {
                    // Always mounted: hiding the panel must not dismantle the
                    // terminal hosts, whose dismantle ends their shells. Hidden
                    // means transparent and inert, at its real height.
                    let expanded = workspace.bottomPanel.isExpanded
                    IDETerminalPanel()
                        // `minWidth: 0`: its toolbars are wider than a narrow column, and must not
                        // push the panel over the sidebar and the agent; what does not fit is cut on the right.
                        .frame(
                            minWidth: 0, maxWidth: .infinity,
                            minHeight: expanded ? 0 : workspace.bottomPanel.height,
                            maxHeight: expanded ? .infinity : workspace.bottomPanel.height,
                            alignment: .topLeading
                        )
                        .idePanel()
                        .opacity(workspace.bottomPanel.isVisible ? workspace.chromeOpacity : 0)
                        .allowsHitTesting(workspace.bottomPanel.isVisible && workspace.chromeOpacity > 0.05)
                        .accessibilityHidden(!workspace.bottomPanel.isVisible || workspace.chromeOpacity <= 0.05)
                }
                .onGeometryChange(for: Double.self) { Double($0.size.height) } action: {
                    workspace.bottomPanel.columnHeightChanged($0)
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: {
                    workspace.editorAreaSize = $0
                }

                if workspace.swiftUIPreview.isVisible, !splitChat, !coversWindow, let preview = workspace.swiftUIPreview.session {
                    IDESidebarResizeHandle(
                        width: fit.binding(.swiftUIPreview, $swiftUIPreviewWidth), edge: .trailing,
                        maxWidth: { sidePanelFit.maxWidth(of: .swiftUIPreview) }
                    )

                    IDESwiftUIPreviewPanel(session: preview, onClose: workspace.swiftUIPreview.hide)
                        .frame(width: fit.width(of: .swiftUIPreview, stored: swiftUIPreviewWidth))
                        .idePanel()
                        .ideTransition(.opacity)
                        .opacity(workspace.chromeOpacity)
                        .allowsHitTesting(workspace.chromeOpacity > 0.05)
                }

                if isAgentDocked {
                    IDEAgentPanel(agent: workspace.agent)
                        .frame(width: fit.width(of: .agent, stored: agentPanelWidth))
                        .idePanel()
                        .padding(.leading, IDEAppearance.Spacing.panelGap)
                        .overlay(alignment: .leading) {
                            // Include the card edge in the hit area without covering the editor.
                            IDESidebarResizeHandle(
                                width: fit.binding(.agent, $agentPanelWidth), edge: .trailing, showsGrip: true,
                                minWidth: IDEAgentLayoutMetrics.dockMinWidth, maxWidth: { sidePanelFit.maxWidth(of: .agent) }
                            )
                        }
                        .ideTransition(.opacity)
                        .opacity(workspace.chromeOpacity)
                        .allowsHitTesting(workspace.chromeOpacity > 0.05)
                }

                if workspace.sidebar.showsProjectSidebar, !splitChat, !coversWindow, let projectSystem = workspace.projectSystems.active {
                    IDESidebarResizeHandle(
                        width: fit.binding(.project, $projectSidebarWidth), edge: .trailing,
                        maxWidth: { sidePanelFit.maxWidth(of: .project) }
                    )

                    projectSystem.makeSidebar()
                        .frame(width: fit.width(of: .project, stored: projectSidebarWidth))
                        .idePanel()
                        .ideTransition(.opacity)
                        .opacity(workspace.chromeOpacity)
                        .allowsHitTesting(workspace.chromeOpacity > 0.05)
                }

                Color.clear.frame(width: IDEAppearance.Spacing.panelGap)
            }
            // Takes the window's width whatever the children ask for, so it can be measured.
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { width in
                panelRow.width = width
                if sidePanelFit.widths != panelRow.drawn {
                    panelFitRevision += 1
                }
            }
            // Every sidebar slides with the same spring, whichever control toggled it. The animation
            // lives here rather than only in the toggles, so the stripe, palette, shortcuts, reveals
            // and Hide All Tool Windows all move the same way. Mounted panels share the fade above.
            .ideAnimation(IDEAppearance.Motion.pane, value: workspace.sidebar.showsSidebar)
            .ideAnimation(IDEAppearance.Motion.pane, value: isTerminalMode)
            .ideAnimation(IDEAppearance.Motion.pane, value: isGitMode)
            .ideAnimation(IDEAppearance.Motion.pane, value: isAgentPageShown)
            .ideAnimation(IDEAppearance.Motion.pane, value: workspace.bottomPanel.isVisible)
            .ideAnimation(IDEAppearance.Motion.pane, value: workspace.bottomPanel.isExpanded)
            .ideAnimation(IDEAppearance.Motion.pane, value: workspace.swiftUIPreview.isVisible)
            .ideAnimation(IDEAppearance.Motion.pane, value: isAgentDocked)
            .ideAnimation(IDEAppearance.Motion.pane, value: workspace.sidebar.showsProjectSidebar)
            // AI mode covers the editor, which stays mounted: its carets and scroll positions survive.
            .opacity((isAIMode && !splitChat) || isGitMode ? 0 : 1)
            .allowsHitTesting((!isAIMode || splitChat) && !isGitMode)
            .accessibilityHidden((isAIMode && !splitChat) || isGitMode)
            // Covered controls must not take Tab or answer their key equivalents.
            .disabled((isAIMode && !splitChat) || isGitMode)
            .overlay(alignment: .leading) {
                if isAIMode {
                    IDEAIModeView(sidebarWidth: $sidebarWidth, inspectorWidth: $aiInspectorWidth)
                        .frame(width: splitChat ? fittedChatWidth : nil)
                        .opacity(workspace.chromeOpacity)
                }
                if isGitMode {
                    IDEGitWorkspaceView()
                        .opacity(workspace.chromeOpacity)
                }
            }

            if !isAIMode && !coversWindow {
                IDEStatusBarPanel()
                    // The status bar's menus are native controls; a new scheme rebuilds them.
                    .id(IDEAppearance.scheme.id)
                    .opacity(workspace.chromeOpacity)
                    .allowsHitTesting(workspace.chromeOpacity > 0.05)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self, of: \.safeAreaInsets.top) { inset in
            // Full screen hides the titlebar (inset 0) but keeps the row.
            topInset = inset
        }
        // The frame color is `NSWindow.backgroundColor` (set in `IDEWindowConfiguratorView`); an
        // opaque SwiftUI fill here would paint over the traffic lights.
        .background(IDEWindowConfigurator(
            workspace: workspace,
            uiColorSchemeID: workspace.preferences.uiColorSchemeID
        ))
        .overlay {
            IDEPaletteOverlayHost(workspace: workspace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(true)
        }
        .overlay(alignment: .topTrailing) {
            IDEStatusToast()
                .padding(.top, topChromeHeight + IDEAppearance.Spacing.xs)
                .padding(.trailing, IDEAppearance.Spacing.panelGap + IDEAppearance.Spacing.xs)
                .opacity(workspace.chromeOpacity)
                .allowsHitTesting(workspace.chromeOpacity > 0.05)
        }
        .overlay(alignment: .topTrailing) {
            if workspace.notifications.isPanelPresented {
                ZStack(alignment: .topTrailing) {
                    // Any click outside the card closes it.
                    Color.clear
                        .contentShape(Rectangle())
                        .accessibilityLabel("Dismiss notifications")
                        .accessibilityAddTraits(.isButton)
                        .onTapGesture { workspace.notifications.setPanelPresented(false) }
                        .accessibilityAction { workspace.notifications.setPanelPresented(false) }
                    IDENotificationPanel()
                        .padding(.top, topChromeHeight + IDEAppearance.Spacing.xs)
                        .padding(.trailing, IDEAppearance.Spacing.panelGap + IDEAppearance.Spacing.xs)
                        .ideTransition(.move(edge: .top).combined(with: .opacity))
                }
                .opacity(workspace.chromeOpacity)
                .allowsHitTesting(workspace.chromeOpacity > 0.05)
                .onExitCommand { workspace.notifications.setPanelPresented(false) }
            }
        }
        .ideAnimation(IDEAppearance.Motion.standard, value: workspace.notifications.isPanelPresented)
        .onChange(of: workspace.mode.current) { _, _ in
            workspace.notifications.setPanelPresented(false)
            // The editors stay mounted under the other modes, so they get no mouse-exited event.
            for host in workspace.editorHosts.existing { host.textView.dismissHoverPreviews() }
        }
        // Tab stays inside the guide while it covers the window.
        .disabled(workspace.showsFirstRunGuide)
        .overlay {
            if workspace.showsFirstRunGuide {
                IDEFirstRunGuideOverlay()
            }
        }
    }

    private var windowSheets: some View {
        windowContent
        .sheet(isPresented: Binding(
            get: { workspace.run.runConfigurationsEditor != nil },
            set: { if !$0 { workspace.run.dismissRunConfigurationSheet() } }
        )) {
            if let editor = workspace.run.runConfigurationsEditor {
                IDERunConfigurationsWindow(editor: editor)
                    .environment(workspace)
                    .preferredColorScheme(IDEAppearance.preferredColorScheme)
            }
        }
        .sheet(isPresented: Binding(
            get: { workspace.run.gradleRunTaskPrompt != nil },
            set: { if !$0 { workspace.run.dismissGradleRunTaskPrompt() } }
        )) {
            if let prompt = workspace.run.gradleRunTaskPrompt {
                IDEGradleTaskPickerSheet(prompt: prompt)
                    .environment(workspace)
                    .preferredColorScheme(IDEAppearance.preferredColorScheme)
            }
        }
        .sheet(item: Binding(
            get: { workspace.inspectionRuns.pendingScopeRequest },
            set: { workspace.inspectionRuns.pendingScopeRequest = $0 }
        )) { request in
            IDEInspectCodeSheet(request: request)
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(isPresented: Binding(
            get: { workspace.inspectionRuns.isNamePickerPresented },
            set: { workspace.inspectionRuns.isNamePickerPresented = $0 }
        )) {
            IDEInspectionByNameSheet()
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(isPresented: Binding(
            get: { workspace.isNewProjectSheetPresented },
            set: { workspace.isNewProjectSheetPresented = $0 }
        )) {
            IDENewProjectSheet()
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(isPresented: Binding(
            get: { workspace.structuralSearch.isPresented },
            set: { if !$0 { workspace.dismissStructuralSearch() } }
        )) {
            IDEStructuralSearchSheet()
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(item: Binding(
            get: { workspace.refactorings.preview },
            set: { if $0 == nil { workspace.refactorings.dismissPreview() } }
        )) { model in
            IDEWorkspaceEditPreviewSheet(model: model)
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(item: Binding(
            get: { workspace.jwtDecoding },
            set: { if $0 == nil { workspace.jwtDecoding = nil } }
        )) { decoding in
            IDEJWTSheet(decoding: decoding)
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(item: Binding(
            get: { workspace.gitStatus.sheets.current },
            set: { if $0 == nil { workspace.gitStatus.sheets.dismissCurrent() } }
        )) { sheet in
            IDEGitSheetHost(sheet: sheet)
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .sheet(item: Binding(
            get: { workspace.httpSupport.loadDraft },
            set: { workspace.httpSupport.loadDraft = $0 }
        )) { draft in
            IDEHTTPLoadSheet(draft: draft)
                .environment(workspace)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
        .modifier(IDEDatabaseWindowSheets(workspace: workspace))
    }

    private var panelSizes: PanelSizes {
        PanelSizes(
            sidebar: sidebarWidth, gradle: projectSidebarWidth, terminal: workspace.bottomPanel.height,
            agent: agentPanelWidth, aiInspector: aiInspectorWidth, aiChatSplit: aiChatSplitWidth)
    }

    private func savePanelSizesWhenSettled() async {
        // The first run is the launch state, not a change: record it and save nothing.
        guard didRecordPanelSizes else {
            didRecordPanelSizes = true
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else {
            return
        }
        workspace.persistence.save(
            sidebarWidth: sidebarWidth,
            projectSidebarWidth: projectSidebarWidth,
            terminalHeight: workspace.bottomPanel.height
        )
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { item, _ in
                if let url = item {
                    Task { @MainActor in
                        workspace.openURLsDropped([url])
                    }
                }
            }
        }
        return !providers.isEmpty
    }
}

#Preview {
    IDERootView()
        .environment(IDEWorkspace())
        .frame(width: 1_100, height: 700)
}

struct IDEProjectReloadBanner: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var bannerText: String {
        let reload = workspace.projectSystems.pendingReload
        let name = reload?.displayName ?? "the"
        if let gradle = reload as? IDEGradleProjectSystem {
            let files = gradle.changedConfigurationFilePaths
            if !files.isEmpty {
                let shown = files.prefix(3).joined(separator: ", ")
                let more = files.count > 3 ? " and \(files.count - 3) more" : ""
                return "\(shown)\(more) changed — reload \(name) project?"
            }
        }
        return "Build files changed — reload \(name) project?"
    }

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Text(bannerText)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .lineLimit(1)
            Spacer(minLength: IDEAppearance.Spacing.sm)
            Button("Reload") {
                workspace.reloadPendingProject()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("Dismiss") {
                workspace.dismissProjectReloadBanner()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.sm)
        .background(IDEAppearance.ColorToken.panelFill)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(IDEAppearance.ColorToken.border)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct PanelSizes: Hashable {
    var sidebar: Double
    var gradle: Double
    var terminal: Double
    var agent: Double
    var aiInspector: Double
    var aiChatSplit: Double
}

private struct IDETerminalResizeHandle: View {
    @Binding var height: Double
    /// The height when the drag began; the drag is applied as start + total movement.
    @State private var startHeight: Double?

    var body: some View {
        // The gap between the editor card and the bottom panel is the handle.
        IDEResizeDragArea(axis: .vertical) { movement in
            let start = startHeight ?? height
            startHeight = start
            height = min(
                max(start - movement, IDEAppearance.Spacing.terminalMinHeight),
                IDEAppearance.Spacing.terminalMaxHeight
            )
        } onEnd: {
            startHeight = nil
        }
        .frame(height: IDEAppearance.Spacing.panelGap)
        .frame(maxWidth: .infinity)
    }
}

struct IDESidebarResizeHandle: View {
    enum Edge {
        case leading, trailing
    }

    @Binding var width: Double
    var edge: Edge = .leading
    var showsGrip = false
    /// The narrowest the drag can make it.
    var minWidth = IDEAppearance.Spacing.sidebarMinWidth
    /// The widest the drag can make it: what the window has room for.
    var maxWidth: () -> Double = { IDEAppearance.Spacing.sidebarMaxWidth }
    /// The width when the drag began; see `IDETerminalResizeHandle.startHeight`.
    @State private var startWidth: Double?

    var body: some View {
        // The gap between two cards is the handle.
        IDEResizeDragArea(axis: .horizontal) { movement in
            let start = startWidth ?? width
            startWidth = start
            let delta = edge == .leading ? movement : -movement
            width = min(max(start + delta, minWidth), maxWidth())
        } onEnd: {
            startWidth = nil
        }
        .frame(width: IDEAppearance.Spacing.panelGap * (showsGrip ? 2 : 1))
        .background(alignment: .leading) {
            if showsGrip {
                Capsule()
                    .fill(IDEAppearance.ColorToken.muted.opacity(0.45))
                    .frame(width: 2, height: 28)
                    .frame(width: IDEAppearance.Spacing.panelGap)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The drag target of a panel resize handle, in AppKit. A SwiftUI `DragGesture` on these handles
/// misbehaved: the handle moves as its panel resizes, so its own coordinate space moves under the
/// cursor, and the window is `isMovableByWindowBackground`, so a transparent gap can start a
/// window drag. This view refuses window dragging, measures the mouse in window space (which
/// neither the handle nor the panels move) and owns the resize cursor.
private struct IDEResizeDragArea: NSViewRepresentable {
    enum Axis { case horizontal, vertical }

    let axis: Axis
    /// Total movement since the mouse went down, along `axis`, positive to the right / downwards.
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void

    init(axis: Axis, onDrag: @escaping (CGFloat) -> Void, onEnd: @escaping () -> Void) {
        self.axis = axis
        self.onDrag = onDrag
        self.onEnd = onEnd
    }

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.axis = axis
        view.onDrag = onDrag
        view.onEnd = onEnd
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.axis = axis
        view.onDrag = onDrag
        view.onEnd = onEnd
    }

    final class DragView: NSView {
        var axis: Axis = .horizontal
        var onDrag: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}
        private var startLocation: NSPoint?

        private var cursor: NSCursor { axis == .horizontal ? .resizeLeftRight : .resizeUpDown }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: cursor)
        }

        override func mouseDown(with event: NSEvent) {
            startLocation = event.locationInWindow
            cursor.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startLocation else {
                return
            }
            let location = event.locationInWindow
            // Window coordinates grow upwards; report downwards-positive movement.
            let movement = axis == .horizontal ? location.x - startLocation.x : startLocation.y - location.y
            cursor.set()
            onDrag(movement)
        }

        override func mouseUp(with event: NSEvent) {
            guard startLocation != nil else {
                return
            }
            startLocation = nil
            onEnd()
        }
    }
}

/// What AppKit's own chrome takes from the window's top edge, split into the system titlebar and
/// the native tab bar, which appears once two project windows are merged into one tab group.
///
/// Derived from the top inset alone (titlebar plus tab bar), so it cannot disagree with the layout
/// the way a separate "tab bar visible" flag can while a tab is being moved in or out.
///
/// In a window the tab bar hangs right under the system titlebar, so the toolbar row shrinks to the
/// titlebar's height and the tab bar takes the strip below it. In full screen there is no titlebar
/// and the tab bar is the topmost strip, so the row keeps its height and sits under it.
struct IDEWindowChrome: Equatable {
    /// The window's top safe-area inset.
    var topInset: CGFloat
    var isFullScreen: Bool

    /// The height of a plain titled window's titlebar.
    @MainActor
    static var standardTitlebarHeight: CGFloat {
        NSWindow.frameRect(forContentRect: .zero, styleMask: [.titled]).height
    }

    /// Height of the tab bar while it shows (two or more tabs), else 0.
    @MainActor
    var tabBarHeight: CGFloat {
        let extra = isFullScreen ? topInset : topInset - Self.standardTitlebarHeight
        return extra > 1 ? extra : 0
    }

    @MainActor var hasTabBarBelowToolbar: Bool { tabBarHeight > 0 && !isFullScreen }
    @MainActor var hasTabBarAboveToolbar: Bool { tabBarHeight > 0 && isFullScreen }

    @MainActor
    var toolbarRowHeight: CGFloat {
        if hasTabBarBelowToolbar {
            return topInset - tabBarHeight
        }
        return max(topInset, IDEAppearance.Spacing.titlebarMinHeight)
    }
}

/// Configures the SwiftUI window for a hidden, movable titlebar without a hosting view controller.
private struct IDEWindowConfigurator: NSViewRepresentable {
    let workspace: IDEWorkspace
    let uiColorSchemeID: String

    /// Read in `makeNSView`/`updateNSView`, not in the root's body: a tab click changes the title
    /// and must update the window, not re-evaluate the whole shell.
    private var title: String { workspace.windowTitle }

    func makeCoordinator() -> Coordinator {
        Coordinator(workspace: workspace)
    }

    func makeNSView(context: Context) -> IDEWindowConfiguratorView {
        let view = IDEWindowConfiguratorView()
        view.title = title
        view.workspace = workspace
        view.closeGuard = context.coordinator.closeGuard
        return view
    }

    func updateNSView(_ view: IDEWindowConfiguratorView, context: Context) {
        view.title = title
        view.workspace = workspace
        view.closeGuard = context.coordinator.closeGuard
        view.apply(activate: false)
    }

    @MainActor
    final class Coordinator {
        let closeGuard: IDEWindowCloseGuard

        init(workspace: IDEWorkspace) {
            let windowGuard = IDEWindowCloseGuard()
            windowGuard.workspace = workspace
            closeGuard = windowGuard
        }
    }
}

final class IDEWindowConfiguratorView: NSView {
    /// Every Umbra window shares this identifier, so AppKit can merge project windows into one tab
    /// group (Window > Merge All Windows, or the system "Prefer tabs" setting).
    static let tabbingIdentifier = "com.umbra.editor.project-window"

    var title: String = "Umbra"
    weak var workspace: IDEWorkspace?
    var closeGuard: IDEWindowCloseGuard?

    private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply(activate: true)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else {
            return
        }
        window.tabbingIdentifier = Self.tabbingIdentifier
        window.tabbingMode = .automatic
        if let workspace {
            workspace.window = window
            // A window opened as a tab (File > New Window Tab, the tab bar's +) joins its group here.
            if let parent = MainActor.assumeIsolated({ IDEWindowRegistry.shared.takePendingTabParent() }),
               parent !== window {
                parent.addTabbedWindow(window, ordered: .above)
                window.makeKeyAndOrderFront(nil)
            }
            if window.isKeyWindow {
                IDEWindowRegistry.shared.didBecomeActive(workspace)
            }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if let workspace = self?.workspace {
                    IDEWindowRegistry.shared.didBecomeActive(workspace)
                }
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.workspace?.windowWillClose() }
        })
        // AppKit lays the traffic lights out again on resize and when leaving full screen.
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didEndLiveResizeNotification
        ]
        observers += names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateFullScreen()
                    self?.centerTrafficLights()
                }
            }
        }
        // AppKit also re-places the buttons during its own layout passes (a toast or the bell's
        // badge changing the titlebar's content is enough), after the notifications above have
        // fired, which left the zoom button higher than its neighbours. `didUpdate` runs once per
        // window update; `centerTrafficLights` only writes a frame that is actually off.
        // The full-screen flag is checked here too: a window can leave full screen without a
        // resize or did-exit notification of its own, and a stale `true` makes `IDEWindowChrome`
        // read the titlebar as a tab bar and drop the toolbar row a line.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateFullScreen()
                self?.centerTrafficLights()
            }
        })
        updateFullScreen()
        // ...and it moves the buttons itself after those notifications, so follow their frames too.
        if let titlebar = window.standardWindowButton(.closeButton)?.superview {
            titlebar.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: titlebar, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.centerTrafficLights() }
            })
        }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type) else { continue }
            button.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.centerTrafficLights() }
            })
        }
    }

    /// The titlebar row is taller than the system titlebar, and AppKit keeps the titlebar view at
    /// its own height, so the traffic lights are placed by their distance from the window's top
    /// edge rather than by growing the titlebar: their centers sit on the row's center line, in
    /// line with the toolbar's controls.
    private func centerTrafficLights() {
        guard let window, !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let titlebar = close.superview else { return }
        // With the tab bar showing the toolbar row is the system titlebar's height, so the lights
        // keep their native spot; otherwise they follow the taller row. The titlebar view is the
        // titlebar plus the tab bar, so its height is the same inset the root view lays out with.
        let chrome = IDEWindowChrome(topInset: titlebar.frame.height, isFullScreen: false)
        let centerFromTop = chrome.toolbarRowHeight / 2
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type), button.superview === titlebar else { continue }
            let y = (titlebar.bounds.height - centerFromTop - button.frame.height / 2).rounded()
            if abs(button.frame.origin.y - y) > 0.5 {
                button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: y))
            }
        }
    }

    private func updateFullScreen() {
        guard let window, let workspace else {
            return
        }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        if workspace.isFullScreen != isFullScreen {
            workspace.isFullScreen = isFullScreen
        }
    }

    func apply(activate: Bool) {
        guard let window else {
            return
        }
        if window.title != title {
            window.title = title
        }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = IDEAppearance.NSToken.window
        if let closeGuard {
            MainActor.assumeIsolated {
                closeGuard.install(on: window)
            }
        }
        centerTrafficLights()
        if activate {
            window.makeKeyAndOrderFront(nil)
        }
    }

    override var acceptsFirstResponder: Bool { false }
}

/// Intercepts the red close button so unsaved edits can be confirmed before the window closes.
@MainActor
final class IDEWindowCloseGuard: NSObject, NSWindowDelegate {
    weak var workspace: IDEWorkspace?
    /// SwiftUI's original delegate. Weak so a closed window can release it.
    /// `nonisolated(unsafe)` because `responds(to:)` and `forwardingTarget(for:)` are nonisolated
    /// `NSObject` hooks; AppKit calls them on the main thread, where `install(on:)` writes this.
    nonisolated(unsafe) private weak var upstream: NSWindowDelegate?

    func install(on window: NSWindow) {
        guard window.delegate !== self else {
            return
        }
        upstream = window.delegate
        window.delegate = self
    }

    /// Set once the unsaved editors were saved or confirmed, so the `performClose` that follows
    /// goes straight through.
    private var hasConfirmedClose = false
    /// The first close is still saving or asking. Clicking the button again meanwhile must not start
    /// a second round of saves and prompts.
    private var isConfirmingClose = false

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let workspace, let message = workspace.databaseSupport.closeBlocker {
            workspace.notifyDatabaseCloseBlocker(message)
            return false
        }
        if !hasConfirmedClose, let workspace, workspace.hasUnsavedDocuments || workspace.agent.activeThreadCount > 0 {
            // Saving is asynchronous: refuse now, and close again when the editors are on disk.
            guard !isConfirmingClose else {
                return false
            }
            isConfirmingClose = true
            Task { @MainActor [weak self, weak sender] in
                defer { self?.isConfirmingClose = false }
                guard await workspace.confirmCloseWindow(), let self, let sender else {
                    return
                }
                self.hasConfirmedClose = true
                sender.performClose(nil)
                self.hasConfirmedClose = false
            }
            return false
        }
        hasConfirmedClose = false
        if let upstream, upstream.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) {
            guard upstream.windowShouldClose?(sender) == true else {
                return false
            }
        }
        // The last window forgets its folder, so a Dock click opens the Welcome screen.
        workspace?.persistence.saveForWindowClose()
        return true
    }

    // This object replaces the window's own delegate (SwiftUI's), and SwiftUI learns through that
    // delegate that a window closed, resized, changed screen and so on. Every message this class
    // does not handle goes to the original delegate; without that SwiftUI never hears the window
    // closed and keeps its scene, hosting view and workspace alive for the rest of the run.
    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        guard let upstream else {
            return false
        }
        return upstream.responds(to: aSelector)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let upstream, upstream.responds(to: aSelector) {
            return upstream
        }
        return super.forwardingTarget(for: aSelector)
    }
}

/// Full-window AppKit host for the command palette. Clicks pass through while the palette is
/// hidden; `CommandPaletteController` installs its dimmed backdrop as a subview.
private struct IDEPaletteOverlayHost: NSViewRepresentable {
    let workspace: IDEWorkspace

    func makeNSView(context: Context) -> IDEPaletteHostView {
        let view = IDEPaletteHostView()
        view.workspace = workspace
        return view
    }

    func updateNSView(_ view: IDEPaletteHostView, context: Context) {
        view.workspace = workspace
        view.installIfNeeded()
    }
}

private final class IDEPaletteHostView: NSView {
    weak var workspace: IDEWorkspace?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installIfNeeded()
    }

    func installIfNeeded() {
        workspace?.palette.attachOverlay(to: self)
    }

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === self {
            return nil
        }
        return hit
    }
}
