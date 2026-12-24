import Foundation
import GitIntelligence
import Observation

/// Saved with the worker chat so review can find the exact base even after HEAD moves.
struct IDEAgentDelegation: Codable, Equatable, Sendable {
    let batchID: UUID
    let parentID: UUID
    let branch: String?
    let revision: String?
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var archived: Bool?
}

@MainActor
@Observable
final class IDEAgentWorkers {
    struct Assignment: Identifiable {
        let id = UUID()
        var prompt = ""
        var choice: IDEAIModelChoice
        var writes = false
    }

    private(set) var pending: [Assignment] = []
    private(set) var failures: [String] = []
    private(set) var running = 0
    private(set) var preparing = false
    private(set) var batchID = UUID()
    private var limit = 1
    private var parentID = UUID()
    private var root: URL?
    private var revision: String?
    var busy: Bool { preparing || running > 0 || !pending.isEmpty }

    func start(_ tasks: [Assignment], limit: Int, agent: IDEAgentController, parent: IDEAgentConversation? = nil) {
        guard !busy, let root = agent.projectRoot, !tasks.isEmpty, (1...4).contains(limit),
              tasks.allSatisfy({ !$0.choice.isACP && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return }
        self.root = root
        self.limit = limit
        batchID = UUID()
        parentID = agent.shown(parent).conversationID
        failures = []
        revision = nil
        pending = tasks
        pump(agent)
    }

    func cancelPending() {
        pending.removeAll()
    }

    // Serialize checkout creation (including manifest updates), then overlap the actual runs.
    private func pump(_ agent: IDEAgentController) {
        guard !preparing, running < limit, let next = pending.first, let root else {
            return
        }
        guard agent.projectRoot == root else {
            cancelPending()
            return
        }
        preparing = true
        Task { [weak agent] in
            defer {
                preparing = false
                if let agent { pump(agent) }
            }
            guard let agent else {
                return
            }
            await runNext(next, root: root, agent: agent)
        }
    }

    private enum CheckoutPrep {
        case stopped
        case failed
        case ready((path: URL, branch: String)?)
    }

    private struct CheckoutStopped: Error {}

    private func runNext(_ next: Assignment, root: URL, agent: IDEAgentController) async {
        guard agent.projectRoot == root, pending.first?.id == next.id else {
            return
        }
        switch await prepareCheckout(next, root: root, agent: agent) {
        case .stopped, .failed:
            return
        case .ready(let checkout):
            guard agent.projectRoot == root else {
                cancelPending()
                return
            }
            // Keep a checkout that finished during cancellation reachable, without sending.
            guard pending.first?.id == next.id || checkout != nil else {
                return
            }
            begin(next, checkout: checkout, root: root, agent: agent)
        }
    }

    private func prepareCheckout(
        _ next: Assignment, root: URL, agent: IDEAgentController
    ) async -> CheckoutPrep {
        do {
            guard agent.settings.hasAcceptedDisclosure(for: next.choice.provider) else {
                throw IDEAgentWorktreeStore.Failure.git("Allow sending to this provider in Agent settings first.")
            }
            return .ready(try await writingCheckout(next, root: root, agent: agent))
        } catch is CheckoutStopped {
            return .stopped
        } catch {
            return recordStartFailure(next, root: root, agent: agent, error: error)
        }
    }

    private func writingCheckout(
        _ next: Assignment, root: URL, agent: IDEAgentController
    ) async throws -> (path: URL, branch: String)? {
        guard next.writes else {
            return nil
        }
        guard let host = agent.host else {
            throw CheckoutStopped()
        }
        guard let repository = await GitRepository.discover(from: root, runner: host.agentGitRunner()) else {
            throw IDEAgentWorktreeStore.Failure.git("A writing worker needs a Git repository.")
        }
        // Filling the new folder runs the repository's checkout hook and filters.
        guard await host.agentConfirmGitTrust(repository) else {
            throw IDEAgentWorktreeStore.Failure.git("This repository was not trusted to run its hooks and configured programs.")
        }
        if revision == nil { revision = await repository.headCommit() }
        guard let revision else {
            throw IDEAgentWorktreeStore.Failure.git("Commit a starting revision before assigning writes.")
        }
        guard pending.first?.id == next.id, agent.projectRoot == root else {
            throw CheckoutStopped()
        }
        return try await agent.worktreeStore.create(
            repository: repository, title: "worker-" + next.id.uuidString.prefix(8), startPoint: revision)
    }

    private func recordStartFailure(
        _ next: Assignment, root: URL, agent: IDEAgentController, error: Error
    ) -> CheckoutPrep {
        guard pending.first?.id == next.id, agent.projectRoot == root else {
            return .stopped
        }
        pending.removeFirst()
        let message = "Could not start “\(next.prompt.prefix(60))”. \(error.localizedDescription)"
        failures.append(message)
        agent.conversations.first { $0.conversationID == parentID }?.appendError(message)
        return .failed
    }

    private func begin(
        _ next: Assignment, checkout: (path: URL, branch: String)?, root: URL, agent: IDEAgentController
    ) {
        let chat = agent.addConversation(selecting: false)
        chat.modelChoice = next.choice
        chat.rootOverride = checkout?.path
        chat.delegation = IDEAgentDelegation(
            batchID: batchID,
            parentID: parentID,
            branch: checkout?.branch,
            revision: checkout == nil ? nil : revision)
        chat.customTitle = "Worker · " + next.prompt.prefix(60)
        chat.setMode(next.writes ? .acceptEdits : .plan)
        if let checkout, let revision {
            chat.appendNotice("Editing \(checkout.branch) from \(revision.prefix(12)) · \(checkout.path.path)")
        } else {
            chat.appendNotice("Read-only research · \(root.path)")
        }
        guard pending.first?.id == next.id else {
            chat.appendNotice("Cancelled before sending.")
            return
        }
        pending.removeFirst()
        chat.submit(text: next.prompt)
        guard chat.isRunning else {
            chat.appendError("Worker could not start. Check provider consent and project access.")
            return
        }
        running += 1
        Task { [weak agent] in
            await chat.waitForWorker()
            running -= 1
            if let agent { pump(agent) }
        }
    }
}
