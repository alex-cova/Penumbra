import AppKit
import EditorIntelligence
import Foundation
import Penumbra

#if DEBUG || UMBRA_AUDIT_PROBE

/// The probe steps behind the `polish-gallery` scenario: put the window at a size, bring one surface
/// up the way its menu item or controller does, and hold still while the runner photographs it.
///
/// The app never captures the screen itself. `screenshot` writes the window's number to a request file
/// beside the report; `run_probe.py` runs `screencapture -l` on that one window (so nothing else on the
/// display is ever in the picture) and answers with an acknowledgement file.
extension IDEAuditProbe {
    /// Performs a gallery step, or returns nil when `step` is not one.
    static func performGallery(_ step: Step, in workspace: IDEWorkspace) async throws -> [String: Any]? {
        switch step.op {
        case "windowSize":
            return resizeWindow(step, in: workspace)
        case "uiTheme":
            workspace.preferences.uiColorSchemeID = step.name ?? IDEUIColorSchemeCatalog.defaultID
            if let editorTheme = step.text { workspace.preferences.themeID = editorTheme }
            workspace.applyPreferencesToAllHosts()
            try? await Task.sleep(for: .milliseconds(400))
            return ["ok": true, "scheme": IDEAppearance.scheme.id, "editorTheme": workspace.preferences.themeID]
        case "surface":
            return try await showSurface(step, in: workspace)
        case "screenshot":
            return await requestScreenshot(step, in: workspace)
        case "footprint":
            // Let closes, autoreleases and cache trims land before reading.
            try? await Task.sleep(for: .seconds(step.seconds ?? 2))
            return ["ok": true, "megabytes": footprintMegabytes(), "windows": NSApp.windows.count,
                    "tabs": workspace.workbench.allDocuments().count]
        case "flood":
            return await floodTerminal(step, in: workspace)
        default:
            return nil
        }
    }

    /// The memory Activity Monitor shows for the app.
    private static func footprintMegabytes() -> Double {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : -1
    }

