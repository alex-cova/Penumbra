import Foundation

/// Recording what an operation moved, taking it back safely, and reading the reflog.
extension GitRepository {
    static let recoveryNamespace = "refs/umbra/recovery"

    /// The directory the journal lives in: `<common git dir>/umbra`.
    public func journalDirectory() async -> URL {
        if let out = try? await readOnly(["rev-parse", "--git-common-dir"]) {
            let path = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                let base = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
                return base.appendingPathComponent("umbra", isDirectory: true)
            }
        }
        return gitDirectory.appendingPathComponent("umbra", isDirectory: true)
    }

    public func operationJournal() async -> GitOperationJournal {
        GitOperationJournal.journal(in: await journalDirectory())
    }

    // MARK: Snapshot and recording

    public func refSnapshot() async -> GitRefSnapshot {
        var snapshot = GitRefSnapshot()
        if let out = try? await readOnly(["for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/heads"]) {
            for line in out.text.split(separator: "\n") {
                guard let space = line.firstIndex(of: " ") else { continue }
                snapshot.branches[String(line[line.index(after: space)...])] = String(line[..<space])
            }
        }
        snapshot.head = await headCommit()
        if let out = try? await readOnly(["symbolic-ref", "--short", "-q", "HEAD"]) {
            let name = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
            snapshot.headBranch = name.isEmpty ? nil : name
        }
        return snapshot
    }

    /// Runs `body`; when it moved a branch or HEAD and finished (no merge or rebase is waiting for the
    /// user), writes a journal record and recovery references for the commits it left behind. A journal
    /// that cannot be written never fails the operation. A nil `retention` keeps no references: the
    /// record is still written, and undo works while git itself still has the old commits.
    public func journaled<T: Sendable>(
        _ title: String, retention: TimeInterval?, _ body: () async throws -> T
    ) async throws -> T {
        let before = await refSnapshot()
        let result = try await body()
        if self.state().operation == nil {
            let after = await refSnapshot()
            if var record = GitOperationRecord.make(title: title, before: before, after: after, retention: retention) {
                if retention != nil { record.recoveryRefs = await writeRecoveryRefs(for: record) }
                let dropped = await operationJournal().append(record)
                for old in dropped { await removeRecoveryRefs(old.recoveryRefs) }
            }
        }
        return result
    }

    private func writeRecoveryRefs(for record: GitOperationRecord) async -> [String] {
        var written: [String] = []
        for (index, hash) in record.commitsToKeep.enumerated() {
            let name = "\(Self.recoveryNamespace)/\(record.id.uuidString.lowercased())/\(index)"
            if (try? await mutate(["update-ref", "-m", "umbra: keep before \(record.title)", name, hash])) != nil {
                written.append(name)
            }
        }
        return written
    }

    func removeRecoveryRefs(_ names: [String]) async {
        for name in names where name.hasPrefix(Self.recoveryNamespace + "/") {
            _ = try? await mutate(["update-ref", "-d", name])
        }
    }

    /// Drops the recovery references of records past their retention; their lines stay in the history.
    @discardableResult
    public func pruneRecovery(now: Date = Date()) async -> Int {
        let expired = await operationJournal().expireRecovery(now: now)
        for record in expired { await removeRecoveryRefs(record.recoveryRefs) }
        return expired.count
    }

    // MARK: Undo

    private static func describe(_ kind: GitOperationKind) -> String {
        switch kind {
        case .cherryPick: "cherry-pick"
        case .applyMailbox: "patch application"
        default: kind.rawValue
        }
    }

    public func assessUndo(_ record: GitOperationRecord) async -> GitUndoAssessment {
        var blockers: [String] = []
        var warnings: [String] = []
        var steps: [GitUndoAssessment.Step] = []

        if record.undoneAt != nil { blockers.append("This was already undone.") }
        if let operation = self.state().operation {
            blockers.append("A \(Self.describe(operation.kind)) is in progress. Finish or abort it first.")
        }
        let current = await refSnapshot()

        // Everything the operation left behind must still be there.
        for hash in record.commitsToKeep where (try? await readOnly(["cat-file", "-e", hash + "^{commit}"])) == nil {
            blockers.append(record.isBackedUp
                ? "The old state (\(hash.prefix(7))) is no longer in the repository: its recovery reference expired and git collected it."
                : "The old state (\(hash.prefix(7))) is no longer in the repository: git collected it, and no backup reference was kept for it.")
        }

        for change in record.branchChanges {
            let now = current.branches[change.name]
            if now != change.after {
                if change.after == nil {
                    blockers.append("\(change.name) exists again (at \(now.map { String($0.prefix(7)) } ?? "?")), so it cannot be restored over it.")
                } else if now == nil {
                    blockers.append("\(change.name) was deleted outside this operation since.")
                } else {
                    blockers.append("\(change.name) has moved since (now at \(String(now!.prefix(7)))): it was changed outside this operation.")
                }
                continue
            }
            let isCurrent = current.headBranch == change.name
            switch (change.before, change.after) {
            case (let before?, _?):
                steps.append(isCurrent ? .resetCurrent(to: before) : .moveBranch(name: change.name, from: change.after!, to: before))
            case (let before?, nil):
                steps.append(.createBranch(name: change.name, at: before))
            case (nil, let after?):
                if isCurrent {
                    blockers.append("\(change.name) was created by this operation and is checked out now: switch away first.")
                } else {
                    steps.append(.deleteBranch(name: change.name, expecting: after))
                }
            case (nil, nil):
                break
            }
            if let after = change.after {
                let remotes = await remoteBranchesContaining(after)
                if !remotes.isEmpty {
                    let names = remotes.prefix(2).joined(separator: ", ")
                    warnings.append("\(change.name) at \(after.prefix(7)) is already on \(names). Undoing it here does not touch the remote, and sharing the result will need a force push.")
                }
            }
        }

        // A move of detached HEAD with no branch involved.
        if record.branchChanges.isEmpty, let before = record.headBefore, record.headAfter != before {
            if current.headBranch != nil || current.head != record.headAfter {
                blockers.append("HEAD has moved since (now at \(current.head.map { String($0.prefix(7)) } ?? "nothing")).")
            } else {
                steps.append(.resetCurrent(to: before))
            }
        }

        // Moving the checked-out branch must not take uncommitted work with it.
        if let target = steps.compactMap({ step -> String? in if case .resetCurrent(let to) = step { return to } else { return nil } }).first,
           let head = current.head {
            let changed = Set((try? await readOnly(["diff", "--name-only", "-z", head, target, "--"]).text.split(separator: "\0").map(String.init)) ?? [])
            let dirty = ((try? await status()) ?? []).filter { !$0.isUntracked && !$0.isIgnored }.map(\.path)
            let clash = dirty.filter { changed.contains($0) }.sorted()
            if !clash.isEmpty {
                let shown = clash.prefix(3).joined(separator: ", ") + (clash.count > 3 ? " and \(clash.count - 3) more" : "")
                blockers.append("Your uncommitted changes in \(shown) would be overwritten. Commit or stash them first.")
            }
        }

        if steps.isEmpty && blockers.isEmpty { blockers.append("Nothing to undo: the branches already match.") }
        return GitUndoAssessment(steps: blockers.isEmpty ? steps : [], blockers: blockers, warnings: warnings)
    }

    /// Takes `record` back, after checking again that nothing moved. Refuses rather than overwrite.
    public func undo(_ record: GitOperationRecord) async throws {
        let assessment = await assessUndo(record)
        guard assessment.isAvailable else {
            throw GitError.invalidRequest(assessment.blockers.first ?? "This cannot be undone.")
        }
        for step in assessment.steps {
            switch step {
            case .resetCurrent(let hash):
                _ = try await mutate(["reset", "--keep", hash, "--"])
            case .moveBranch(let name, let from, let to):
                _ = try await mutate(["update-ref", "-m", "umbra: undo \(record.title)", "refs/heads/\(name)", to, from])
            case .createBranch(let name, let hash):
                _ = try await mutate(["update-ref", "-m", "umbra: undo \(record.title)", "refs/heads/\(name)", hash, ""])
            case .deleteBranch(let name, let expected):
                _ = try await mutate(["update-ref", "-d", "refs/heads/\(name)", expected])
            }
        }
        await operationJournal().markUndone(record.id)
    }

    // MARK: Reflog

    /// `git reflog` of `ref`, newest first.
    public func reflog(_ ref: String = "HEAD", limit: Int = 300) async throws -> [GitReflogEntry] {
        guard !ref.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid reference.") }
        let out = try await readOnly(["log", "-g", "--date=unix", "-n", "\(limit)", "--format=%H%x1f%gD%x1f%gs%x1f%s", ref, "--"])
        var entries: [GitReflogEntry] = []
        for (index, line) in out.text.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
            let fields = line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4 else { continue }
            // `HEAD@{1700000000}`
            let stamp = fields[1].split(separator: "{").last?.dropLast().description
            let date = stamp.flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:)) ?? Date(timeIntervalSince1970: 0)
            entries.append(GitReflogEntry(index: index, hash: fields[0], date: date, message: fields[2], subject: fields[3]))
        }
        return entries
    }
}
