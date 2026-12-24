import Foundation
import Observation

/// What the sidebar controller asks of its window: what there is to show, and the few things around it.
@MainActor
protocol IDESidebarHost: AnyObject {
    /// The left sidebar has something to show (a folder, a document, an opened archive).
    var hasSidebarContent: Bool { get }
    /// A project system is active, so the right-hand project panel has something to show.
    var hasProjectSidebarContent: Bool { get }
    func isSidebarTabAvailable(_ tab: IDESidebarTab) -> Bool
    /// The tab's own refresh when it is shown (Changes reads git, Structure re-reads the file).
    func sidebarTabWillShow(_ tab: IDESidebarTab)
    /// The bottom panel, which Hide All Tool Windows hides together with the sidebars.
    var bottomPanel: IDEBottomPanelModel { get }
    func focusActiveEditor()
    /// The terminal is the window in Terminal mode; hiding tool windows is about the editor's.
    func leaveTerminalModeForEditor(focusEditor: Bool)
    func saveSession()
}

/// The left sidebar (its tabs, width and focus requests), the project panel's visibility and width,
/// and Hide All Tool Windows. Owned by `IDEWorkspace` as `sidebar`; the window supplies what the
/// tabs depend on through `IDESidebarHost`. The bottom panel keeps its own model (`bottomPanel`).
@MainActor
@Observable
final class IDESidebarController {
    var isSidebarVisible = false
    /// The left sidebar's tab. Read `activeSidebarTab`: this may name a tab that is unavailable now.
    var selectedSidebarTab = IDESidebarTab.explorer
    /// Tabs the user closed with ×; the sidebar's + menu brings them back.
    var closedSidebarTabs: Set<IDESidebarTab> = []
    var isProjectSidebarVisible = true
    /// The explorer sidebar's width. `IDERootView` owns the drag and mirrors it here so a save made
    /// from anywhere (`persistence.save()`) writes the width on screen, not the default.
    var sidebarWidth = IDEAppearance.Spacing.sidebarWidth
    var projectSidebarWidth = IDEAppearance.Spacing.sidebarWidth
    /// Bumped when a shortcut or Go to Tool Window wants the visible sidebar pane to take the keyboard.
    var sidebarFocusRequestID: UInt64 = 0
    /// The tab that should consume ``sidebarFocusRequestID``; nil after the pane focuses or the sidebar hides.
    var pendingSidebarFocusTab: IDESidebarTab? {
        didSet { sidebarFocusRequestedAt = .now }
    }
    /// How long a pane has to show its list and take the keyboard it was asked to take.
    static let sidebarFocusRequestLifetime = Duration.seconds(3)
    /// When ``pendingSidebarFocusTab`` was last set.
    @ObservationIgnored private var sidebarFocusRequestedAt = ContinuousClock.now
    /// Bumped when the Gradle / project sidebar should take the keyboard.
    var projectSidebarFocusRequestID: UInt64 = 0
    var wantsProjectSidebarFocus = false

    @ObservationIgnored private weak var host: (any IDESidebarHost)?

    private struct HiddenToolWindows {
        var sidebar: Bool
        var gradle: Bool
        var bottomPanel: Bool
        var bottomPanelExpanded: Bool
    }

    @ObservationIgnored private var hiddenToolWindows: HiddenToolWindows?

    func attach(host: any IDESidebarHost) {
        self.host = host
    }

    // MARK: - What shows

    /// What `IDERootView` should actually render: the user's sidebar toggle, once a folder or a
    /// document is open (the stripe offers no Explorer button before that).
    var showsSidebar: Bool {
        isSidebarVisible && (host?.hasSidebarContent ?? false)
    }

    /// The tabs the sidebar's tab bar shows, in order.
    var sidebarTabs: [IDESidebarTab] {
        IDESidebarTabs.all.map(\.tab).filter { (host?.isSidebarTabAvailable($0) ?? false) && !closedSidebarTabs.contains($0) }
    }

    /// Closed tabs the + menu can bring back.
    var reopenableSidebarTabs: [IDESidebarTab] {
        IDESidebarTabs.all.map(\.tab).filter { (host?.isSidebarTabAvailable($0) ?? false) && closedSidebarTabs.contains($0) }
    }

    /// The tab the sidebar is actually showing: the selected one, or the Explorer when that tab is
    /// closed or gone (the repository was removed).
    var activeSidebarTab: IDESidebarTab {
        sidebarTabs.contains(selectedSidebarTab) ? selectedSidebarTab : .explorer
    }

    /// Left-hand Structure tab — members of the Java type at the caret.
    var showsStructureSidebar: Bool { showsSidebar && activeSidebarTab == .structure }
    /// Right-hand Gradle panel — modules and dependencies — only for Gradle project folders.
    var showsProjectSidebar: Bool { isProjectSidebarVisible && (host?.hasProjectSidebarContent ?? false) }

    // MARK: - Focus

    /// Moves the keyboard into the sidebar tab that is showing. Mouse clicks on the tab bar use
    /// ``showSidebarTab`` instead, so typing in the editor is not stolen.
    func requestSidebarFocus() {
        pendingSidebarFocusTab = activeSidebarTab
        sidebarFocusRequestID += 1
    }

