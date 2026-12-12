import EditorIntelligence
import Foundation
import Observation

/// What the Find and Replace in Files drawer shows and asks: the query and its toggles, the file mask
/// and scope, the hits and the status line. Session-only, one per window. Running a search or a
/// replacement needs the window's editors and project, so those are in `IDEWorkspace+FindInFiles.swift`.
@MainActor
@Observable
final class IDEFindInFilesModel {
    var isVisible = false
    var query = ""
    var replacement = ""
    var isCaseSensitive = false
    var matchesWholeWord = false
    var usesRegex = false
    /// File mask (`*.java, !*Test.java`) and scope; session-only, like the toggles.
    var mask = ""
    var scope = IDEFindInFilesScope.project
    /// Whether the drawer shows its replacement row (⇧⌘R opens it that way).
    var isReplaceVisible = false
    var hits: [ProjectSearchResult] = []
    /// The keyboard-selected hit, kept by identity across a re-run that still contains it.
    var selectedHitID: String?
    var status = ""
    /// The find or replace pass in flight. A newer one cancels it, so the scan stops instead of
    /// finishing and having its hits ignored; so does a change of project.
    @ObservationIgnored var searchTask: Task<Void, Never>?
    /// Bumped whenever a search or replacement preview is started or invalidated.
    private(set) var searchGeneration: UInt64 = 0
    /// Bumped when results or a failure land, even if the hit identities did not change.
    private(set) var resultsVersion: UInt64 = 0
    /// Searches whose work stopped because a newer search or a project change cancelled them.
    private(set) var cancelledSearches = 0
    /// Set when Return starts a search; the drawer consumes it when results land so the list can take focus.
    var wantsResultsFocus = false
    /// Set when Escape from the editor should land on the query field.
    var wantsQueryFocus = false
    /// True after a hit was opened from the drawer, until the drawer takes the keyboard back, a new
    /// search starts or the drawer closes. Only then does Escape in the editor return to the drawer;
    /// otherwise (the user clicked into the editor on their own) it is left to the editor.
    var editorEscapeReturnsToDrawer = false
    /// Bumped when the editor asks the drawer to take the keyboard, so a second Escape still
    /// fires after the first request was consumed.
    private(set) var focusGeneration: UInt64 = 0

    /// The query the drawer's field and option toggles describe.
    var searchQuery: WorkspaceSearchQuery {
        WorkspaceSearchQuery(
            text: query,
            isCaseSensitive: isCaseSensitive,
            matchWholeWord: matchesWholeWord,
            useRegularExpression: usesRegex
        )
    }

    /// Why the mask cannot be used, or nil when it is fine.
    var maskProblem: String? {
        let invalid = FileMask(mask).invalidPatterns
        return invalid.isEmpty ? nil : "Invalid file mask: \(invalid.joined(separator: ", "))"
    }

    /// What the mask and scope describe, for both Find and Replace so they see the same files.
    /// `openFilePaths` and `changedFilePaths` are the window's open editors and git changes, which the
    /// two file-list scopes narrow to.
    /// `excludedFolders` (relative to `root`) apply to the project and folder scopes. Open and changed
    /// files were asked for by name, and so was a folder that is itself excluded.
    func filter(
        openFilePaths: Set<String>,
        changedFilePaths: [String],
        excludedFolders: Set<String> = [],
        root: URL? = nil
    ) -> ProjectSearchFilter {
        let mask = FileMask(mask)
        switch scope {
        case .project:
            return ProjectSearchFilter(mask: mask, excludedDirectories: excludedFolders)
        case .directory(let url):
            let scoped = root.flatMap { IDEExcludedFolderStore.relativePath(of: url, in: $0) } ?? ""
            let excluded = excludedFolders.filter { scoped != $0 && !scoped.hasPrefix($0 + "/") }
            return ProjectSearchFilter(mask: mask, directory: url, excludedDirectories: excluded)
        case .openFiles:
            return ProjectSearchFilter(mask: mask, onlyFiles: Set(openFilePaths.map { URL(fileURLWithPath: $0) }))
        case .changedFiles:
            return ProjectSearchFilter(mask: mask, onlyFiles: Set(changedFilePaths.map { URL(fileURLWithPath: $0) }))
        }
    }

