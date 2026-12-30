import EditorIntelligence
import Foundation

/// Find and Replace in Files: the parts that need the window's editors and project. What the drawer
/// shows is `IDEFindInFilesModel`.
extension IDEWorkspace {
    public func showFindInFiles() {
        findInFiles.show(hasProject: project.rootURL != nil)
    }

    /// Opens Find in Files with the replacement row showing (⇧⌘R in the IntelliJ keymap).
    public func showReplaceInFiles() {
        findInFiles.isReplaceVisible = true
        showFindInFiles()
    }

    /// What the drawer's mask and scope describe, with this window's open files and git changes.
    var findInFilesFilter: ProjectSearchFilter {
        findInFiles.filter(
            openFilePaths: openDocumentPaths,
            changedFilePaths: gitStatus.changes.map(\.path),
            excludedFolders: project.rootURL.map { excludedFolderStore.folders(project: $0) } ?? [],
            root: project.rootURL
        )
    }

    /// Limits Find in Files to `directory` (the Explorer's "Find in Files Here") and opens the drawer.
    func showFindInFiles(in directory: URL) {
        findInFiles.scope = .directory(directory)
        showFindInFiles()
        if !findInFiles.query.isEmpty { runFindInFiles() }
    }

    func hideFindInFiles() {
        findInFiles.isVisible = false
        findInFiles.wantsResultsFocus = false
        findInFiles.wantsQueryFocus = false
        findInFiles.editorEscapeReturnsToDrawer = false
        focusActiveEditor()
    }

    /// Escape from the editor while Find in Files is open returns to the results (or the query).
    func handleEditorEscape() -> Bool {
        findInFiles.requestFocusFromEditor()
    }

