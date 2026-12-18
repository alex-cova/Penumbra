import AgentKit
import Foundation

/// Keep qualified paths intact above this boundary (permissions, read ledger, checkpoints
/// and change cards). Only the final per-folder workspace sees the unqualified path.
struct IDEAgentRepositoryWorkspace: AgentWorkspace {
    let primary: any AgentWorkspace
    let scope: IDEAgentRepositoryScope
    let secrets: [GlobPattern]
    var rootPath: String { primary.rootPath }

    @MainActor static func buffers() -> [String: String] {
        var buffers: [String: String] = [:]
        for workspace in IDEWindowRegistry.shared.workspaces where !workspace.isTornDown {
            buffers.merge(workspace.unsavedBuffers()) { first, _ in first }
        }
        return buffers
    }

    private func disk(_ repo: IDEAgentRepository) -> DiskAgentWorkspace {
        DiskAgentWorkspace(root: repo.root, unsavedBuffers: { await Self.buffers() },
                           visibleFiles: { await IDEGitVisibleFiles.relativePaths(under: repo.root) })
    }

    private func target(_ path: String, writing: Bool = false) throws -> (any AgentWorkspace, String) {
        let route = try scope.route(path, writing: writing)
        guard let repo = route.repository else { return (primary, path) }
        guard !SecretFilePolicy.isLikelySecret(route.path, extra: secrets) else {
            throw ToolError("Access to a protected file was refused.")
        }
        return (disk(repo), route.path)
    }

    func readText(path: String) async throws -> String {
        let (workspace, relative) = try target(path)
        return try await workspace.readText(path: relative)
    }

    func listDirectory(path: String) async throws -> [DirectoryEntry] {
        if path == "@repos" || path == "@repos/" {
            return scope.active.map { DirectoryEntry(name: $0.id, isDirectory: true) }
        }
        let (workspace, relative) = try target(path)
        let entries = try await workspace.listDirectory(path: relative)
        if (path == "." || path.isEmpty) && !scope.active.isEmpty {
            return entries + [DirectoryEntry(name: "@repos", isDirectory: true)]
        }
        return entries
    }

    func allFiles() async throws -> [String] {
        _ = try scope.route(".")
        var files = try await primary.allFiles()
        for repo in scope.active {
            try repo.validate()
            let paths = try await disk(repo).allFiles()
            files += paths.map { repo.prefix + "/" + $0 }
        }
        return files.sorted()
    }

    func search(_ query: SearchQuery) async throws -> SearchResults {
        let path = query.path ?? "."
        let all = path == "." || path.isEmpty
        let route = try scope.route(path)
        if !all && route.repository == nil { return try await primary.search(query) }
        var result = all ? try await primary.search(query) : SearchResults(matches: [], truncated: false)
        for repo in scope.active where all || repo.id == route.repository?.id {
            if result.truncated { break }
            try repo.validate()
            var local = query
            local.path = all || route.path.isEmpty ? nil : route.path
            local.maxResults = max(0, query.maxResults - result.matches.count)
            let hits = try await disk(repo).search(local)
            result.matches += hits.matches.compactMap { match in
                guard !SecretFilePolicy.isLikelySecret(match.path, extra: secrets),
                      (try? scope.route(repo.prefix + "/" + match.path)) != nil else { return nil }
                return SearchMatch(path: repo.prefix + "/" + match.path, line: match.line, text: match.text)
            }
            result.truncated = hits.truncated
        }
        return result
    }

    func checkWritable(path: String) throws {
        let (workspace, relative) = try target(path, writing: true)
        try workspace.checkWritable(path: relative)
    }

    func replaceText(path: String, expecting: String, edits: [AgentTextEdit]) async throws {
        let (workspace, relative) = try target(path, writing: true)
        try await workspace.replaceText(path: relative, expecting: expecting, edits: edits)
    }

    func createFile(path: String, contents: String) async throws {
        let (workspace, relative) = try target(path, writing: true)
        try await workspace.createFile(path: relative, contents: contents)
    }

    func trashFile(path: String) async throws {
        let (workspace, relative) = try target(path, writing: true)
        try await workspace.trashFile(path: relative)
    }
}
