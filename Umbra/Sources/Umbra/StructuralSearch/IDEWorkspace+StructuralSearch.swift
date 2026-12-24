import EditorIntelligence
import Foundation
import JavaIntelligence
import SwiftIntelligence

/// Search Structurally and Replace Structurally: the parts that need the window's project and editors. The dialog's
/// state is `IDEStructuralSearchModel`, the matching is `JavaStructuralSearch`.
extension IDEWorkspace {
    /// Opens the dialog, with the editor's selection as the pattern when there is one.
    func showStructuralSearch(replace: Bool = false) {
        let model = structuralSearch
        model.isReplacing = replace
        // The file in front decides the language; anything else leaves the last choice.
        switch workbench.activePane.selectedDocument?.url?.pathExtension {
        case "swift": model.language = .swift
        case "java": model.language = .java
        default: break
        }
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
        closeStructuralSearch()
        focusActiveEditor()
    }

    /// Closes the sheet and leaves the keyboard to whatever the caller shows next.
    private func closeStructuralSearch() {
        structuralSearch.cancel()
        structuralSearch.isPresented = false
    }

    /// The files of the dialog's language that the scope names, as the Explorer sees the project: what git ignores is left out.
    private func structuralSearchFiles(
        scope: IDEStructuralSearchModel.Scope, language: IDEStructuralSearchModel.Language
    ) async -> [URL] {
        let fileExtension = language.fileExtension
        switch scope {
        case .currentFile:
            return workbench.activePane.selectedDocument?.url.map { [$0.standardizedFileURL] } ?? []
        case .openFiles:
            return workbench.allDocuments().compactMap(\.url).filter { $0.pathExtension == fileExtension }.map(\.standardizedFileURL)
        case .project:
            guard let root = project.rootURL?.standardizedFileURL else { return [] }
            let visible = await IDEGitVisibleFiles.relativePaths(under: root)
            return await Task.detached(priority: .userInitiated) {
                let skipped: Set<String> = ["build", "target", "out", "node_modules", ".gradle", ".build", "DerivedData", "Pods"]
                return JavaStructuralSearch.files(withExtension: fileExtension, under: [root]).filter { url in
                    let prefix = root.path + "/"
                    guard url.path.hasPrefix(prefix) else { return true }
                    let relative = String(url.path.dropFirst(prefix.count))
                    if let visible { return visible.contains(relative) }
                    return Set(relative.split(separator: "/").dropLast().map(String.init)).isDisjoint(with: skipped)
                }
            }.value
        }
    }

    /// A match of either language, as the Usages tab and the preview need it.
    private struct StructuralFound {
        var locations: [Location]
        var count: Int
        var files: Int
        var filesSearched: Int
        var isTruncated: Bool
        var plan: @Sendable () async throws -> WorkspaceEditPlan
    }

    private func structuralMatches(model: IDEStructuralSearchModel) async throws -> StructuralFound {
        let language = model.language
        let query = model.query
        let swiftQuery = model.swiftQuery
        let unsaved = unsavedBuffers()
        let text: @Sendable (URL) async -> String? = { unsaved[$0.standardizedFileURL.path] }
        let files = await structuralSearchFiles(scope: model.scope, language: language)
        guard !files.isEmpty else {
            throw JavaStructuralError.invalidPattern(project.rootURL == nil && model.scope == .project
                ? "Open a folder to search its files." : "There are no \(language.rawValue) files to search.")
        }
        switch language {
        case .java:
            let result = try await JavaStructuralSearch.search(query, in: files, textProvider: text)
            return StructuralFound(
                locations: result.matches.map {
                    Self.structuralLocation(url: $0.url, line: $0.line, column: $0.column, range: $0.utf16Range, lineText: $0.lineText)
                },
                count: result.matches.count, files: Set(result.matches.map(\.url)).count,
                filesSearched: result.filesSearched, isTruncated: result.isTruncated,
                plan: { try await JavaStructuralSearch.replacementPlan(for: result.matches, query: query, textProvider: text) })
        case .swift:
            let result = try await SwiftStructuralSearch.search(swiftQuery, in: files, textProvider: text)
            return StructuralFound(
                locations: result.matches.map {
                    Self.structuralLocation(url: $0.url, line: $0.line, column: $0.column, range: $0.utf16Range, lineText: $0.lineText)
                },
                count: result.matches.count, files: Set(result.matches.map(\.url)).count,
                filesSearched: result.filesSearched, isTruncated: result.isTruncated,
                plan: { try await SwiftStructuralSearch.replacementPlan(for: result.matches, query: swiftQuery, textProvider: text) })
        }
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
                if result.count == 0 {
                    model.finish("No matches in \(result.filesSearched) file\(result.filesSearched == 1 ? "" : "s").")
                    return
                }
                usages.show(result.locations)
                model.finish("\(result.count) match\(result.count == 1 ? "" : "es") in \(result.files) file\(result.files == 1 ? "" : "s")"
                    + (result.isTruncated ? " (stopped at the limit)" : "") + ".")
                closeStructuralSearch()
                bottomTabs.showAndFocus(.usages)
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
        model.task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await structuralMatches(model: model)
                guard !Task.isCancelled else { return }
                let plan = try await result.plan()
                guard !plan.entries.isEmpty else {
                    model.finish(result.count == 0 ? "No matches to replace." : "The replacement changes nothing.")
                    return
                }
                model.finish("")
                dismissStructuralSearch()
                // The search sheet must be gone before the preview can take its place.
                try? await Task.sleep(for: .milliseconds(150))
                refactorings.presentPreview(plan, style: .diff) { [weak self] edit in
                    guard let self else { return WorkspaceEditApplyResult() }
                    return await self.historyRecordingApplier(named: "Structural Replace").apply(edit)
                }
            } catch {
                model.finish(error.localizedDescription)
            }
        }
    }

    private static func structuralLocation(url: URL, line: Int, column: Int, range: NSRange, lineText: String) -> Location {
        let start = TextPosition(line: line, column: column, utf16Offset: range.location)
        let end = TextPosition(line: line, column: column + range.length, utf16Offset: range.location + range.length)
        let lineLength = (lineText as NSString).length
        let shown = max(0, min(range.length, lineLength - column))
        return Location(
            documentID: DocumentID(), url: url, range: EditorIntelligence.TextRange(start: start, end: end),
            displayName: "\(url.lastPathComponent):\(line + 1)",
            usage: Location.UsageInfo(
                kindLabel: "match", isAmbiguous: false, lineText: lineText,
                matchRange: NSRange(location: min(column, lineLength), length: shown), line: line
            )
        )
    }
}
