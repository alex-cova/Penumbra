import Foundation
import Penumbra

/// What the recent lists ask of the window.
@MainActor
protocol IDERecentsHost: IDEEditorAccess {
    func openRecentDocument(_ url: URL)
    func openRecentFolder(_ url: URL)
    /// Closes the tabs on `path` that have no unsaved changes.
    func closeCleanTabs(atPath path: String)
    func saveSession()
}

/// Recent files, recently edited files, recent projects and recent caret locations. The lists
/// themselves are shared by every window (`IDEAppState`), so what one window opens shows in all.
@MainActor
final class IDERecentsController {
    weak var host: (any IDERecentsHost)?

    private let appState: IDEAppState
    private let workbench: EditorWorkbench

    init(workbench: EditorWorkbench, appState: IDEAppState = .shared) {
        self.workbench = workbench
        self.appState = appState
    }

    func attach(host: any IDERecentsHost) {
        self.host = host
    }

    // MARK: - Lists

    var files: [URL] { appState.recentFiles }

    /// Files edited in the editor, most recent first: the ⌘E "Show edited only" list (IntelliJ's
    /// recently edited files, not git's).
    var editedFiles: [URL] { appState.recentlyEditedFiles }

    var projects: [URL] { appState.recentProjects }

    func recordFile(_ url: URL) {
        appState.recentFiles = Self.promoting(url, in: appState.recentFiles, limit: 15)
    }

    /// Moves the active document to the front of the recently edited list. Runs per keystroke,
    /// so it returns early when the file already leads the list.
    func recordEdited() {
        guard let url = workbench.activePane.selectedDocument?.url, editedFiles.first != url else {
            return
        }
        appState.recentlyEditedFiles = Self.promoting(url, in: appState.recentlyEditedFiles, limit: 30)
    }

    func recordProject(_ url: URL) {
        let standardized = url.standardizedFileURL
        var projects = appState.recentProjects
        projects.removeAll { $0.standardizedFileURL == standardized }
        appState.recentProjects = Array(([standardized] + projects).prefix(15))
    }

    private static func promoting(_ url: URL, in list: [URL], limit: Int) -> [URL] {
        Array(([url] + list.filter { $0 != url }).prefix(limit))
    }

    /// A rename or move in the Explorer: the lists follow.
    func retarget(_ transform: (URL) -> URL) {
        appState.recentFiles = appState.recentFiles.map(transform)
        appState.recentlyEditedFiles = appState.recentlyEditedFiles.map(transform)
    }

    // MARK: - Opening and forgetting

    func openFile(_ url: URL) {
        host?.openRecentDocument(url)
    }

    func openProject(_ url: URL) {
        host?.openRecentFolder(url)
    }

    func removeFile(_ url: URL) {
        appState.recentFiles.removeAll { $0 == url }
        appState.recentlyEditedFiles.removeAll { $0 == url }
        host?.saveSession()
    }

    /// ⌫ in Recent Files: forgets the file and closes its tabs. A tab with unsaved changes stays
    /// open, since closing one discards the edits without asking.
    func forgetFile(_ url: URL) {
        removeFile(url)
        host?.closeCleanTabs(atPath: url.standardizedFileURL.path)
    }

    func removeProject(_ url: URL) {
        let standardized = url.standardizedFileURL
        appState.recentProjects.removeAll { $0.standardizedFileURL == standardized }
        host?.saveSession()
    }

    // MARK: - Palette

    /// Orders the palette's recent files: the window's open documents first, then the
    /// global closed recents scoped to the open project. The closed list is shared by every
    /// window, so without the project filter Search Everywhere's All tab lists files from
    /// other projects. Open documents belong to the window and are always kept.
    nonisolated static func paletteFiles(open: [URL], closed: [URL], root: URL?) -> [URL] {
        var seen = Set<URL>()
        var ordered: [URL] = []
        ordered.reserveCapacity(open.count + closed.count)
        for url in open {
            guard seen.insert(url).inserted else { continue }
            ordered.append(url)
        }
        guard let root else {
            for url in closed where seen.insert(url).inserted {
                ordered.append(url)
            }
            return ordered
        }
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        for url in closed {
            guard seen.insert(url).inserted else { continue }
            let path = url.standardizedFileURL.path
            guard path == rootPath || path.hasPrefix(prefix) else { continue }
            ordered.append(url)
        }
        return ordered
    }

    /// Caret positions from a navigation history list, in the order given. Line text comes from an
    /// editor currently showing the file; other rows go without it.
    func locationEntries(from entries: [NavigationEntry]) -> [PaletteLocationEntry] {
        var textViews: [URL: TextView] = [:]
        for editor in host?.visibleEditors ?? [] {
            guard let url = editor.url else { continue }
            textViews[url.standardizedFileURL] = editor.textView
        }
        return entries.compactMap { entry in
            guard let url = entry.url else {
                return nil
            }
            let line = entry.location.lineNumber
            let text = textViews[url.standardizedFileURL].flatMap { Self.lineText(line, in: $0) }
            return PaletteLocationEntry(url: url, line: line + 1, column: entry.location.column + 1, lineText: text)
        }
    }

    /// Back-stack caret positions (⌘[ history), newest first.
    func backLocationEntries() -> [PaletteLocationEntry] {
        locationEntries(from: workbench.navigationHistory.backEntries.reversed())
    }

    /// Edit positions, newest first.
    func editLocationEntries() -> [PaletteLocationEntry] {
        locationEntries(from: workbench.navigationHistory.editEntries.reversed())
    }

    /// The text of zero-based `line`, capped so a minified file's line stays cheap to read.
    private static func lineText(_ line: Int, in textView: TextView) -> String? {
        guard let start = textView.location(at: TextLocation(lineNumber: line, column: 0)),
              let next = textView.location(at: TextLocation(lineNumber: line + 1, column: 0)) else { return nil }
        let length = min(max(next - start, 0), 240)
        return textView.text(in: NSRange(location: start, length: length))?
            .trimmingCharacters(in: .newlines)
    }
}
