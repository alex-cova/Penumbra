import AppKit
import EditorIntelligence
import Penumbra

/// Where a file's edits go.
enum IDEWorkspaceEditTarget {
    /// The file is open in an editor: edit its buffer (one undo group, left dirty).
    case live(TextView)
    /// The file isn't open: write it on disk.
    case closed
    /// The file is open but its buffer can't be reached; editing the disk copy would desync it.
    case unavailable(String)
}

/// What the applier needs from the workspace.
@MainActor
protocol IDEWorkspaceEditHost: AnyObject {
    var editProjectRoot: URL? { get }
    func editTarget(for url: URL) async -> IDEWorkspaceEditTarget
    /// Whether an input method is composing text in an editor that shows `url`: its buffer refuses edits.
    func isComposingText(in url: URL) -> Bool
    /// Renames a file within its folder and retargets open tabs, like the Explorer's rename.
    func renameFile(from: URL, to: URL) throws
    /// Moves a file to another folder (and retargets open tabs).
    func moveFile(from: URL, to: URL) throws
    /// Moves a file to the Trash and closes any open editors on it.
    func deleteFile(at: URL) throws
    /// Writes a new file (and its folders) and shows it in the Explorer like any other new file.
    /// The applier has already checked it is inside the project and doesn't exist.
    func createFile(at: URL, contents: String) throws
}

extension IDEWorkspaceEditHost {
    func isComposingText(in url: URL) -> Bool { false }

    func createFile(at: URL, contents: String) throws {
        throw IDEWorkspaceEditApplier.Failure.invalidEdit("new files cannot be created here.")
    }
}

/// Applies a ``WorkspaceEdit``: files with a live editor go through `TextEditApplicator`, the
/// rest are rewritten on disk (atomically, only inside the project folder), then file renames run.
/// Validation happens first, so a malformed edit changes nothing.
@MainActor
struct IDEWorkspaceEditApplier {
    enum Failure: LocalizedError {
        case outsideProject
        case alreadyExists
        case notUTF8
        case noProject
        case invalidEdit(String)
        case moveNotSupported
        case deleteFailed(String)

        var errorDescription: String? {
            switch self {
            case .outsideProject: return "The file is outside the project folder."
            case .alreadyExists: return "A file already exists at that path."
            case .notUTF8: return "The file isn't UTF-8 text."
            case .noProject: return "Open a project folder to edit files that aren't open."
            case .invalidEdit(let detail): return "Nothing was changed: \(detail)"
            case .moveNotSupported: return "Moving a file to another folder isn't supported."
            case .deleteFailed(let detail): return detail
            }
        }
    }

    unowned let host: IDEWorkspaceEditHost
    /// Told when a file that is not open was rewritten, with its text before and after. For Local History:
    /// a closed file has no editor to undo in, so this is the only record of what it was.
    var onDiskRewrite: ((_ url: URL, _ before: String, _ after: String) -> Void)?
    /// Names the undo group a refactoring makes in each open buffer, so the window can tell it from typing.
    var actionName: String?

    func apply(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        var result = WorkspaceEditApplyResult()
        let issues = edit.validate()
        if !issues.isEmpty {
            for issue in issues {
                switch issue {
                case .overlappingEdits(let url, _, _), .invalidRange(let url, _):
                    result.failures[url] = Failure.invalidEdit("""
                    two of the edits change the same text. Save the file and try again.
                    """).localizedDescription
                case .duplicateFileRenameSource(let url), .duplicateFileRenameTarget(let url):
                    result.failures[url] = Failure.invalidEdit("""
                        two of the files would get the same name, or one would be renamed twice.
                        """).localizedDescription
                case .duplicateFileDeletion(let url):
                    result.failures[url] = Failure.invalidEdit("a file would be deleted twice.").localizedDescription
                case .duplicateFileCreation(let url):
                    result.failures[url] = Failure.invalidEdit("a file would be created twice.").localizedDescription
                }
            }
            return result
        }

        // Before anything changes: a rename that skipped one file would leave the project half renamed.
        for url in edit.affectedURLs where host.isComposingText(in: url) {
            result.failures[url] = TextEditApplicator.composingMessage
        }
        guard result.failures.isEmpty else { return result }

        for creation in edit.fileCreations {
            do {
                guard let root = host.editProjectRoot else { throw Failure.noProject }
                let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
                // The file doesn't exist yet, so its folder is the nearest ancestor that does.
                var ancestor = creation.url.deletingLastPathComponent()
                while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
                    ancestor = ancestor.deletingLastPathComponent()
                }
                let resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved == rootPath || resolved.hasPrefix(rootPath + "/") else { throw Failure.outsideProject }
                guard !FileManager.default.fileExists(atPath: creation.url.path) else { throw Failure.alreadyExists }
                try host.createFile(at: creation.url, contents: creation.contents)
                result.createdFiles.append(creation.url)
            } catch {
                result.failures[creation.url] = error.localizedDescription
            }
        }

