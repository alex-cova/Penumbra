import AppKit
import EditorIntelligence
import Penumbra

/// Refactorings as one step: the window records each one as an ``IDERefactoringTransaction`` when it is applied, and
/// Edit ▸ Undo <refactoring> (or ⌘Z when the active buffer's last undo step is that refactoring) takes the whole of it
/// back: open files, closed files, renames, creations and deletions.
extension IDEWorkspace {
    // MARK: - Applying

    /// Applies a refactoring's edit and records it for undo and in Local History as one action.
    func applyRefactoring(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        let name = edit.title ?? "Refactoring"
        let touched = Set(edit.changes.keys).union(edit.fileDeletions)
        var snapshot: [String: String] = [:]
        for url in touched {
            if let text = currentText(of: url) { snapshot[url.standardizedFileURL.path] = text }
        }

        let group = UUID()
        var applier = historyRecordingApplier(named: name, group: group)
        applier.actionName = name
        let result = await applier.apply(edit)
        guard result.failures.isEmpty || !result.appliedFiles.isEmpty || !result.createdFiles.isEmpty
                || !result.renamedFiles.isEmpty || !result.deletedFiles.isEmpty else { return result }

        var changes: [IDERefactoringTransaction.Change] = []
        let renamed = Dictionary(result.renamedFiles.map { ($0.from.standardizedFileURL.path, $0.to) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        for url in result.appliedFiles {
            let path = url.standardizedFileURL.path
            seen.insert(path)
            let destination = renamed[path] ?? url
            changes.append(.init(
                original: url, current: destination, before: snapshot[path], after: currentText(of: destination), kind: .edited))
        }
        for rename in result.renamedFiles where !seen.contains(rename.from.standardizedFileURL.path) {
            changes.append(.init(original: rename.from, current: rename.to, before: nil, after: nil, kind: .edited))
        }
        let contents = Dictionary(edit.fileCreations.map { ($0.url.standardizedFileURL.path, $0.contents) }, uniquingKeysWith: { first, _ in first })
        for url in result.createdFiles {
            changes.append(.init(original: url, current: url, before: nil, after: contents[url.standardizedFileURL.path], kind: .created))
        }
        for url in result.deletedFiles {
            changes.append(.init(original: url, current: url, before: snapshot[url.standardizedFileURL.path], after: nil, kind: .deleted))
        }
        guard !changes.isEmpty else { return result }

        recordInLocalHistory(changes, name: name, group: group)
        let transaction = IDERefactoringTransaction(name: name, changes: changes)
        if transaction.storedSize <= IDERefactoringHistory.sizeLimit {
            refactoringHistory.record(transaction)
        } else {
            refactoringHistory.clear()
            notifications.post(
                "\(name) is too large to undo as one step", detail: "Local History still has the files as they were.", severity: .warning)
        }
        return result
    }

    /// Open files, created files, renames and deletions are not rewritten on disk by the applier, so they reach Local
    /// History here, in the same group as the closed files it already recorded.
    private func recordInLocalHistory(_ changes: [IDERefactoringTransaction.Change], name: String, group: UUID) {
        for change in changes {
            switch change.kind {
            case .created:
                if let path = localHistory.relativePath(of: change.current) {
                    localHistory.record(path: path, text: change.after, source: .refactor(name), group: group, before: nil)
                }
            case .deleted:
                if let path = localHistory.relativePath(of: change.original) {
                    localHistory.record(path: path, text: nil, source: .refactor(name), group: group, before: change.before)
                }
            case .edited:
                if change.original != change.current {
                    if let oldPath = localHistory.relativePath(of: change.original) {
                        localHistory.record(path: oldPath, text: nil, source: .refactor(name), group: group, before: change.before)
                    }
                    if let newPath = localHistory.relativePath(of: change.current) {
                        localHistory.record(path: newPath, text: change.after, source: .refactor(name), group: group, before: nil)
                    }
                } else if let before = change.before, let after = change.after, before != after, isOpenInEditor(change.current),
                          let path = localHistory.relativePath(of: change.current) {
                    // A closed file was recorded by the applier; an open one changed in its buffer.
                    localHistory.record(path: path, text: after, source: .refactor(name), group: group, before: before)
                }
            }
        }
    }

    // MARK: - Undo and redo

    @discardableResult
    func undoRefactoring() async -> Bool { await perform(.undo) }

    @discardableResult
    func redoRefactoring() async -> Bool { await perform(.redo) }

    private func perform(_ direction: IDERefactoringTransaction.Direction) async -> Bool {
        let history = refactoringHistory
        guard !history.isRunning, let transaction = direction == .undo ? history.undoStack.last : history.redoStack.last else { return false }
        history.isRunning = true
        defer { history.isRunning = false }

        let conflicts = transaction.conflicts(direction) { currentState(of: $0) }
        var skipping = Set<Int>()
        if !conflicts.isEmpty {
            let files = conflicts.map { index -> String in
                let change = transaction.changes[index]
                let url = direction == .undo ? change.current : change.original
                return projectRelativePath(of: url)
            }
            guard history.conflictResolver(transaction.name, files) == .skipThose else { return false }
            skipping = Set(conflicts)
        }

        var applier = historyRecordingApplier(named: direction == .undo ? "Undo \(transaction.name)" : "Redo \(transaction.name)")
        applier.actionName = direction == .undo ? "Undo \(transaction.name)" : "Redo \(transaction.name)"
        let result = await applier.apply(transaction.edit(direction, skipping: skipping))
        refreshAfterWorkspaceEdit(result)
        guard result.failures.isEmpty else {
            let detail = result.failures.map { "\($0.key.lastPathComponent): \($0.value)" }.sorted().joined(separator: "\n")
            notifications.post("\(direction == .undo ? "Undo" : "Redo") of \(transaction.name) did not finish", detail: detail, severity: .error)
            return false
        }
        history.finish(direction)
        if !skipping.isEmpty {
            notifications.post(
                "\(skipping.count) file\(skipping.count == 1 ? " was" : "s were") left as \(skipping.count == 1 ? "it is" : "they are")",
                detail: "They had changed since \(transaction.name).", severity: .warning)
        }
        return true
    }

    // MARK: - Files

    /// The text of `url` as the user sees it: the open buffer, else the file. Nil when it cannot be read as UTF-8.
    private func currentText(of url: URL) -> String? {
        openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
    }

    private func currentState(of url: URL) -> IDERefactoringTransaction.FileState {
        let exists = FileManager.default.fileExists(atPath: url.path) || isOpenInEditor(url)
        return .init(exists: exists, text: exists ? currentText(of: url) : nil)
    }

    /// `url` as the project shows it (`src/A.java`), or its name when it is outside the project.
    private func projectRelativePath(of url: URL) -> String {
        guard let root = project.rootURL?.standardizedFileURL.path else { return url.lastPathComponent }
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : url.lastPathComponent
    }

    private func isOpenInEditor(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return workbench.allDocuments().contains { $0.url?.standardizedFileURL.path == path }
    }
}