    /// True when this tab should take the keyboard; clears the pending request so a later remount
    /// (clicking the tab) does not steal it back. A pane that was empty when it was asked for may show
    /// its list much later (the first bookmark, a finished Spring analysis); by then the user is typing
    /// elsewhere, so an old request is dropped instead.
    func consumeSidebarFocusIfNeeded(for tab: IDESidebarTab, at now: ContinuousClock.Instant = .now) -> Bool {
        guard pendingSidebarFocusTab == tab else {
            return false
        }
        let age = now - sidebarFocusRequestedAt
        pendingSidebarFocusTab = nil
        return age <= Self.sidebarFocusRequestLifetime
    }

    func requestProjectSidebarFocus() {
        wantsProjectSidebarFocus = true
        projectSidebarFocusRequestID += 1
    }

    func consumeProjectSidebarFocusIfNeeded() -> Bool {
        guard wantsProjectSidebarFocus else {
            return false
        }
        wantsProjectSidebarFocus = false
        return true
    }

    // MARK: - Showing and hiding

    func toggleSidebar() {
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isSidebarVisible.toggle() }
        if isSidebarVisible {
            requestSidebarFocus()
        } else {
            pendingSidebarFocusTab = nil
            host?.focusActiveEditor()
        }
    }

    /// Shows the sidebar on `tab`, reopening it if it was closed. Does not move the keyboard: the
    /// tab bar uses this so a click while typing does not steal the editor.
    func showSidebarTab(_ tab: IDESidebarTab) {
        guard host?.isSidebarTabAvailable(tab) == true else {
            return
        }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) {
            closedSidebarTabs.remove(tab)
            selectedSidebarTab = tab
            isSidebarVisible = true
        }
        host?.sidebarTabWillShow(tab)
        host?.saveSession()
    }

    /// Shows `tab` and moves the keyboard into it (Go to Tool Window, Select In, the tab's shortcut).
    func showAndFocusSidebarTab(_ tab: IDESidebarTab) {
        showSidebarTab(tab)
        requestSidebarFocus()
    }

    /// Tool-window behavior (IntelliJ): the shortcut of the tab being shown hides the sidebar, the
    /// shortcut of any other tab switches to it. Showing focuses the pane; hiding restores the editor.
    func toggleSidebarTab(_ tab: IDESidebarTab) {
        if showsSidebar && activeSidebarTab == tab {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isSidebarVisible = false }
            pendingSidebarFocusTab = nil
            host?.saveSession()
            host?.focusActiveEditor()
        } else {
            showAndFocusSidebarTab(tab)
        }
    }

    func closeSidebarTab(_ tab: IDESidebarTab) {
        guard tab.isClosable else {
            return
        }
        closedSidebarTabs.insert(tab)
        if selectedSidebarTab == tab { selectedSidebarTab = .explorer }
        host?.saveSession()
    }

    /// Reveal and create commands act on the Explorer, whatever tab the sidebar was on.
    func showExplorer() {
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) {
            selectedSidebarTab = .explorer
            isSidebarVisible = true
        }
    }

    /// Shows the project panel, or returns the keyboard to it when it already shows.
    func showAndFocusProjectSidebar() {
        if isProjectSidebarVisible {
            requestProjectSidebarFocus()
        } else {
            toggleProjectSidebar()
        }
    }

    func toggleProjectSidebar() {
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isProjectSidebarVisible.toggle() }
        if isProjectSidebarVisible {
            requestProjectSidebarFocus()
        } else {
            wantsProjectSidebarFocus = false
            host?.focusActiveEditor()
        }
        host?.saveSession()
    }

    /// IntelliJ's Hide All Tool Windows (⇧⌘F12): hides the sidebars and the bottom panel, and
    /// the next press brings back exactly the ones that were showing.
    func toggleAllToolWindows() {
        guard let host else { return }
        host.leaveTerminalModeForEditor(focusEditor: false)
        if let saved = hiddenToolWindows {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) {
                isSidebarVisible = saved.sidebar
                isProjectSidebarVisible = saved.gradle
                host.bottomPanel.isVisible = saved.bottomPanel
                host.bottomPanel.isExpanded = saved.bottomPanelExpanded
            }
            hiddenToolWindows = nil
            host.saveSession()
            return
        }
        let saved = HiddenToolWindows(
            sidebar: isSidebarVisible,
            gradle: isProjectSidebarVisible,
            bottomPanel: host.bottomPanel.isVisible,
            bottomPanelExpanded: host.bottomPanel.isVisible && host.bottomPanel.isExpanded
        )
        guard saved.sidebar || saved.gradle || saved.bottomPanel else {
            return
        }
        hiddenToolWindows = saved
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) {
            isSidebarVisible = false
            isProjectSidebarVisible = false
            host.bottomPanel.isVisible = false
            host.bottomPanel.isExpanded = false
        }
        host.focusActiveEditor()
        host.saveSession()
    }
}
