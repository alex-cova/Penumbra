import Foundation
import GitIntelligence

/// What a drag in the Git workspace carries: a commit, a local branch or a remote-tracking branch. It
/// travels as a text payload with this prefix, so the AppKit table and the SwiftUI sidebar share it.
enum IDEGitOperand: Equatable, Sendable {
    case commit(String)
    case localBranch(String)
    case remoteBranch(String)

    static let prefix = "umbra-git-operand:v1:"

    var payload: String {
        switch self {
        case .commit(let hash): Self.prefix + "commit:" + hash
        case .localBranch(let name): Self.prefix + "local:" + name
        case .remoteBranch(let name): Self.prefix + "remote:" + name
        }
    }

    init?(payload: String) {
        guard payload.hasPrefix(Self.prefix) else { return nil }
        let rest = payload.dropFirst(Self.prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let value = String(rest[rest.index(after: colon)...])
        guard !value.isEmpty, !value.hasPrefix("-") else { return nil }
        switch rest[..<colon] {
        case "commit": self = .commit(value)
        case "local": self = .localBranch(value)
        case "remote": self = .remoteBranch(value)
        default: return nil
        }
    }
}

/// What dropping one operand on another can mean. Every one of these is also a menu item, and every
/// one opens a preview before it does anything.
enum IDEGitDropAction: Equatable, Sendable {
    case merge(source: String, into: String)
    case rebase(branch: String, onto: String)
    case cherryPick(commit: String, onto: String)
    case moveBranch(String, to: String)

    var title: String {
        switch self {
        case .merge(let source, let destination): "Merge \(source) into \(destination)…"
        case .rebase(let branch, let onto): "Rebase \(branch) onto \(onto)…"
        case .cherryPick(let commit, let destination): "Cherry-pick \(commit.prefix(7)) onto \(destination)…"
        case .moveBranch(let name, let target): "Move \(name) to \(target.prefix(7))…"
        }
    }

    static func actions(dragging operand: IDEGitOperand, onto target: IDEGitOperand) -> [IDEGitDropAction] {
        switch (operand, target) {
        case (.localBranch(let source), .localBranch(let destination)) where source != destination:
            return [.merge(source: source, into: destination), .rebase(branch: source, onto: destination)]
        case (.remoteBranch(let source), .localBranch(let destination)):
            return [.merge(source: source, into: destination), .rebase(branch: destination, onto: source)]
        case (.commit(let hash), .localBranch(let destination)):
            return [.cherryPick(commit: hash, onto: destination)]
        case (.localBranch(let name), .commit(let hash)):
            return [.moveBranch(name, to: hash)]
        default:
            return []
        }
    }
}

/// A preview put into words: the headline, what will happen, what to look out for, and whether the
/// confirm button is a destructive one. Pure, so the wording is tested.
struct IDEGitOperationSummary: Equatable {
    var title: String
    var confirmTitle: String
    var facts: [String] = []
    var warnings: [String] = []
    var conflictFiles: [String] = []
    /// Nothing to do, or a refusal: the confirm button is disabled.
    var canConfirm = true
    /// Rewrites history or leaves commits behind: the confirm button is red.
    var isDestructive = false

    static let conflictListLimit = 8

    init(_ preview: GitOperationPreview, currentBranch: String?, hasLocalChanges: Bool) {
        let source = preview.sourceName
        let destination = preview.destinationName
        let short = { (value: String) in value.count >= 40 && value.allSatisfy(\.isHexDigit) ? String(value.prefix(7)) : value }
        let commits = Self.plural(preview.commitCount, "commit")
        var branchToCheckOut: String?

        switch preview.kind {
        case .merge:
            title = "Merge \(source) into \(destination)"
            confirmTitle = "Merge"
            branchToCheckOut = destination
            if preview.isUpToDate {
                facts.append("Nothing to merge: \(destination) already contains \(source).")
                canConfirm = false
            } else if preview.isFastForward {
                facts.append("Fast-forward: \(destination) moves forward by \(commits) and no merge commit is made.")
            } else {
                facts.append("\(commits.capitalizedFirst) from \(source) are added to \(destination) with a merge commit.")
            }
        case .rebase:
            title = "Rebase \(source) onto \(destination)"
            confirmTitle = "Rebase"
            branchToCheckOut = source
            if preview.isUpToDate {
                facts.append("Nothing to rebase: \(source) is already based on \(destination).")
                canConfirm = false
            } else {
                facts.append("\(commits.capitalizedFirst) of \(source) are replayed on top of \(destination) and get new hashes.")
            }
        case .cherryPick:
            title = "Cherry-pick \(short(source)) onto \(destination)"
            confirmTitle = "Cherry-Pick"
            branchToCheckOut = destination
            if preview.isUpToDate {
                facts.append("Nothing to do: \(destination) already contains this commit.")
                canConfirm = false
            } else {
                facts.append("A copy of \(preview.commits.first.map { "“\($0.subject)”" } ?? "the commit") is added on top of \(destination).")
            }
        case .moveBranch:
            title = "Move \(source) to \(short(destination))"
            confirmTitle = "Move Branch"
            if preview.isUpToDate {
                facts.append("\(source) is already there.")
                canConfirm = false
            } else if preview.isFastForward {
                facts.append("\(source) moves forward by \(commits). Nothing is left behind.")
            } else {
                facts.append("\(source) moves to \(short(destination)); \(Self.plural(preview.droppedCount, "commit")) only \(source) reaches "
                    + "are left behind. They stay in the reflog, but no branch points at them.")
                isDestructive = true
            }
            facts.append("Only the branch reference changes. Your working tree and the current branch are untouched.")
            if preview.notes.contains(where: { $0.contains("checked out") }) { canConfirm = false }
        }

        if preview.kind != .moveBranch, canConfirm, let branch = branchToCheckOut, branch != currentBranch {
            facts.append("This checks out \(branch) first.")
            if hasLocalChanges { warnings.append("You have uncommitted changes. They come along unless they conflict with \(branch).") }
        }
        if preview.kind == .rebase || preview.kind == .moveBranch, !preview.publishedOn.isEmpty, canConfirm {
            let where_ = preview.publishedOn.prefix(3).joined(separator: ", ")
            warnings.append("Commits this rewrites or leaves behind are already on \(where_). A force push will be needed to publish the result.")
            if preview.kind == .rebase { isDestructive = true }
        }
        if canConfirm, preview.kind != .moveBranch {
            switch preview.conflictedFiles {
            case .some(let files) where files.isEmpty:
                facts.append(preview.conflictsAreApproximate
                    ? "No conflicts predicted (a rebase replays one commit at a time, so this is an estimate)."
                    : "No conflicts predicted.")
            case .some(let files):
                conflictFiles = Array(files.prefix(Self.conflictListLimit))
                warnings.append("\(Self.plural(files.count, "file")) would conflict" + (preview.conflictsAreApproximate ? " (an estimate)" : "")
                    + ". You resolve them in the merge tool.")
            case .none:
                warnings.append("Git could not predict conflicts here.")
            }
        }
        for note in preview.notes where !note.contains("checked out") || preview.kind == .moveBranch {
            if !facts.contains(note) { warnings.append(note) }
        }
    }

    private static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