    func scopeDescription(for filter: ProjectSearchFilter) -> String {
        var parts: [String] = []
        if !filter.mask.isEmpty { parts.append("files matching \(filter.mask.text.trimmingCharacters(in: .whitespaces))") }
        switch scope {
        case .project: break
        case .directory(let url): parts.append("the folder \(url.lastPathComponent)")
        case .openFiles: parts.append("open files")
        case .changedFiles: parts.append("files changed in git")
        }
        return parts.joined(separator: " in ")
    }

    /// A scope folder that is no longer inside the project (another folder was opened) falls back to the project.
    func resetStaleScope(root: URL) {
        guard case .directory(let url) = scope else { return }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path != rootPath, !path.hasPrefix(rootPath + "/") { scope = .project }
    }

    /// Shows the drawer, with a hint in the status line the first time.
    func show(hasProject: Bool) {
        isVisible = true
        if status.isEmpty {
            status = hasProject ? "Enter a query and press Return" : "Open a folder to search the project"
        }
    }

    /// A search task observed cancellation and did not publish.
    func noteCancelledSearch() { cancelledSearches += 1 }

    /// Starts a search and returns the generation the matching `setResults` / `fail` must carry.
    @discardableResult
    func beginSearch(status: String = "Searching…") -> UInt64 {
        searchGeneration += 1
        editorEscapeReturnsToDrawer = false
        self.status = status
        return searchGeneration
    }

    func projectDidChange(root: URL?) {
        searchTask?.cancel()
        searchGeneration += 1
        editorEscapeReturnsToDrawer = false
        fail(root == nil ? "Open a folder to search the project" : "")
        if let root { resetStaleScope(root: root) }
    }

    var selectedHit: ProjectSearchResult? {
        guard let selectedHitID else { return nil }
        return hits.first { $0.id == selectedHitID }
    }

    /// Escape from the editor while this drawer is showing: the selected hit's list, or the query.
    @discardableResult
    func requestFocusFromEditor() -> Bool {
        guard isVisible, editorEscapeReturnsToDrawer else { return false }
        editorEscapeReturnsToDrawer = false
        if selectedHitID != nil {
            wantsQueryFocus = false
            wantsResultsFocus = true
        } else {
            wantsResultsFocus = false
            wantsQueryFocus = true
        }
        focusGeneration += 1
        return true
    }

    /// Moves the keyboard selection by `delta` hits. With none selected, down picks the first and
    /// up the last. Returns whether a hit is now selected.
    @discardableResult
    func moveSelection(_ delta: Int) -> Bool {
        guard !hits.isEmpty else { return false }
        let current = selectedHitID.flatMap { id in hits.firstIndex { $0.id == id } }
        let next: Int
        if let current {
            next = min(max(current + delta, 0), hits.count - 1)
        } else {
            next = delta > 0 ? 0 : hits.count - 1
        }
        selectedHitID = hits[next].id
        return true
    }

    func setResults(_ results: [ProjectSearchResult], generation: UInt64? = nil) {
        if let generation, generation != searchGeneration { return }
        hits = results
        clampSelection()
        resultsVersion += 1
        if results.isEmpty { wantsResultsFocus = false }
        switch results.count {
        case 0: status = "No results"
        case 1: status = "1 result"
        default: status = "\(results.count) results"
        }
    }

    /// Clears the hits and says why there is nothing to show.
    func fail(_ message: String, generation: UInt64? = nil) {
        if let generation, generation != searchGeneration { return }
        hits = []
        selectedHitID = nil
        wantsResultsFocus = false
        wantsQueryFocus = false
        resultsVersion += 1
        status = message
    }

    /// Keeps the current selection when that hit is still in `hits`; otherwise selects the first.
    private func clampSelection() {
        if let selectedHitID, hits.contains(where: { $0.id == selectedHitID }) { return }
        selectedHitID = hits.first?.id
    }
}
