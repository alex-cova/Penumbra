import EditorIntelligence
import Foundation

/// Everything that can be checked before anything changes.
extension IDEWorkspaceEditApplier {
    /// Why the edit can't be applied as a whole, per file. Empty when every part of it can.
    func preflight(_ edit: WorkspaceEdit) async -> [URL: String] {
        var failures: [URL: String] = [:]
        for creation in edit.fileCreations {
            do {
                try checkCreation(creation.url)
            } catch {
                failures[creation.url] = error.localizedDescription
            }
        }
        for url in Set(edit.affectedURLs).union(edit.preconditions.keys) {
            do {
                try await checkText(of: url, edit: edit)
            } catch {
                failures[url] = error.localizedDescription
            }
        }
        await checkRenames(edit.fileRenames, into: &failures)
        for url in edit.fileDeletions where !FileManager.default.fileExists(atPath: url.path) {
            failures[url] = Failure.missing.localizedDescription
        }
        return failures
    }

    private func checkText(of url: URL, edit: WorkspaceEdit) async throws {
        let text: String
        if let open = await host.openText(of: url) {
            text = open
        } else {
            text = try closedText(of: url)
        }
        if WorkspaceEdit.unmetPrecondition(edit.preconditions[url] ?? [], in: text) != nil {
            throw Failure.changedSincePlanned
        }
        _ = try WorkspaceEdit.apply(edit.orderedEdits(for: url), to: text)
    }

    private func checkRenames(_ renames: [(from: URL, to: URL)], into failures: inout [URL: String]) async {
        var targets = Set<String>()
        for rename in renames {
            if !FileManager.default.fileExists(atPath: rename.from.path), await host.openText(of: rename.from) == nil {
                failures[rename.from] = Failure.missing.localizedDescription
            }
            // A case-only rename finds itself on a case-insensitive volume.
            let target = rename.to.standardizedFileURL.path
            let caseOnly = rename.from.standardizedFileURL.path.lowercased() == target.lowercased()
            if !caseOnly, FileManager.default.fileExists(atPath: rename.to.path) || !targets.insert(target).inserted {
                failures[rename.from] = Failure.alreadyExists.localizedDescription
            }
        }
    }

    private func checkCreation(_ url: URL) throws {
        guard let root = host.editProjectRoot else {
            throw Failure.noProject
        }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        // The file doesn't exist yet, so its folder is the nearest ancestor that does.
        var ancestor = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            ancestor = ancestor.deletingLastPathComponent()
        }
        let resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == rootPath || resolved.hasPrefix(rootPath + "/") else {
            throw Failure.outsideProject
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw Failure.alreadyExists
        }
    }

    /// `url` with links resolved, refused unless it is inside the project: the folder the user granted access to.
    func projectFile(_ url: URL) throws -> URL {
        guard let root = host.editProjectRoot else {
            throw Failure.noProject
        }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = url.resolvingSymlinksInPath()
        guard resolved.standardizedFileURL.path.hasPrefix(rootPath + "/") else {
            throw Failure.outsideProject
        }
        return resolved
    }

    /// A closed file's text, refused unless it can be rewritten.
    private func closedText(of url: URL) throws -> String {
        let file = try projectFile(url)
        let data = try Data(contentsOf: file)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure.notUTF8
        }
        guard FileManager.default.isWritableFile(atPath: file.path) else {
            throw Failure.notWritable
        }
        return text
    }
}
