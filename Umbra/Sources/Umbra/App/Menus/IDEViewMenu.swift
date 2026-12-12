import AppKit
import Penumbra
import SwiftUI

/// The View menu: tool windows, window modes, appearance, documentation, local history and the editor's
/// display options. Editor splits, tabs and the terminal are in Window; the agent chats in Tools.
struct IDEViewMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    /// A binding that reaches the workspace when read or written, instead of capturing it. With the
    /// window gone it reads false and ignores writes.
    private func binding(_ keyPath: KeyPath<IDEWorkspace, Binding<Bool>>) -> Binding<Bool> {
        Binding(
            get: { workspace?[keyPath: keyPath].wrappedValue ?? false },
            set: { workspace?[keyPath: keyPath].wrappedValue = $0 }
        )
    }

    var body: some View {
        Menu("Tool Windows") {
            Button("Toggle Sidebar", systemImage: "sidebar.leading", action: { workspace?.sidebar.toggleSidebar() })
                .menuShortcut(.toggleSidebar, in: preset)
            Button("Toggle Structure", systemImage: "list.bullet.indent", action: { workspace?.toggleStructureSidebar() })
                .menuShortcut(.toggleStructure, in: preset)
            Button("Toggle Breakpoints", systemImage: "circle.fill") {
                workspace?.sidebar.toggleSidebarTab(.breakpoints)
            }
            Button("Toggle \(workspace?.projectSystems.active?.displayName ?? "Project") Sidebar", systemImage: "sidebar.trailing", action: { workspace?.sidebar.toggleProjectSidebar() })
                .disabled(workspace?.projectSystems.active == nil)
            Button("Toggle Agent", systemImage: "sparkles", action: { workspace?.agentEntry.togglePanel() })
                .disabled(!(workspace?.hasOpenProject ?? false))
            Divider()
            Button("Toggle Terminal", systemImage: "terminal", action: { workspace?.terminal.toggleTerminal() })
                .menuShortcut(.toggleTerminal, in: preset)
            Button("Toggle Debug", systemImage: "ladybug", action: { workspace?.toggleDebugToolWindow() })
                .menuShortcut(.toggleDebugTool, in: preset)
                .disabled(!(workspace?.bottomTabs.isAvailable(.debug) ?? false))
            Button("Toggle Problems", systemImage: "exclamationmark.triangle", action: { workspace?.toggleProblems() })
                .menuShortcut(.toggleProblems, in: preset)
            Button("Toggle Changes", systemImage: "arrow.triangle.branch", action: { workspace?.toggleSourceControl() })
                .disabled(!(workspace?.bottomTabs.isAvailable(.sourceControl) ?? false))
                .menuShortcut(.toggleSourceControl, in: preset)
            Divider()
            Button("Hide All Tool Windows", systemImage: "rectangle.compress.vertical", action: { workspace?.sidebar.toggleAllToolWindows() })
                .menuShortcut(.hideAllToolWindows, in: preset)
        }
        Button(workspace?.mode.isAIMode == true ? "Back to the Editor" : "AI Mode", systemImage: "bubbles.and.sparkles", action: { workspace?.mode.toggleAIMode() })
            .keyboardShortcut("i", modifiers: [.command, .control])
            .disabled(workspace == nil)
        Button(workspace?.mode.isTerminalMode == true ? "Back to the Editor" : "Terminal Mode", systemImage: "terminal", action: { workspace?.mode.toggleTerminalMode() })
            .keyboardShortcut("t", modifiers: [.command, .control])
            .disabled(workspace == nil)
        Button("AI Mode: Changes, Plan and Browser", systemImage: "sidebar.right", action: { workspace?.mode.toggleAIInspector() })
            .disabled(workspace == nil)
        Menu("Appearance") {
            Button("Zoom In", systemImage: "plus.magnifyingglass", action: { workspace?.zoomIn() })
                .menuShortcut(.zoomIn, in: preset)
            Button("Zoom Out", systemImage: "minus.magnifyingglass", action: { workspace?.zoomOut() })
                .menuShortcut(.zoomOut, in: preset)
            Button("Actual Size", systemImage: "1.magnifyingglass", action: { workspace?.resetZoom() })
                .menuShortcut(.resetZoom, in: preset)
                .disabled(IDEPreferences.shared.zoomPercent == 100)
            Divider()
            Toggle("Typewriter Scrolling", isOn: binding(\.isTypewriterScrollingEnabledBinding))
            Toggle("Distraction Free", isOn: binding(\.isDistractionFreeModeEnabledBinding))
            Toggle("Focus Mode", isOn: binding(\.isFocusModeEnabledBinding))
            Toggle("Fade Toolbars in Focus Mode", isOn: binding(\.isFocusModeToolbarFadeEnabledBinding))
            Toggle("Use Metal Renderer", isOn: binding(\.isMetalRenderingEnabledBinding))
        }
        Divider()
        Button("Quick Documentation") { workspace?.performEditorAction(.quickDocumentation) }
        Button("Parameter Info", action: { workspace?.showParameterInfo() })
            .menuShortcut(.parameterInfo, in: preset)
        Button("Error Description") { workspace?.performEditorAction(.showErrorDescription) }
        Divider()
        Button("Recent Files") { workspace?.performEditorAction(.recentFiles) }
        Button("Recent Changes", action: { workspace?.showLocalHistory(project: true) })
            .menuShortcut(.recentChanges, in: preset)
            .disabled(!(workspace?.hasOpenProject ?? false))
        Button("Show Local History", systemImage: "clock.arrow.circlepath", action: { workspace?.showLocalHistory() })
            .disabled(!(workspace?.hasOpenProject ?? false))
        Button("Put Label on This Version…", action: { workspace?.putLocalHistoryLabel() })
            .disabled(!(workspace?.hasOpenProject ?? false))
        Button("Compare with Clipboard", action: { workspace?.diffs.compareActiveFileWithClipboard() })
        Divider()
        Menu("Active Editor") {
            Toggle("Line Numbers", isOn: binding(\.showLineNumbersBinding))
            Toggle("Code Folding", isOn: binding(\.isLineFoldingEnabledBinding))
            Toggle("Word Wrap", isOn: binding(\.wrapLinesBinding))
            Toggle("Minimap", isOn: binding(\.showMinimapBinding))
            Toggle("Scrollbars", isOn: binding(\.showScrollbarsBinding))
            Divider()
            Button("Toggle Method Separators") { workspace?.performEditorAction(.toggleMethodSeparators) }
            Button("Toggle Inlay Hints") { workspace?.performEditorAction(.toggleInlayHints) }
            Divider()
            Menu("Syntax") {
                ForEach(IDELanguageSupport.selectableSyntaxes) { option in
                    Button(option.displayName) {
                        workspace?.setLanguage(identifier: option.id)
                    }
                    .disabled(!(workspace?.canChangeActiveLanguage ?? false))
                }
            }
            .disabled(!(workspace?.canChangeActiveLanguage ?? false))
        }
        Divider()
        Button("Reveal Active File in Explorer", systemImage: "scope", action: { workspace?.revealActiveFileInExplorer() })
            .menuShortcut(.revealActiveFile, in: preset)
        // The language modules' items: the preview of a Markdown, JSON or CSV file, Run Markdown with Agent,
        // the hex editor's.
        IDEMenuContributions(menu: .view, ref: ref, leadingDivider: false)
    }
}