        for url in edit.affectedURLs {
            let edits = edit.orderedEdits(for: url)
            do {
                switch await host.editTarget(for: url) {
                case .live(let textView):
                    guard TextEditApplicator.apply(edits, in: textView, actionName: actionName) else {
                        result.failures[url] = TextEditApplicator.composingMessage
                        continue
                    }
                case .closed:
                    let rewrite = try applyOnDisk(edits, to: url)
                    onDiskRewrite?(url, rewrite.before, rewrite.after)
                case .unavailable(let reason):
                    result.failures[url] = reason
                    continue
                }
                result.appliedFiles.append(url)
            } catch {
                result.failures[url] = error.localizedDescription
            }
        }

        for rename in edit.fileRenames {
            // A file whose edits failed is left where it is.
            guard result.failures[rename.from] == nil else { continue }
            do {
                let sameFolder = rename.from.deletingLastPathComponent().standardizedFileURL
                    == rename.to.deletingLastPathComponent().standardizedFileURL
                if sameFolder {
                    try host.renameFile(from: rename.from, to: rename.to)
                } else {
                    try host.moveFile(from: rename.from, to: rename.to)
                }
                result.renamedFiles.append(rename)
            } catch {
                result.failures[rename.from] = error.localizedDescription
            }
        }

        for url in edit.fileDeletions {
            guard result.failures[url] == nil else { continue }
            do {
                try host.deleteFile(at: url)
                result.deletedFiles.append(url)
            } catch {
                result.failures[url] = error.localizedDescription
            }
        }
        return result
    }

    /// Rewrites `url` with `edits` (already ordered end-to-start; positions address the file's
    /// current text). The write is atomic and only allowed inside the project folder, the
    /// location the user granted access to.
    @discardableResult
    private func applyOnDisk(_ edits: [TextEdit], to url: URL) throws -> (before: String, after: String) {
        guard let root = host.editProjectRoot else { throw Failure.noProject }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { throw Failure.outsideProject }

        // The file itself, not a link to it: an atomic write replaces what it is given.
        let url = url.resolvingSymlinksInPath()
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.notUTF8 }
        let updated = try WorkspaceEdit.apply(edits, to: text)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        try Data(updated.utf8).write(to: url, options: .atomic)
        if let permissions = attributes?[.posixPermissions] {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
        return (text, updated)
    }
}

extension IDEWorkspace: IDEWorkspaceEditHost {
    var editProjectRoot: URL? { project.rootURL }

    func isComposingText(in url: URL) -> Bool {
        guard let (_, document) = paneAndDocument(matching: url) else { return false }
        return workbench.panes.contains { pane in
            guard let host = editorHosts.peek(pane.id), host.loadedDocumentID == document.id else { return false }
            return host.textView.isComposingText
        }
    }

    func editTarget(for url: URL) async -> IDEWorkspaceEditTarget {
        guard let (pane, document) = paneAndDocument(matching: url) else { return .closed }
        guard document.contentKind == .text else { return .unavailable("The file is open in a viewer, not a text editor.") }
        func liveHost() -> IDEEditorPaneHost? {
            for candidate in workbench.panes {
                if let host = editorHosts.peek(candidate.id), host.loadedDocumentID == document.id { return host }
            }
            return nil
        }
        if let host = liveHost() { return .live(host.textView) }
        // Open in a background tab: bring it forward so the edit lands in its buffer and undo stack.
        pane.selectDocument(document.id)
        showDocument(in: pane, host: host(for: pane.id))
        for _ in 0..<40 {
            if let host = liveHost() { return .live(host.textView) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .unavailable("The open tab couldn't be loaded; save or close it and try again.")
    }

    func renameFile(from url: URL, to newURL: URL) throws {
        guard let operations = fileOperations else { throw IDEWorkspaceEditApplier.Failure.noProject }
        let result = try operations.rename(url, to: newURL.lastPathComponent)
        finishFileRename(from: url, to: result)
    }

    func moveFile(from url: URL, to newURL: URL) throws {
        guard let operations = fileOperations else { throw IDEWorkspaceEditApplier.Failure.noProject }
        let result = try operations.move(url, to: newURL)
        finishFileRename(from: url, to: result)
    }

    func createFile(at url: URL, contents: String) throws {
        guard fileOperations != nil else { throw IDEWorkspaceEditApplier.Failure.noProject }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url, options: .atomic)
        // Like any new file: the Explorer lists it and git status picks it up.
        Task {
            await project.refresh(directories: [url.deletingLastPathComponent().path])
            gitStatus.refresh()
        }
    }

    func deleteFile(at url: URL) throws {
        guard let operations = fileOperations else { throw IDEWorkspaceEditApplier.Failure.noProject }
        let affected = openDocuments(at: url)
        // First, so a file that cannot be trashed keeps its tabs and what is unsaved in them.
        try operations.trash(url)
        for (pane, document) in affected { closeDocument(document.id, in: pane) }
        if project.selectedPath == url.path { project.selectedPath = nil }
        project.removeExpanded(under: url.path)
        Task {
            await project.refresh(directories: [url.deletingLastPathComponent().path])
            gitStatus.refresh()
        }
    }
}
