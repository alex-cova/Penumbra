import AppKit
import EditorIntelligence
import Penumbra

/// What refactoring asks of the window.
@MainActor
protocol IDERefactoringHost: IDEProjectRoot, IDEEditorAccess {
    var notifications: IDENotificationCenter { get }
    var localHistory: IDELocalHistoryRecorder { get }
    /// An applier that writes through the window's open buffers and keeps Local History.
    func historyRecordingApplier(named name: String, group: UUID) -> IDEWorkspaceEditApplier
    /// Runs a language's own refactoring in the active editor.
    func performActiveRefactoring(_ id: RefactoringID)
    /// The undo manager keyboard edits go through.
    var activeEditingUndoManager: UndoManager? { get }
    /// Re-lists `directories` in the Explorer and refreshes git.
    func refreshProjectFiles(in directories: Set<String>)
    func refreshPresentation()
    func focusActiveEditor()
}

/// Refactorings in one window: the commands, the prompts they ask with, the preview sheet, and each
/// applied one recorded as an ``IDERefactoringTransaction``, so Edit ▸ Undo <refactoring> (or ⌘Z when
/// the active buffer's last undo step is that refactoring) takes the whole of it back: open files,
/// closed files, renames, creations and deletions.
@MainActor @Observable
final class IDERefactoringController {
    weak var host: (any IDERefactoringHost)?

    /// The workspace edit being previewed (rename, extract variable, …).
    var preview: IDEWorkspaceEditPreviewModel?
    /// The refactorings applied in this window.
    let history = IDERefactoringHistory()

    @ObservationIgnored let renamePrompt = IDERenamePrompt()
    @ObservationIgnored let namePrompt = IDERefactoringNamePrompt()
    @ObservationIgnored let javaSignaturePrompt = IDEJavaSignaturePrompt()
    @ObservationIgnored let moveClassPrompt = IDEMoveClassPrompt()
    @ObservationIgnored let extractInterfacePrompt = IDEExtractInterfacePrompt()
    @ObservationIgnored let swiftSignaturePrompt = IDESwiftSignaturePrompt()
    @ObservationIgnored let generatePrompt = IDEGeneratePrompt()

    @ObservationIgnored private let workbench: EditorWorkbench

    init(workbench: EditorWorkbench) {
        self.workbench = workbench
    }

    func attach(host: any IDERefactoringHost) {
        self.host = host
    }

    // MARK: - Commands

    /// Runs a refactoring or generation command (Rename…, Extract, Inline, …) in the active editor.
    func perform(_ action: EditorActionID) {
        _ = host?.activeEditor?.textView.perform(action)
    }

    /// Runs a refactoring by id in the active editor (the language's own, from its service).
    func performRefactoring(_ id: RefactoringID) {
        host?.performActiveRefactoring(id)
    }

    // MARK: - Prompts

    /// Points an editor's refactoring requests at the prompts, the preview and `apply`.
    func wire(_ host: IDEEditorPaneHost) {
        host.intelligenceController?.onRequestRename = { [weak self, weak host] target, completion in
            guard let self, let textView = host?.textView else {
                return completion(nil)
            }
            self.renamePrompt.present(target: target, in: textView) { [weak host] name, includesText in
                // The controller reads the choice when it plans, which happens inside `completion`.
                host?.intelligenceController?.renameIncludesTextOccurrences = includesText
                completion(name)
            }
        }
        host.intelligenceController?.onPresentRenamePlan = { [weak self] plan, apply in
            self?.presentPreview(plan, apply: apply)
        }
        host.intelligenceController?.onPresentWorkspaceEditPlan = { [weak self] plan, apply in
            self?.presentPreview(plan, apply: apply)
        }
        host.intelligenceController?.onRequestRefactoringName = { [weak self, weak host] title, suggested, validate, completion in
            guard let self, let textView = host?.textView else {
                return completion(nil)
            }
            self.namePrompt.present(
                title: title, suggestedName: suggested, in: textView, validate: validate, completion: completion
            )
        }
        host.intelligenceController?.onRequestRefactoringParameters = { [weak self, weak host] descriptor, completion in
            guard let self, let textView = host?.textView else {
                return completion(nil)
            }
            // Both signature forms edit a whole parameter list; Swift's carries labels and defaults, Java's a
            // call-site value. Move Class asks for a root only when the project has more than one.
            if descriptor.parameterKeys == ["parameters"] {
                self.swiftSignaturePrompt.present(descriptor: descriptor, in: textView, completion: completion)
            } else if descriptor.id == .moveClass {
                self.moveClassPrompt.present(descriptor: descriptor, in: textView, completion: completion)
            } else if descriptor.id == .extractInterface {
                self.extractInterfacePrompt.present(descriptor: descriptor, in: textView, completion: completion)
            } else {
                self.javaSignaturePrompt.present(descriptor: descriptor, in: textView, completion: completion)
            }
        }
        host.intelligenceController?.onRequestGeneration = { [weak self, weak host] menu, completion in
            guard let self, let textView = host?.textView else {
                return completion(nil)
            }
            self.generatePrompt.present(menu: menu, in: textView, completion: completion)
        }
        host.intelligenceController?.onApplyWorkspaceEdit = { [weak self] edit in
            guard let self else {
                return WorkspaceEditApplyResult()
            }
            return await self.apply(edit)
        }
        host.intelligenceController?.onWorkspaceEditApplied = { [weak self] result in
            self?.refreshAfterEdit(result)
        }
    }

