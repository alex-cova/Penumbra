import AppKit
import Penumbra
import SwiftUI

/// What Umbra adds to the Window menu, above the system's Minimize, Zoom and window list: the editor's
/// splits and tabs, the terminal's tabs and layout, and Notifications.
struct IDEWindowMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Menu("Editor Tabs") {
            Button("Split Editor Right", systemImage: "rectangle.split.2x1", action: { workspace?.tabs.splitRight() })
                .menuShortcut(.splitRight, in: preset)
            Button("Split Editor Down", systemImage: "rectangle.split.1x2", action: { workspace?.tabs.splitDown() })
                .menuShortcut(.splitDown, in: preset)
            Button("Close Editor Group", systemImage: "rectangle.slash", action: { workspace?.tabs.closeActivePane() })
            Divider()
            Button("Next Tab") { workspace?.tabs.selectAdjacentTab(forward: true) }
                .menuShortcut(.nextTab, in: preset)
            Button("Previous Tab") { workspace?.tabs.selectAdjacentTab(forward: false) }
                .menuShortcut(.previousTab, in: preset)
            Button("Next Editor Group") { workspace?.tabs.focusAdjacentPane(forward: true) }
                .menuShortcut(.nextSplit, in: preset)
            Button("Previous Editor Group") { workspace?.tabs.focusAdjacentPane(forward: false) }
                .menuShortcut(.previousSplit, in: preset)
        }
        Menu("Terminal") {
            Button("New Terminal Tab", systemImage: "plus.rectangle.on.rectangle") {
                workspace?.terminal.addTerminalTab()
            }
            .menuShortcut(.newTerminalTab, in: preset)
            Button("Clear Terminal", systemImage: "eraser", action: { workspace?.terminal.clearTerminal() })
                .disabled(!(workspace.map { $0.bottomPanel.isVisible && $0.bottomPanel.isShellSelected } ?? false))
            Button("Close Terminal Tab", systemImage: "xmark.rectangle", action: {
                if let id = workspace?.bottomPanel.selectedTabID {
                    workspace?.terminal.closeTerminalTab(id)
                }
            })
            Button("Next Terminal Tab", action: { workspace?.terminal.selectNextTerminalTab() })
                .menuShortcut(.nextTerminalTab, in: preset)
            Button("Previous Terminal Tab", action: { workspace?.terminal.selectPreviousTerminalTab() })
                .menuShortcut(.previousTerminalTab, in: preset)
            Menu("Terminal Layout", systemImage: "rectangle.split.3x1") {
                Button("Split Right") { workspace?.terminal.splitTerminal(.trailing) }
                    .menuShortcut(.splitTerminalRight, in: preset)
                Button("Split Down") { workspace?.terminal.splitTerminal(.bottom) }
                    .menuShortcut(.splitTerminalDown, in: preset)
                Button("Split Left") { workspace?.terminal.splitTerminal(.leading) }
                Button("Split Up") { workspace?.terminal.splitTerminal(.top) }
                Divider()
                ForEach(IDETerminalTiling.Preset.allCases, id: \.self) { layout in
                    Button(layout.title) { workspace?.terminal.applyTerminalLayout(layout) }
                }
                Divider()
                Button("Zoom Pane") { workspace?.terminal.toggleTerminalPaneZoom() }
                    .menuShortcut(.zoomTerminalPane, in: preset)
                Button("Focus Pane Left") { workspace?.terminal.focusTerminalPane(toward: .leading) }
                    .menuShortcut(.focusTerminalLeft, in: preset)
                Button("Focus Pane Right") { workspace?.terminal.focusTerminalPane(toward: .trailing) }
                    .menuShortcut(.focusTerminalRight, in: preset)
                Button("Focus Pane Up") { workspace?.terminal.focusTerminalPane(toward: .top) }
                    .menuShortcut(.focusTerminalUp, in: preset)
                Button("Focus Pane Down") { workspace?.terminal.focusTerminalPane(toward: .bottom) }
                    .menuShortcut(.focusTerminalDown, in: preset)
                Divider()
                Button("Fullscreen") { workspace?.terminal.showTerminalFullscreen() }
                ForEach(IDEBottomPanelSize.allCases, id: \.self) { size in
                    Button("\(size.title) of the Window") { workspace?.terminal.applyTerminalSize(size) }
                }
            }
        }
        Button("Notifications", systemImage: "bell") { workspace?.showNotifications() }
        Divider()
    }
}
