import AppKit
import Foundation
import Observation

/// What the terminal controller asks of its window.
@MainActor
protocol IDETerminalHost: AnyObject {
    /// The terminal covers the whole window.
    var isTerminalMode: Bool { get }
    func leaveTerminalModeForEditor(focusEditor: Bool)
    func focusActiveEditor()
    /// Takes the keyboard from the editor under an expanded panel.
    func resignEditorFirstResponder()
    func saveSession()
    func autosaveBecauseFocusMoved()
    /// A new shell tab, starting in the project folder (or `cwd`).
    func makeTerminalTab(cwd: URL?) -> IDETerminalTab
    /// Shows a read-only bottom tab (Source Control, a language's own tab) and reveals the panel.
    func showBottomTab(_ tab: IDEBottomPanelTab)
    /// The tab the panel falls back to when the last shell closes, if a language or git has one.
    func languageModuleBottomTabs() -> [IDEBottomTabContribution]
    var showsSourceControlTab: Bool { get }
}

extension IDETerminalHost {
    func leaveTerminalModeForEditor() { leaveTerminalModeForEditor(focusEditor: false) }
}

/// The bottom panel's shells: showing and hiding the panel, adding, closing, selecting, splitting and
/// laying out terminal tabs, sizing the panel, and the window's terminal hosts. Owned by
/// `IDEWorkspace` as `terminal` over the window's `IDEBottomPanelModel`, which stays the state; the
/// read-only bottom tabs (`showBottomTab`) and Terminal mode remain with the window.
@MainActor
@Observable
final class IDETerminalController {
    @ObservationIgnored private let bottomPanel: IDEBottomPanelModel
    @ObservationIgnored private weak var host: (any IDETerminalHost)?
    /// This window's terminal hosts, weakly held (F-11). Focus wiring stays here; the list itself
    /// lives in the registry.
    @ObservationIgnored private let registry = IDETerminalHostRegistry()

    init(bottomPanel: IDEBottomPanelModel) {
        self.bottomPanel = bottomPanel
    }

    func attach(host: any IDETerminalHost) {
        self.host = host
    }

    private var window: any IDETerminalHost {
        guard let host else { preconditionFailure("IDETerminalController used before attach(host:)") }
        return host
    }

    private var isTerminalVisible: Bool {
        get { bottomPanel.isVisible }
        set { bottomPanel.isVisible = newValue }
    }
    private var isBottomPanelExpanded: Bool {
        get { bottomPanel.isExpanded }
        set { bottomPanel.isExpanded = newValue }
    }
    private var terminalTabs: [IDETerminalTab] {
        get { bottomPanel.tabs }
        set { bottomPanel.tabs = newValue }
    }
    private var selectedTerminalTabID: UUID? { bottomPanel.selectedTabID }
    private var selectedBottomTab: IDEBottomPanelTab {
        get { bottomPanel.selectedTab }
        set { bottomPanel.selectedTab = newValue }
    }
    private var isTerminalTabSelected: Bool { bottomPanel.isShellSelected }

    /// The terminal shown now, if any.
    func activeTerminalHost() -> IDETerminalHostView? {
        registry.activeHost()
    }

    /// Every terminal host still alive, including shells that are not the selected tab.
    func terminalHosts() -> [IDETerminalHostView] {
        registry.allHosts()
    }

    func registerTerminalHost(_ host: IDETerminalHostView, tabID: UUID) {
        host.onFocus = { [weak self] in
            self?.host?.autosaveBecauseFocusMoved()
            // A click into another pane makes its shell the selected tab.
            self?.bottomPanel.focus(tabID)
        }
        registry.register(host, tabID: tabID)
    }

    func terminateAll() {
        registry.terminateAll()
    }

    /// Splits the focused pane. `tabID` is the tab to put on `edge` of it, or a new shell when that is
    /// the focused tab itself (or nil).
    func splitTerminal(_ edge: IDETerminalTiling.Edge, with tabID: UUID? = nil) {
        showTerminal()
        selectedBottomTab = .terminal
        guard let target = selectedTerminalTabID ?? terminalTabs.first?.id else {
            return
        }
        let id: UUID
        if let tabID, tabID != target {
            id = tabID
        } else {
            let tab = window.makeTerminalTab(cwd: nil)
            terminalTabs.append(tab)
            id = tab.id
        }
        bottomPanel.place(id, beside: target, edge: edge)
        requestTerminalFocus()
        window.saveSession()
    }

    /// Arranges the shells as halves, thirds or quarters, opening shells to fill the panes.
    func applyTerminalLayout(_ preset: IDETerminalTiling.Preset) {
        showTerminal()
        selectedBottomTab = .terminal
        var ids = bottomPanel.layout.paneIDs
        ids += terminalTabs.filter { $0.agentCommandID == nil && !ids.contains($0.id) }.map(\.id)
        while ids.count < preset.paneCount {
            let tab = window.makeTerminalTab(cwd: nil)
            terminalTabs.append(tab)
            ids.append(tab.id)
        }
        bottomPanel.apply(preset, filling: ids)
        requestTerminalFocus()
        window.saveSession()
    }

    /// Shows only `id`, with the other shells waiting in the tab bar.
    func showOnlyTerminalTab(_ id: UUID) {
        bottomPanel.showOnly(id)
        requestTerminalFocus()
    }

