import Foundation
import GitIntelligence

/// One row of the workspace sidebar's ref tree: a section, a remote, a folder of slash-separated names, or a ref.
struct IDEGitRefNode: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case section, remote, folder, localBranch, remoteBranch, tag, stash
    }

    let id: String
    let title: String
    let kind: Kind
    /// What an action acts on: `feature/x`, `origin/main`, `v1.0`.
    var refName: String?
    /// The commit the ref points at, so a click can reveal it in the graph.
    var tip: String?
    var isCurrent = false
    var ahead = 0
    var behind = 0
    var isGone = false
    /// Another worktree has this branch checked out.
    var worktreePath: String?
    var children: [IDEGitRefNode] = []

    var isLeaf: Bool { children.isEmpty && kind != .section && kind != .remote && kind != .folder }

    /// Branches, tags and remotes under this node, folders and sections not counted.
    var refCount: Int {
        children.reduce(isLeaf ? 1 : 0) { $0 + $1.refCount }
    }
}

/// Builds the sidebar's tree of refs from what `IDEGitStatusModel` already holds. Pure: no git, no view.
enum IDEGitRefTree {
    static let localID = "section/local"
    static let remoteID = "section/remote"
    static let tagsID = "section/tags"
    static let stashesID = "section/stashes"

    /// The three sections, each with the refs of its kind folded by `/`. A section with nothing in it is left out.
    static func build(
        branches: [GitBranch], tags: [GitTag], remotes: [GitRemote], worktrees: [String: String] = [:],
        stashes: [GitStash] = []
    ) -> [IDEGitRefNode] {
        var sections: [IDEGitRefNode] = []

        let locals = branches.filter { $0.kind == .local }
        if !locals.isEmpty {
            let leaves = locals.map { branch -> (path: [String], node: IDEGitRefNode) in
                var node = IDEGitRefNode(
                    id: "local/\(branch.name)", title: "", kind: .localBranch,
                    refName: branch.name, tip: branch.hash
                )
                node.isCurrent = branch.isCurrent
                node.ahead = branch.ahead
                node.behind = branch.behind
                node.isGone = branch.upstreamIsGone
                node.worktreePath = branch.isCurrent ? nil : worktrees[branch.name]
                return (branch.name.split(separator: "/").map(String.init), node)
            }
            sections.append(section(localID, "Local", fold(leaves, prefix: "local")))
        }

        let remoteBranches = branches.filter { $0.kind == .remote && !$0.name.hasSuffix("/HEAD") }
        let remoteNames = Set(remotes.map(\.name)).union(remoteBranches.map { remoteName(of: $0) })
        if !remoteNames.isEmpty {
            var remoteNodes: [IDEGitRefNode] = []
            for name in remoteNames.sorted(by: ordered) {
                let leaves = remoteBranches.filter { remoteName(of: $0) == name }.map { branch -> (path: [String], node: IDEGitRefNode) in
                    let rest = String(branch.name.dropFirst(name.count + 1))
                    let node = IDEGitRefNode(
                        id: "remote/\(branch.name)", title: "", kind: .remoteBranch,
                        refName: branch.name, tip: branch.hash
                    )
                    return (rest.split(separator: "/").map(String.init), node)
                }
                remoteNodes.append(IDEGitRefNode(
                    id: "remote/\(name)", title: name, kind: .remote, children: fold(leaves, prefix: "remote/\(name)")
                ))
            }
            sections.append(section(remoteID, "Remote", remoteNodes))
        }

        if !tags.isEmpty {
            let leaves = tags.map { tag -> (path: [String], node: IDEGitRefNode) in
                (tag.name.split(separator: "/").map(String.init),
                 IDEGitRefNode(id: "tag/\(tag.name)", title: "", kind: .tag, refName: tag.name, tip: tag.commit))
            }
            sections.append(section(tagsID, "Tags", fold(leaves, prefix: "tag")))
        }

        if !stashes.isEmpty {
            // Newest first, as `stash list` gives them; the title is what the user typed, or git's own.
            let rows = stashes.map { stash in
                IDEGitRefNode(id: "stash/\(stash.hash)", title: stash.title, kind: .stash, refName: stash.ref, tip: stash.hash)
            }
            sections.append(section(stashesID, "Stashes", rows))
        }
        return sections
    }

    /// The nodes whose title contains `query` (case and diacritics ignored) and the folders, remotes and
    /// sections above them. Everything under a matching folder stays.
    static func filter(_ nodes: [IDEGitRefNode], query: String) -> [IDEGitRefNode] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nodes }
        return nodes.compactMap { prune($0, needle: needle, parentMatches: false) }
    }

    /// The rows to draw: every node with its depth, descending only into expanded ones. A query shows all matches open.
    static func flatten(_ nodes: [IDEGitRefNode], expanded: Set<String>, forceOpen: Bool = false) -> [(node: IDEGitRefNode, depth: Int)] {
        var rows: [(IDEGitRefNode, Int)] = []
        func visit(_ node: IDEGitRefNode, _ depth: Int) {
            rows.append((node, depth))
            guard !node.children.isEmpty, forceOpen || expanded.contains(node.id) else { return }
            for child in node.children { visit(child, depth + 1) }
        }
        for node in nodes { visit(node, 0) }
        return rows
    }

    // MARK: - Pieces

    private static func section(_ id: String, _ title: String, _ children: [IDEGitRefNode]) -> IDEGitRefNode {
        IDEGitRefNode(id: id, title: title, kind: .section, children: children)
    }

    private static func remoteName(of branch: GitBranch) -> String {
        branch.remoteName ?? String(branch.name.prefix { $0 != "/" })
    }

    private static func ordered(_ lhs: String, _ rhs: String) -> Bool {
        lhs.localizedStandardCompare(rhs) == .orderedAscending
    }

    /// Folds leaves by their path components: `a/b/c` becomes folder `a`, folder `b`, leaf `c`. Folders come first.
    private static func fold(_ leaves: [(path: [String], node: IDEGitRefNode)], prefix: String) -> [IDEGitRefNode] {
        var folders: [String: [(path: [String], node: IDEGitRefNode)]] = [:]
        var direct: [IDEGitRefNode] = []
        for (path, node) in leaves {
            guard let first = path.first else { continue }
            if path.count == 1 {
                var leaf = node
                leaf = IDEGitRefNode(
                    id: leaf.id, title: first, kind: leaf.kind, refName: leaf.refName, tip: leaf.tip,
                    isCurrent: leaf.isCurrent, ahead: leaf.ahead, behind: leaf.behind, isGone: leaf.isGone,
                    worktreePath: leaf.worktreePath
                )
                direct.append(leaf)
            } else {
                folders[first, default: []].append((Array(path.dropFirst()), node))
            }
        }
        let folderNodes = folders.keys.sorted(by: ordered).map { name in
            IDEGitRefNode(
                id: "\(prefix)/\(name)/", title: name, kind: .folder,
                children: fold(folders[name] ?? [], prefix: "\(prefix)/\(name)")
            )
        }
        return folderNodes + direct.sorted { ordered($0.title, $1.title) }
    }

    private static func prune(_ node: IDEGitRefNode, needle: String, parentMatches: Bool) -> IDEGitRefNode? {
        let matches = parentMatches || node.title.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        if node.children.isEmpty { return matches && node.kind != .section ? node : nil }
        let kept = node.children.compactMap { prune($0, needle: needle, parentMatches: matches) }
        guard !kept.isEmpty else { return nil }
        var copy = node
        copy.children = kept
        return copy
    }
}
