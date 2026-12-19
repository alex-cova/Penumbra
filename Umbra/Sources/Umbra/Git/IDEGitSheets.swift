import Foundation
import GitIntelligence
import Observation

/// A sheet the git features show in the window's root view. One is on screen at a time; the rest
/// wait their turn in `IDEGitSheetQueue`.
enum IDEGitSheet: Identifiable {
    case credential(IDEGitCredentialRequest)
    case smartCheckout(IDEGitSmartCheckoutRequest)
    case update(IDEGitUpdateRequest)
    case push(IDEGitPushRequest)
    case textPrompt(IDEGitTextPrompt)
    case confirm(IDEGitConfirmation)
    case deleteMerged(IDEGitDeleteMergedRequest)
    case stash(IDEGitStashRequest)
    case reset(IDEGitResetRequest)
    case rebase(IDEGitRebaseRequest)
    case operation(IDEGitOperationRequest)
    case undo(IDEGitUndoRequest)
    case newWorktree(IDEGitNewWorktreeRequest)
    case commitChecks(IDEGitCommitChecksRequest)
    case clone(IDEGitCloneRequest)
    case githubBrowse(IDEGitHubBrowseRequest)
    case githubPublish(IDEGitHubPublishRequest)

    var id: String {
        switch self {
        case .credential(let value): "credential-\(value.id)"
        case .smartCheckout(let value): "smart-\(value.id)"
        case .update(let value): "update-\(value.id)"
        case .push(let value): "push-\(value.id)"
        case .textPrompt(let value): "text-\(value.id)"
        case .confirm(let value): "confirm-\(value.id)"
        case .deleteMerged(let value): "merged-\(value.id)"
        case .stash(let value): "stash-\(value.id)"
        case .reset(let value): "reset-\(value.id)"
        case .rebase(let value): "rebase-\(value.id)"
        case .operation(let value): "operation-\(value.id)"
        case .undo(let value): "undo-\(value.id)"
        case .newWorktree(let value): "new-worktree-\(value.id)"
        case .commitChecks(let value): "checks-\(value.id)"
        case .clone(let value): "clone-\(value.id)"
        case .githubBrowse(let value): "github-browse-\(value.id)"
        case .githubPublish(let value): "github-publish-\(value.id)"
        }
    }
}

@MainActor
@Observable
final class IDEGitSheetQueue {
    private(set) var current: IDEGitSheet?
    @ObservationIgnored private var pending: [IDEGitSheet] = []

    func present(_ sheet: IDEGitSheet) {
        if current == nil {
            current = sheet
        } else if case .confirm = sheet, case .githubPublish? = current {
            // Publishing is waiting for the answer (the trust question), as git does for credentials.
            pending.insert(current!, at: 0)
            current = sheet
        } else if case .credential = sheet {
            // A git command is blocked on this answer, and it may be the one a sheet underneath
            // started (Clone, Push): it goes first, and the sheet it interrupted comes back after.
            pending.insert(current!, at: 0)
            current = sheet
        } else {
            pending.append(sheet)
        }
    }

    /// The sheet with `id` is done (the user answered it). A stale id is ignored.
    func finish(_ id: String) {
        guard current?.id == id else { return }
        current = pending.isEmpty ? nil : pending.removeFirst()
    }

    /// The system dismissed the current sheet (Esc, a click outside): it counts as Cancel.
    func dismissCurrent() {
        guard let current else { return }
        Self.cancel(current)
        finish(current.id)
    }

    /// The project closed or changed: nothing waiting may keep a git command blocked.
    func cancelAll() {
        let all = ([current] + pending).compactMap { $0 }
        current = nil
        pending = []
        for sheet in all { Self.cancel(sheet) }
    }

    private static func cancel(_ sheet: IDEGitSheet) {
        switch sheet {
        case .credential(let request): request.resolve(.cancel)
        case .confirm(let confirmation): confirmation.onCancel?()
        case .githubBrowse(let request): request.model.stop()
        case .githubPublish(let request): request.model.cancel()
        default: break
        }
    }
}

// MARK: - Requests

/// A password, passphrase or confirmation git (or ssh) is waiting for. It is answered once.
@MainActor
final class IDEGitCredentialRequest: Identifiable {
    let id = UUID()
    let prompt: String
    let kind: IDEGitCredentialPromptKind
    private var continuation: CheckedContinuation<IDEGitAskPassReply, Never>?