    // MARK: - Preview

    /// - Parameter requiresUnchangedFiles: apply nothing when a file changed while the preview was open.
    ///   Replace in Files turns it off: it applies the matches that are still there itself.
    func presentPreview(
        _ plan: WorkspaceEditPlan,
        style: IDEWorkspaceEditPreviewStyle = .singleLine,
        requiresUnchangedFiles: Bool = true,
        apply: @escaping (WorkspaceEdit) async -> WorkspaceEditApplyResult
    ) {
        let read: (URL) -> String? = { [weak self] url in self?.currentText(of: url) }
        preview = IDEWorkspaceEditPreviewModel(plan: plan, style: style, currentText: requiresUnchangedFiles ? read : nil) { [weak self] edit in
            let result = await apply(edit)
            self?.refreshAfterEdit(result)
            return result
        }
    }

    func dismissPreview() {
        preview = nil
        host?.focusActiveEditor()
    }

    /// The Explorer, git and the tabs after an edit that changed files.
    func refreshAfterEdit(_ result: WorkspaceEditApplyResult) {
        let parents = Set(
            result.renamedFiles.flatMap { [$0.from, $0.to] }
                + result.deletedFiles
                + result.appliedFiles
        ).map { $0.deletingLastPathComponent().path }
        if !parents.isEmpty {
            host?.refreshProjectFiles(in: Set(parents))
        }
        host?.refreshPresentation()
    }

    /// Whether ⌘Z should take back the last refactoring instead of one buffer step: the active buffer's newest undo
    /// step is the group that refactoring made in it, so nothing was typed after it. (Switching tabs clears a pane's
    /// undo stack, so Edit ▸ Undo <refactoring> is what reaches it then.)
    var commandZUndoes: Bool {
        guard let top = history.undoStack.last, let document = workbench.activePane.selectedDocument,
              document.contentKind == .text, let url = document.url, top.touches(url),
              let manager = host?.activeEditingUndoManager, manager.canUndo else { return false }
        return manager.undoActionName == top.name
    }

    // MARK: - Applying

    /// Applies a refactoring's edit and records it for undo and in Local History as one action.
    func apply(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        guard let host else { return WorkspaceEditApplyResult() }
        let name = edit.title ?? "Refactoring"
        let touched = Set(edit.changes.keys).union(edit.fileDeletions)
        var snapshot: [String: String] = [:]
        for url in touched {
            if let text = currentText(of: url) { snapshot[url.standardizedFileURL.path] = text }
        }

        let group = UUID()
        var applier = host.historyRecordingApplier(named: name, group: group)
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
            history.record(transaction)
        } else {
            history.clear()
            host.notifications.post(
                "\(name) is too large to undo as one step", detail: "Local History still has the files as they were.", severity: .warning)
        }
        return result
    }

    /// Open files, created files, renames and deletions are not rewritten on disk by the applier, so they reach Local
    /// History here, in the same group as the closed files it already recorded.
    private func recordInLocalHistory(_ changes: [IDERefactoringTransaction.Change], name: String, group: UUID) {
        guard let localHistory = host?.localHistory else { return }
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
    func undoRefactoring() async -> Bool { await replay(.undo) }

    @discardableResult
    func redoRefactoring() async -> Bool { await replay(.redo) }

    private func replay(_ direction: IDERefactoringTransaction.Direction) async -> Bool {
        guard let host, !history.isRunning, let transaction = direction == .undo ? history.undoStack.last : history.redoStack.last else { return false }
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

        var applier = host.historyRecordingApplier(
            named: direction == .undo ? "Undo \(transaction.name)" : "Redo \(transaction.name)", group: UUID())
        applier.actionName = direction == .undo ? "Undo \(transaction.name)" : "Redo \(transaction.name)"
        let result = await applier.apply(transaction.edit(direction, skipping: skipping))
        refreshAfterEdit(result)
        guard result.failures.isEmpty else {
            let detail = result.failures.map { "\($0.key.lastPathComponent): \($0.value)" }.sorted().joined(separator: "\n")
            host.notifications.post("\(direction == .undo ? "Undo" : "Redo") of \(transaction.name) did not finish", detail: detail, severity: .error)
            return false
        }
        history.finish(direction)
        if !skipping.isEmpty {
            host.notifications.post(
                "\(skipping.count) file\(skipping.count == 1 ? " was" : "s were") left as \(skipping.count == 1 ? "it is" : "they are")",
                detail: "They had changed since \(transaction.name).", severity: .warning)
        }
        return true
    }

    // MARK: - Files

    /// The text of `url` as the user sees it: the open buffer, else the file. Nil when it cannot be read as UTF-8.
    private func currentText(of url: URL) -> String? {
        host?.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
    }

    private func currentState(of url: URL) -> IDERefactoringTransaction.FileState {
        let exists = FileManager.default.fileExists(atPath: url.path) || isOpenInEditor(url)
        return .init(exists: exists, text: exists ? currentText(of: url) : nil)
    }

    /// `url` as the project shows it (`src/A.java`), or its name when it is outside the project.
    private func projectRelativePath(of url: URL) -> String {
        guard let root = host?.projectRootURL?.standardizedFileURL.path else { return url.lastPathComponent }
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : url.lastPathComponent
    }

    private func isOpenInEditor(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return workbench.allDocuments().contains { $0.url?.standardizedFileURL.path == path }
    }
}