    /// Prints `step.text` lines in the terminal and waits for the last one.
    private static func floodTerminal(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        workspace.terminal.showTerminal()
        let deadline = Date().addingTimeInterval(step.seconds ?? 120)
        while Date() < deadline, workspace.terminal.activeTerminalHost()?.isShellRunning != true {
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let host = workspace.terminal.activeTerminalHost(), host.isShellRunning else {
            return ["ok": false, "error": "the terminal shell did not start"]
        }
        let began = Date()
        // The command's own echo holds "FLOOD_%s", so only the output has the marker; it differs each time, so
        // an earlier flood still on screen is not taken for this one.
        let marker = String(UInt32.random(in: 1_000_000 ... 9_999_999))
        host.sendToShell("seq 1 \(step.text ?? "1000000"); printf 'FLOOD_%s\\n' \(marker)\r")
        while Date() < deadline {
            if host.recentText(lines: 10)?.contains("FLOOD_\(marker)") == true {
                return ["ok": true, "seconds": Date().timeIntervalSince(began)]
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ["ok": false, "error": "the last line did not arrive"]
    }

    private static func resizeWindow(_ step: Step, in workspace: IDEWorkspace) -> [String: Any] {
        guard let window = workspace.window, let width = step.width, let height = step.height else {
            return ["ok": false, "error": "windowSize needs a window, width and height"]
        }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        // Top left of the visible screen, so the largest sizes still fit.
        let origin = NSPoint(x: visible.minX, y: visible.maxY - height)
        window.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        window.layoutIfNeeded()
        let frame = window.frame
        return ["ok": abs(frame.width - width) < 1 && abs(frame.height - height) < 1,
                "width": frame.width, "height": frame.height,
                "minWidth": window.contentMinSize.width, "minHeight": window.contentMinSize.height]
    }

    /// Opens the surface named `step.name`. `step.text` is a query or a file, where one is needed.
    private static func showSurface(_ step: Step, in workspace: IDEWorkspace) async throws -> [String: Any] {
        guard let name = step.name else { return ["ok": false, "error": "surface needs a name"] }
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "sidebar":
            let tab = IDESidebarTab(rawValue: argument)
            workspace.sidebar.isSidebarVisible = true
            workspace.sidebar.showSidebarTab(tab)
        case "sidebarHidden":
            workspace.sidebar.isSidebarVisible = false
        case "bottom":
            if argument == "terminal" {
                workspace.terminal.showTerminal()
            } else {
                workspace.bottomTabs.show(IDEBottomPanelTab(argument))
            }
        case "bottomHidden":
            workspace.terminal.hideTerminal()
        case "palette":
            switch argument {
            case "findAction": workspace.palette.showCommandPalette()
            case "goToFile": workspace.palette.showQuickOpen()
            case "searchEverywhere": workspace.palette.current?.presentSearchEverywhere()
            case "recentFiles": workspace.palette.current?.presentRecentFiles()
            case "goToLine": workspace.palette.showGoToLine()
            case "structure": workspace.palette.showFileStructure()
            default: return ["ok": false, "error": "unknown palette \(argument)"]
            }
            try? await Task.sleep(for: .milliseconds(300))
            if let query = step.text, let editor = workspace.window?.firstResponder as? NSTextView, editor.isFieldEditor {
                editor.insertText(query, replacementRange: editor.selectedRange())
            }
        case "paletteHidden":
            workspace.palette.current?.dismiss()
        case "find":
            workspace.bufferFind.showFind()
        case "replace":
            workspace.bufferFind.showReplace()
        case "findHidden":
            workspace.host(for: workspace.workbench.activePaneID).textView.hideFindPanel()
        case "findInFilesHidden":
            workspace.hideFindInFiles()
        case "mode":
            switch argument {
            case "editor": workspace.mode.showEditorMode()
            case "aiChat": workspace.mode.showAIMode(tab: .chat)
            case "aiCode": workspace.mode.showAIMode(tab: .code)
            case "git": workspace.mode.showGitMode()
            case "terminal": workspace.mode.showTerminalMode()
            default: return ["ok": false, "error": "unknown mode \(argument)"]
            }
        case "agentPanel":
            workspace.agent.isPanelVisible = argument != "hidden"
        case "notifications":
            workspace.notifications.setPanelPresented(argument != "hidden")
        case "matchSystem":
            workspace.preferences.matchesSystemAppearance = argument == "on"
        case "settings":
            // The real page, not a stand-in with the same id: the page draws its title from it.
            if !argument.isEmpty {
                workspace.requestedSettingsDomain = IDEPreferencesDomain
                    .ordered(with: IDELanguageModules.preferencePanes.map(\.domain) + [.inlayHints])
                    .first { $0.id == argument }
            }
            workspace.showSettings()
            await waitForSettings()
        case "markdownPreview":
            workspace.previews.toggleMarkdown()
        case "newProject":
            workspace.showNewProject()
        case "menu":
            // "File ▸ New" style paths, so a menu item is exercised by the item itself.
            return performMenuItem(argument)
        case "closeSheet":
            workspace.dismissNewProject()
        default:
            return ["ok": false, "error": "unknown surface \(name)"]
        }
        try? await Task.sleep(for: .seconds(step.seconds ?? 0.7))
        return ["ok": true, "surface": name]
    }

    private static func waitForSettings() async {
        for _ in 0 ..< 40 where settingsWindow == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static var settingsWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.title == "Settings" }
    }

    /// Finds an item by its titles, separated by ">", and performs it as a click would.
    private static func performMenuItem(_ path: String) -> [String: Any] {
        var menu = NSApp.mainMenu
        let titles = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }
        for (index, title) in titles.enumerated() {
            menu?.update()
            guard let position = menu?.items.firstIndex(where: { $0.title == title }) else {
                return ["ok": false, "error": "no menu item \(title) in \(path)",
                        "items": menu?.items.map(\.title) ?? []]
            }
            if index == titles.count - 1 {
                let enabled = menu?.items[position].isEnabled ?? false
                if enabled { menu?.performActionForItem(at: position) }
                return ["ok": enabled, "enabled": enabled]
            }
            menu = menu?.items[position].submenu
        }
        return ["ok": false, "error": "empty menu path"]
    }

    /// Asks the runner for a picture of the window (or, with `action: settings`, the Settings window) and
    /// waits until it says the file is written.
    private static func requestScreenshot(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let target = step.action == "settings" ? settingsWindow : (workspace.window?.attachedSheet ?? workspace.window)
        guard let window = target, let name = step.name,
              let root = ProcessInfo.processInfo.environment["UMBRA_AUDIT_PROBE_ROOT"] else {
            return ["ok": false, "error": "no window to photograph"]
        }
        window.displayIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(150))
        let folder = URL(fileURLWithPath: root).appendingPathComponent("shots")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = folder.appendingPathComponent("\(name).request")
        let done = folder.appendingPathComponent("\(name).done")
        do {
            try Data("\(window.windowNumber)".utf8).write(to: request, options: .atomic)
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        for _ in 0 ..< 200 {
            if FileManager.default.fileExists(atPath: done.path) {
                return ["ok": true, "name": name, "width": window.frame.width, "height": window.frame.height]
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return ["ok": false, "error": "the runner did not photograph \(name)"]
    }
}

#endif
