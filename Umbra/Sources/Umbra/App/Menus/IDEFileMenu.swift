import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI

/// The File menu's windows, documents, folders and recents. New Window, Open Folder… and Open Recent
/// work with no window focused (they route to a window, or open a new one); the rest need one.
struct IDEFileMenu: View {
    let ref: IDEWorkspaceRef?
    /// Opens a new window. A closure because the open-window action comes from the `Commands` environment.
    let openNewWindow: () -> Void
    @FocusedValue(\.ideSettingsWindow) private var settingsWindow

    private var workspace: IDEWorkspace? { ref?.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }
    private var origin: IDEOpenOrigin { workspace.map { .window($0.windowID) } ?? .external }

    var body: some View {
        Button("New File", systemImage: "doc.badge.plus") { workspace?.newFile() }
            .menuShortcut(.newFile, in: preset)
            .disabled(workspace == nil)
        Button("New Project…", systemImage: "shippingbox") { workspace?.showNewProject() }
            .disabled(workspace == nil)
        Button("New Window", systemImage: "macwindow.badge.plus") { openNewWindow() }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        Button("New Window Tab", systemImage: "plus.rectangle.on.rectangle") {
            IDEWindowRegistry.shared.openNewTab()
        }
        Divider()
        Button("Open…", systemImage: "folder") { workspace?.openFile() }
            .menuShortcut(.openFile, in: preset)
            .disabled(workspace == nil)
        Button("Open Folder…", systemImage: "folder.badge.plus") {
            IDEWindowRegistry.shared.chooseFolder(from: origin)
        }
        .menuShortcut(.openFolder, in: preset)
        Button("Clone Repository…", systemImage: "arrow.down.circle") { workspace?.promptClone() }
            .disabled(workspace == nil)
        Button("Clone from GitHub…", systemImage: "arrow.down.circle.dotted") { workspace?.browseGitHub() }
            .disabled(workspace == nil)
        IDEOpenRecentMenu(origin: origin)
        Button("Close Project", systemImage: "folder.badge.minus") { workspace?.closeFolder() }
            .disabled(!(workspace?.hasOpenProject ?? false))
        if let ref {
            // The Project JDK, for a Java file or a Gradle project.
            IDEMenuContributions(menu: .file, ref: ref)
        }
        Divider()
        Button("Save", systemImage: "square.and.arrow.down") {
            Task { await workspace?.saveActiveDocument() }
        }
        .menuShortcut(.save, in: preset)
        .disabled(workspace == nil)
        Button("Save All", systemImage: "square.and.arrow.down.on.square.fill") {
            Task { await workspace?.saveAllDocuments(namingActive: preset == .intelliJ) }
        }
        .menuShortcut(.saveAll, in: preset)
        .disabled(workspace == nil)
        Button("Save As…", systemImage: "square.and.arrow.down.on.square") {
            Task { await workspace?.saveActiveDocumentAs() }
        }
        .menuShortcut(.saveAs, in: preset)
        .disabled(workspace == nil)
        Divider()
        Button("Reload from Disk", systemImage: "arrow.clockwise") { workspace?.reloadActiveFromDisk() }
            .disabled(workspace == nil)
        Button("Reload All from Disk", systemImage: "arrow.triangle.2.circlepath") {
            Task { await workspace?.reloadAllFromDisk() }
        }
        .menuShortcut(.reloadAllFromDisk, in: preset)
        .disabled(workspace == nil)
        Divider()
        if settingsWindow == true {
            Button("Close Window", systemImage: "xmark") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: .command)
        } else {
            Button("Close Tab", systemImage: "xmark") { workspace?.requestCloseActiveTab() }
                .menuShortcut(.closeTab, in: preset)
                .disabled(workspace == nil)
        }
    }
}

/// Open Recent, from the shared recent lists, so it lists the same entries in every window and with
/// none open. It holds the window's id, not the workspace: SwiftUI keeps this menu's content
/// closures after the window closes, and a captured workspace would stay alive with them.
private struct IDEOpenRecentMenu: View {
    let origin: IDEOpenOrigin

    private var appState: IDEAppState { IDEAppState.shared }

    private func titled(_ urls: [URL]) -> [(url: URL, title: String)] {
        zip(urls, IDERecentTitle.titles(for: urls)).map { (url: $0, title: $1) }
    }

    var body: some View {
        if !appState.recentProjects.isEmpty || !appState.recentFiles.isEmpty {
            Menu("Open Recent") {
                if !appState.recentProjects.isEmpty {
                    ForEach(titled(appState.recentProjects), id: \.url.path) { url, title in
                        Button(title, systemImage: "folder") {
                            IDEWindowRegistry.shared.open(urls: [url], origin: origin)
                        }
                    }
                    if !appState.recentFiles.isEmpty {
                        Divider()
                    }
                }
                ForEach(titled(appState.recentFiles), id: \.url.path) { url, title in
                    Button(title, systemImage: "doc") {
                        if case .window(let id) = origin,
                           let target = IDEWindowRegistry.shared.workspace(withID: id) {
                            target.recents.openFile(url)
                        } else {
                            IDEWindowRegistry.shared.open(urls: [url])
                        }
                    }
                }
            }
        }
    }
}

/// The Project JDK submenu. Built from the handle so the menu holds no workspace of its own; the
/// content needs one in the environment while it is shown.
struct IDEJDKMenuFromRef: View {
    let ref: IDEWorkspaceRef

    var body: some View {
        // The workspace is read while the body is evaluated and handed to the environment only;
        // the body holds no closure that keeps it.
        if let workspace = ref.workspace {
            IDEJDKMenuContent()
                .environment(workspace)
        }
    }
}