    func dropTerminalTab(_ id: UUID, onto target: UUID, at zone: IDEBottomPanelModel.DropZone) {
        bottomPanel.drop(id, onto: target, at: zone)
        requestTerminalFocus()
        window.saveSession()
    }

    /// Moves the keyboard to the pane next to the focused one.
    func focusTerminalPane(toward edge: IDETerminalTiling.Edge) {
        if let id = bottomPanel.neighborID(toward: edge) { selectTerminalTab(id) }
    }

    func toggleTerminalPaneZoom() {
        bottomPanel.toggleZoom()
        requestTerminalFocus()
    }

    /// Sizes the panel to a fraction of the editor column and shows it.
    func applyTerminalSize(_ preset: IDEBottomPanelSize) {
        // A size is a share of the editor column, so it means the editor is back.
        window.leaveTerminalModeForEditor()
        showTerminal()
        bottomPanel.applySize(preset)
        requestTerminalFocus()
        window.saveSession()
    }

    /// Opens the panel over the whole editor area.
    func showTerminalFullscreen() {
        showTerminal()
        if !isBottomPanelExpanded { toggleBottomPanelExpanded() }
    }

    func toggleTerminal() {
        // The terminal is the window in Terminal mode: toggling it away leaves for the editor, then
        // hides the panel below like any other toggle.
        if window.isTerminalMode, isTerminalVisible { window.leaveTerminalModeForEditor() }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isTerminalVisible.toggle() }
        if !isTerminalVisible { isBottomPanelExpanded = false }
        if isTerminalVisible {
            // Leave the Gradle console showing if that's what's already selected; only a shell
            // toggle (no tabs at all yet) needs a fresh tab created for it.
            if terminalTabs.isEmpty && isTerminalTabSelected {
                addTerminalTab(saveSession: false)
            }
            // Whatever tab is showing: the panel was asked for, not necessarily a shell.
            bottomPanel.requestFocus()
        } else {
            bottomPanel.cancelFocusRequest()
            window.focusActiveEditor()
        }
        window.saveSession()
    }

    func showTerminal() {
        if !isTerminalVisible {
            toggleTerminal()
        }
    }

    func hideTerminal() {
        if isTerminalVisible {
            toggleTerminal()
        }
    }

    func addTerminalTab(cwd: URL? = nil, saveSession: Bool = true) {
        bottomPanel.append(window.makeTerminalTab(cwd: cwd))
        requestTerminalFocus()
        if saveSession {
            window.saveSession()
        }
    }

    func closeTerminalTab(_ id: UUID) {
        // End the shell here. SwiftUI dismantles the view afterwards and asks again; a tab that
        // only waited for that left the process running until the view happened to go away.
        registry.host(for: id)?.terminateProcess()
        switch bottomPanel.closeTab(id) {
        case .notFound:
            return
        case .lastClosed:
            // A terminal window with no shell is an empty window: the editor (or Welcome) comes back.
            window.leaveTerminalModeForEditor(focusEditor: true)
            if let tab = window.languageModuleBottomTabs().first(where: \.staysWhenLastShellCloses)?.tab {
                window.showBottomTab(tab)
            } else if window.showsSourceControlTab {
                window.showBottomTab(.sourceControl)
            } else {
                hideTerminal()
            }
        case .removed:
            requestTerminalFocus()
            window.saveSession()
        }
    }

    func selectTerminalTab(_ id: UUID) {
        guard bottomPanel.selectTab(id) else {
            return
        }
        requestTerminalFocus()
        window.saveSession()
    }

    func restartTerminal() {
        restartTerminalTab(selectedTerminalTabID)
    }

    /// Wipes the visible terminal's screen and scrollback; the shell redraws its prompt.
    func clearTerminal() {
        bottomPanel.requestClear()
    }

    func restartTerminalTab(_ id: UUID?) {
        if bottomPanel.requestRestart(id) { requestTerminalFocus() }
    }

    func selectNextTerminalTab() {
        if let id = bottomPanel.nextTabID() { selectTerminalTab(id) }
    }

    func selectPreviousTerminalTab() {
        if let id = bottomPanel.previousTabID() { selectTerminalTab(id) }
    }

    func updateTerminalTabTitle(_ id: UUID, title: String) {
        bottomPanel.updateTitle(id, to: title)
    }

    func updateTerminalTabDirectory(_ id: UUID, url: URL) {
        bottomPanel.updateDirectory(id, to: url)
    }

    /// Moves the keyboard into the selected shell. Nothing happens while another bottom tab is in
    /// front (closing a waiting shell from the tab bar does not move the keyboard).
    func requestTerminalFocus() {
        guard isTerminalTabSelected else {
            return
        }
        bottomPanel.requestFocus()
    }

    func toggleBottomPanelExpanded() {
        guard isTerminalVisible else {
            return
        }
        // In Terminal mode the expanded panel is the window; restoring its size means the editor.
        if window.isTerminalMode, isBottomPanelExpanded {
            window.leaveTerminalModeForEditor(focusEditor: true)
            return
        }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isBottomPanelExpanded.toggle() }
        if isBottomPanelExpanded {
            // Otherwise keystrokes keep going to the editor hidden under the panel.
            window.resignEditorFirstResponder()
            bottomPanel.requestFocus()
        }
    }
}