    func runFindInFiles() {
        findInFiles.searchTask?.cancel()
        findInFiles.isVisible = true
        let query = findInFiles.searchQuery
        let generation = findInFiles.beginSearch()
        guard let root = project.rootURL else {
            findInFiles.fail("Open a folder to search the project")
            return
        }
        guard !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            findInFiles.fail("Enter a query and press Return")
            return
        }
        guard let intelligenceController = host(for: workbench.activePaneID).intelligenceController else {
            findInFiles.fail("The editor is not ready to search")
            return
        }
        if query.useRegularExpression, query.compiledRegularExpression() == nil {
            findInFiles.fail("Not a valid regular expression")
            return
        }
        if let problem = findInFiles.maskProblem {
            findInFiles.fail(problem)
            return
        }
        findInFiles.resetStaleScope(root: root)
        let filter = findInFilesFilter
        // Unsaved edits count: a file is searched as its editor has it, not as the disk does.
        let unsaved = unsavedBuffers()
        findInFiles.searchTask = Task {
            if Task.isCancelled {
                findInFiles.noteCancelledSearch()
                return
            }
            let visible = await IDEGitVisibleFiles.relativePaths(under: root)
            guard !Task.isCancelled, findInFiles.searchGeneration == generation else {
                if Task.isCancelled { findInFiles.noteCancelledSearch() }
                return
            }
            let hits = await intelligenceController.searchProject(
                query.text,
                in: root,
                isCaseSensitive: query.isCaseSensitive,
                matchWholeWord: query.matchWholeWord,
                useRegularExpression: query.useRegularExpression,
                filter: filter,
                visibleRelativePaths: visible,
                unsavedBuffers: unsaved
            )
            guard !Task.isCancelled, findInFiles.searchGeneration == generation else {
                if Task.isCancelled { findInFiles.noteCancelledSearch() }
                return
            }
            findInFiles.setResults(hits, generation: generation)
        }
    }

    /// Replaces the search text with the replacement text across the project, after a preview.
    /// Files open in an editor are edited in that editor (left unsaved, one undo step); the rest
    /// are rewritten on disk. Nothing is changed until Apply, and a match whose text has changed
    /// since the search is skipped rather than overwritten.
    func replaceInFiles() {
        findInFiles.searchTask?.cancel()
        findInFiles.isVisible = true
        findInFiles.isReplaceVisible = true
        let generation = findInFiles.beginSearch(status: "Preparing the replacement…")
        guard let root = project.rootURL else {
            findInFiles.status = "Open a folder to replace in its files"
            return
        }
        let query = findInFiles.searchQuery
        guard !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || query.useRegularExpression && !query.text.isEmpty else {
            findInFiles.status = "Enter the text to replace and press Replace All"
            return
        }
        guard query.compiledRegularExpression() != nil else {
            findInFiles.status = "Not a valid regular expression"
            return
        }
        if let problem = findInFiles.maskProblem {
            findInFiles.status = problem
            return
        }
        guard let intelligenceController = host(for: workbench.activePaneID).intelligenceController else {
            findInFiles.status = "The editor is not ready to search"
            return
        }
        findInFiles.resetStaleScope(root: root)
        // The same filter as the search, so Replace changes exactly the files Find lists.
        let filter = findInFilesFilter
        let replacement = findInFiles.replacement
        let unsaved = unsavedBuffers()
        findInFiles.searchTask = Task {
            if Task.isCancelled {
                findInFiles.noteCancelledSearch()
                return
            }
            let visible = await IDEGitVisibleFiles.relativePaths(under: root)
            guard !Task.isCancelled, findInFiles.searchGeneration == generation else {
                if Task.isCancelled { findInFiles.noteCancelledSearch() }
                return
            }
            // The search only picks the files (unsaved buffers searched as the editor has them);
            // each is then read as the editor or disk has it now.
            let hits = await intelligenceController.searchProject(
                query.text,
                in: root,
                isCaseSensitive: query.isCaseSensitive,
                matchWholeWord: query.matchWholeWord,
                useRegularExpression: query.useRegularExpression,
                filter: filter,
                visibleRelativePaths: visible,
                unsavedBuffers: unsaved
            )
            guard findInFiles.searchGeneration == generation else { return }
            var urls: [URL] = []
            var seen = Set<String>()
            for hit in hits where seen.insert(hit.url.standardizedFileURL.path).inserted {
                urls.append(hit.url)
            }
            var live: [URL: String] = [:]
            for url in urls {
                if let text = openBufferText(for: url) { live[url] = text }
            }
            // Captured by value: `urls` and `live` are vars, which a detached task must not share.
            let planned = await runDetached(priority: .userInitiated) { [urls, live, query, replacement] in
                Self.plannedReplacements(for: query, replacement: replacement, in: urls, live: live)
            }
            guard !Task.isCancelled else {
                findInFiles.noteCancelledSearch()
                return
            }
            guard findInFiles.searchGeneration == generation else { return }
            guard !planned.entries.isEmpty else {
                findInFiles.status = "Nothing to replace"
                return
            }
            var warnings: [String] = []
            if hits.count >= 2_000 {
                warnings.append("The search stopped at 2,000 matches, so some files may be missing. Search again after applying.")
            }
            if planned.unreadable > 0 {
                warnings.append("\(planned.unreadable) file\(planned.unreadable == 1 ? "" : "s") couldn't be read as UTF-8 text and \(planned.unreadable == 1 ? "was" : "were") skipped.")
            }
            if !filter.isUnrestricted {
                warnings.append("Limited to \(findInFiles.scopeDescription(for: filter)).")
            }
            if !live.isEmpty {
                warnings.append("Files that are open are changed in their editors and left unsaved.")
            }
            let replacementLabel = replacement.isEmpty ? "nothing" : "“\(replacement)”"
            let plan = WorkspaceEditPlan(
                entries: planned.entries,
                warnings: warnings,
                title: "Replace “\(query.text)” with \(replacementLabel)"
            )
            let files = Set(planned.entries.map(\.url)).count
            findInFiles.status = "\(planned.entries.count) replacement\(planned.entries.count == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s"): review and apply"
            refactorings.presentPreview(plan, style: .diff, requiresUnchangedFiles: false) { [weak self = self] edit in
                guard let self, self.findInFiles.searchGeneration == generation else {
                    var result = WorkspaceEditApplyResult()
                    for url in edit.changes.keys {
                        result.failures[url] = "This replacement preview is no longer current. Run Replace in Files again."
                    }
                    return result
                }
                return await self.applyReplacement(edit, plan: plan)
            }
        }
    }

    /// The edits for every match in `urls`, reading open files from `live`. Stops between files
    /// once the task is cancelled; what it returns then is incomplete and must be dropped.
    nonisolated static func plannedReplacements(
        for query: WorkspaceSearchQuery, replacement: String, in urls: [URL], live: [URL: String]
    ) -> (entries: [WorkspaceEditPlanEntry], unreadable: Int) {
        var entries: [WorkspaceEditPlanEntry] = []
        var unreadable = 0
        for url in urls {
            if Task.isCancelled { break }
            guard let text = live[url] ?? (try? String(contentsOf: url, encoding: .utf8)) else {
                unreadable += 1
                continue
            }
            entries.append(contentsOf: ProjectReplacePlanner.entries(for: query, replacement: replacement, in: text, url: url))
        }
        return (entries, unreadable)
    }

    private func applyReplacement(_ edit: WorkspaceEdit, plan: WorkspaceEditPlan) async -> WorkspaceEditApplyResult {
        var texts: [URL: String] = [:]
        for url in edit.changes.keys {
            texts[url] = openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
        }
        let outcome = IDEReplaceInFilesGuard.verified(edit, against: plan, texts: texts)
        var verifiedEdit = outcome.edit
        verifiedEdit.title = "Replace in Files"
        var result = verifiedEdit.changes.isEmpty
            ? WorkspaceEditApplyResult()
            : await refactorings.apply(verifiedEdit)
        for (url, count) in outcome.staleCounts {
            let note = "\(count) replacement\(count == 1 ? "" : "s") skipped: the file changed since the search."
            result.failures[url] = result.failures[url].map { "\($0) \(note)" } ?? note
        }
        if result.failures.isEmpty {
            let count = outcome.edit.changes.values.reduce(0) { $0 + $1.count }
            findInFiles.hits = []
            findInFiles.status = "Replaced \(count) occurrence\(count == 1 ? "" : "s") in \(result.appliedFiles.count) file\(result.appliedFiles.count == 1 ? "" : "s")"
        }
        return result
    }

    func openFindInFilesHit(_ hit: ProjectSearchResult) {
        findInFiles.selectedHitID = hit.id
        findInFiles.editorEscapeReturnsToDrawer = true
        let length = max(0, hit.range.end.utf16Offset - hit.range.start.utf16Offset)
        let range = NSRange(location: hit.range.start.utf16Offset, length: length)
        Task { await openDocument(from: hit.url, selecting: range) }
    }

    func openSelectedFindInFilesHit() {
        guard let hit = findInFiles.selectedHit else { return }
        openFindInFilesHit(hit)
    }

    func toggleFindInFiles() {
        if findInFiles.isVisible {
            hideFindInFiles()
        } else {
            showFindInFiles()
        }
    }
}
