import EditorIntelligence
import Foundation
import JavaIntelligence

/// Search Structurally and Replace Structurally: the parts that need the window's project and editors. The dialog's
/// state is `IDEStructuralSearchModel`, the matching is `JavaStructuralSearch`.
extension IDEWorkspace {
    /// Opens the dialog, with the editor's selection as the pattern when there is one.
    func showStructuralSearch(replace: Bool = false) {
        let model = structuralSearch
        model.isReplacing = replace
        let textView = host(for: workbench.activePaneID).textView
        let range = textView.selectedRange
        if range.length > 0, range.length <= 2_000, let selected = textView.text(in: range),
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.pattern = selected
        }
        model.status = ""
        model.isPresented = true
    }

    func dismissStructuralSearch() {
        structuralSearch.cancel()
        structuralSearch.isPresented = false
        focusActiveEditor()
    }

    /// The `.java` files the scope names, as the Explorer sees the project: what git ignores is left out.
    private func structuralSearchFiles(scope: IDEStructuralSearchModel.Scope) async -> [URL] {
        switch scope {
        case .currentFile:
            return workbench.activePane.selectedDocument?.url.map { [$0.standardizedFileURL] } ?? []
        case .openFiles:
            return workbench.allDocuments().compactMap(\.url).filter { $0.pathExtension == "java" }.map(\.standardizedFileURL)
        case .project:
            guard let root = project.rootURL?.standardizedFileURL else { return [] }
            let visible = await IDEGitVisibleFiles.relativePaths(under: root)
            return await Task.detached(priority: .userInitiated) {
                let skipped: Set<String> = ["build", "target", "out", "node_modules", ".gradle"]
                return JavaStructuralSearch.javaFiles(under: [root]).filter { url in
                    let prefix = root.path + "/"
                    guard url.path.hasPrefix(prefix) else { return true }
                    let relative = String(url.path.dropFirst(prefix.count))
                    if let visible { return visible.contains(relative) }
                    return Set(relative.split(separator: "/").dropLast().map(String.init)).isDisjoint(with: skipped)
                }
            }.value
        }
    }

    private func structuralMatches(model: IDEStructuralSearchModel) async throws -> JavaStructuralSearch.Result {
        let query = model.query
        let unsaved = agentUnsavedBuffers()
        let files = await structuralSearchFiles(scope: model.scope)
        guard !files.isEmpty else {
            throw JavaStructuralError.invalidPattern(project.rootURL == nil && model.scope == .project ? "Open a folder to search its files." : "There are no Java files to search.")
        }
        return try await JavaStructuralSearch.search(query, in: files, textProvider: { unsaved[$0.standardizedFileURL.path] })
    }

    /// Runs the search and lists the matches in the Usages tab.
    func runStructuralSearch() {
        let model = structuralSearch
        guard model.canSearch else { return }
        model.begin("Searching…")
        model.task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await structuralMatches(model: model)
                guard !Task.isCancelled else { return }
                let files = Set(result.matches.map(\.url)).count
                if result.matches.isEmpty {
                    model.finish("No matches in \(result.filesSearched) file\(result.filesSearched == 1 ? "" : "s").")
                    return
                }
                usages.show(result.matches.map(Self.structuralLocation))
                bottomTabs.show(.usages)
                model.finish("\(result.matches.count) match\(result.matches.count == 1 ? "" : "es") in \(files) file\(files == 1 ? "" : "s")"
                    + (result.isTruncated ? " (stopped at the limit)" : "") + ".")
                dismissStructuralSearch()
            } catch {
                model.finish(error.localizedDescription)
            }
        }
    }

    /// Finds the matches, writes the replacement over each in a plan, and shows the plan for review.
    func replaceStructurally() {
        let model = structuralSearch
        guard model.canReplace else { return }
        model.begin("Preparing the replacement…")
        let unsaved = agentUnsavedBuffers()
        model.task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await structuralMatches(model: model)
                guard !Task.isCancelled else { return }
                let plan = try await JavaStructuralSearch.replacementPlan(
                    for: result.matches, query: model.query, textProvider: { unsaved[$0.standardizedFileURL.path] }
                )
                guard !plan.entries.isEmpty else {
                    model.finish(result.matches.isEmpty ? "No matches to replace." : "The replacement changes nothing.")
                    return
                }
                model.finish("")
                dismissStructuralSearch()
                // The search sheet must be gone before the preview can take its place.
                try? await Task.sleep(for: .milliseconds(150))
                presentWorkspaceEditPreview(plan, style: .diff) { [weak self] edit in
                    guard let self else { return WorkspaceEditApplyResult() }
                    return await self.historyRecordingApplier(named: "Structural Replace").apply(edit)
                }
            } catch {
                model.finish(error.localizedDescription)
            }
        }
    }

    private static func structuralLocation(for match: JavaStructuralMatch) -> Location {
        let start = TextPosition(line: match.line, column: match.column, utf16Offset: match.utf16Range.location)
        let end = TextPosition(
            line: match.line, column: match.column + match.utf16Range.length, utf16Offset: match.utf16Range.location + match.utf16Range.length
        )
        let lineLength = (match.lineText as NSString).length
        let shown = max(0, min(match.utf16Range.length, lineLength - match.column))
        return Location(
            documentID: DocumentID(), url: match.url, range: EditorIntelligence.TextRange(start: start, end: end),
            displayName: "\(match.url.lastPathComponent):\(match.line + 1)",
            usage: Location.UsageInfo(
                kindLabel: "match", isAmbiguous: false, lineText: match.lineText,
                matchRange: NSRange(location: min(match.column, lineLength), length: shown), line: match.line
            )
        )
    }
}