    init(prompt: String, continuation: CheckedContinuation<IDEGitAskPassReply, Never>) {
        self.prompt = prompt
        self.kind = IDEGitCredentialPromptKind.classify(prompt)
        self.continuation = continuation
    }

    func resolve(_ reply: IDEGitAskPassReply) {
        continuation?.resume(returning: reply)
        continuation = nil
    }

    func answer(_ text: String) { resolve(IDEGitAskPassReply(answer: text, cancelled: false)) }
}

/// A checkout git refused because local changes are in the way.
struct IDEGitSmartCheckoutRequest: Identifiable {
    let id = UUID()
    /// The local branch, or the remote-tracking branch (`origin/feature`) when `isRemote`.
    let branch: String
    let isRemote: Bool
    let files: [String]
}

struct IDEGitUpdateRequest: Identifiable {
    let id = UUID()
    let branch: String?
    let upstream: String?
    let strategy: GitPullStrategy
}

struct IDEGitPushRequest: Identifiable {
    let id = UUID()
    let branch: String
    let remotes: [String]
    let remote: String
    let targetBranch: String
    /// The branch has no upstream yet, so the push sets one.
    let setsUpstream: Bool
}

struct IDEGitTextPrompt: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let placeholder: String
    var initial: String = ""
    let confirmTitle: String
    /// A reason the text cannot be used, or nil when it can.
    var validate: (String) -> String? = { $0.trimmingCharacters(in: .whitespaces).isEmpty ? "Enter a name." : nil }
    let action: @MainActor (String) -> Void
}

struct IDEGitConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    var isDestructive = false
    let action: @MainActor () -> Void
    /// Runs when the sheet goes away without the confirm button (Cancel, Esc, the project closing).
    var onCancel: (@MainActor () -> Void)?
}

struct IDEGitCloneRequest: Identifiable {
    let id = UUID()
    let model: IDEGitCloneModel
}

struct IDEGitHubPublishRequest: Identifiable {
    let id = UUID()
    let model: IDEGitHubPublishModel
}

struct IDEGitHubBrowseRequest: Identifiable {
    let id = UUID()
    let model: IDEGitHubBrowseModel
}

struct IDEGitCommitChecksRequest: Identifiable {
    let id = UUID()
    let findings: [IDEGitCommitFinding]
    let options: IDEGitCommitOptions
    let message: String
}

/// A merge, rebase, cherry-pick or branch move, previewed and waiting for a yes.
struct IDEGitOperationRequest: Identifiable {
    let id = UUID()
    let preview: GitOperationPreview
    let summary: IDEGitOperationSummary
}

/// Taking back something Umbra did, with what that would change and what stands in the way.
struct IDEGitUndoRequest: Identifiable {
    let id = UUID()
    let record: GitOperationRecord
    let assessment: GitUndoAssessment
}

struct IDEGitResetRequest: Identifiable {
    let id = UUID()
    let hash: String
    let shortHash: String
    let subject: String
    let branch: String?
    /// Remote branches that already hold the commits the reset would drop.
    let publishedOn: [String]
}

struct IDEGitRebaseRequest: Identifiable {
    let id = UUID()
    let base: String
    /// The commits oldest first, as git replays them.
    let steps: [GitRebaseStep]
    /// Remote branches that already hold some of these commits: rewriting them needs a force push.
    let publishedOn: [String]
}

/// The history of a line range, listed in place of the log.
struct IDEGitLineHistory: Equatable {
    let path: String
    let startLine: Int
    let endLine: Int
    var entries: [GitLineHistoryEntry]
    var selectedHash: String?
    /// False until this range's log has applied, including an empty result.
    var hasLoaded = false
    /// What the range is, when it is a declaration ("method put(String, int)"), for the panel's heading.
    var title: String?
}

struct IDEGitStashRequest: Identifiable {
    let id = UUID()
    let branch: String?
    /// Untracked files exist, so "Include untracked files" matters.
    let hasUntracked: Bool
}

struct IDEGitDeleteMergedRequest: Identifiable {
    let id = UUID()
    let base: String
    let candidates: [String]
}
