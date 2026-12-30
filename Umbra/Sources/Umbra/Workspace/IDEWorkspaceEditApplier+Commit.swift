import EditorIntelligence
import Foundation
import Penumbra

/// Making the changes, and putting them back when a later one fails.
extension IDEWorkspaceEditApplier {
    private typealias Undo = (url: URL, restore: @MainActor () async throws -> Void)

    private struct DiskRewrite {
        let url: URL
        let before: String
        let after: String
    }

    private struct Progress {
        var result = WorkspaceEditApplyResult()
        var undo: [Undo] = []
        var rewrites: [DiskRewrite] = []
        /// The file being changed, to report a failure against.
        var current = URL(fileURLWithPath: "/")
    }

    func commit(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        var progress = Progress()
        do {
            try create(edit.fileCreations, progress: &progress)
            for url in edit.affectedURLs {
                try await rewrite(url, with: edit.orderedEdits(for: url), progress: &progress)
            }
            try rename(edit.fileRenames, progress: &progress)
            try delete(edit.fileDeletions, progress: &progress)
        } catch {
            return await rollBack(progress, after: error)
        }
        for rewrite in progress.rewrites {
            onDiskRewrite?(rewrite.url, rewrite.before, rewrite.after)
        }
        return progress.result
    }

    private func create(_ creations: [(url: URL, contents: String)], progress: inout Progress) throws {
        for creation in creations {
            progress.current = creation.url
            try host.createFile(at: creation.url, contents: creation.contents)
            progress.result.createdFiles.append(creation.url)
            progress.undo.append((creation.url, { try FileManager.default.removeItem(at: creation.url) }))
        }
    }

    private func rewrite(_ url: URL, with edits: [TextEdit], progress: inout Progress) async throws {
        progress.current = url
        switch await host.editTarget(for: url) {
        case .live(let textView):
            let before = textView.text
            guard TextEditApplicator.apply(edits, in: textView, actionName: actionName) else {
                throw Failure.composing(TextEditApplicator.composingMessage)
            }
            let after = textView.text
            progress.undo.append((url, { [host] in try await Self.restoreBuffer(url, from: after, to: before, host: host) }))
        case .closed:
            let original = try Data(contentsOf: url.resolvingSymlinksInPath())
            let rewrite = try applyOnDisk(edits, to: url)
            progress.rewrites.append(DiskRewrite(url: url, before: rewrite.before, after: rewrite.after))
            progress.undo.append((url, { try Self.replaceContents(of: url, with: original) }))
        case .unavailable(let reason):
            throw Failure.unavailable(reason)
        }
        progress.result.appliedFiles.append(url)
    }

    private func rename(_ renames: [(from: URL, to: URL)], progress: inout Progress) throws {
        for rename in renames {
            progress.current = rename.from
            let sameFolder = rename.from.deletingLastPathComponent().standardizedFileURL
                == rename.to.deletingLastPathComponent().standardizedFileURL
            try move(rename.from, to: rename.to, sameFolder: sameFolder)
            progress.result.renamedFiles.append(rename)
            progress.undo.append((rename.from, { [self] in try move(rename.to, to: rename.from, sameFolder: sameFolder) }))
        }
    }

    private func move(_ url: URL, to destination: URL, sameFolder: Bool) throws {
        if sameFolder {
            try host.renameFile(from: url, to: destination)
        } else {
            try host.moveFile(from: url, to: destination)
        }
    }

    private func delete(_ urls: [URL], progress: inout Progress) throws {
        for url in urls {
            progress.current = url
            let contents = try? Data(contentsOf: url)
            try host.deleteFile(at: url)
            progress.result.deletedFiles.append(url)
            progress.undo.append((url, {
                guard let contents else {
                    throw Failure.invalidEdit("restore it from the Trash.")
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: url, options: .atomic)
            }))
        }
    }

    /// Puts back everything a failed commit changed. When that works the result has no changed files; when a
    /// restore fails too, the files that stay changed are listed so the user can see them.
    private func rollBack(_ progress: Progress, after error: Error) async -> WorkspaceEditApplyResult {
        var failures = [progress.current: error.localizedDescription]
        var stuck = Set<URL>()
        for step in progress.undo.reversed() {
            do {
                try await step.restore()
            } catch {
                stuck.insert(step.url)
                failures[step.url] = "This file was changed and couldn't be restored: \(error.localizedDescription)"
            }
        }
        let partial = progress.result
        return WorkspaceEditApplyResult(
            appliedFiles: partial.appliedFiles.filter(stuck.contains),
            renamedFiles: partial.renamedFiles.filter { stuck.contains($0.from) },
            deletedFiles: partial.deletedFiles.filter(stuck.contains),
            failures: failures,
            createdFiles: partial.createdFiles.filter(stuck.contains)
        )
    }

    private static func restoreBuffer(
        _ url: URL, from after: String, to before: String, host: IDEWorkspaceEditHost
    ) async throws {
        guard after != before else {
            return
        }
        guard case .live(let textView) = await host.editTarget(for: url), textView.text == after,
              let inverse = IDERefactoringTransaction.replacement(from: after, to: before),
              TextEditApplicator.apply([inverse], in: textView) else {
            throw Failure.invalidEdit("its editor changed in the meantime.")
        }
    }

    private static func replaceContents(of url: URL, with data: Data) throws {
        let url = url.resolvingSymlinksInPath()
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        try data.write(to: url, options: .atomic)
        if let permissions = attributes?[.posixPermissions] {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }

    /// Rewrites `url` with `edits` (already ordered end-to-start; positions address the file's
    /// current text). The write is atomic and only allowed inside the project folder.
    private func applyOnDisk(_ edits: [TextEdit], to url: URL) throws -> (before: String, after: String) {
        // The file itself, not a link to it: an atomic write replaces what it is given.
        let file = try projectFile(url)
        let data = try Data(contentsOf: file)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure.notUTF8
        }
        let updated = try WorkspaceEdit.apply(edits, to: text)
        try Self.replaceContents(of: file, with: Data(updated.utf8))
        return (text, updated)
    }
}
