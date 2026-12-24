import Foundation
import GitIntelligence
import JavaIntelligence

/// The runner the Git model uses. While a repository is not trusted (`gitTrust`), every command runs
/// with the programs its own files name switched off (`GitUntrustedAccess`): `git status` and
/// `git diff` run a file's `filter.<name>.clean` to compare it with the index, so just opening a
/// repository would run that program. Once the user trusts the repository (the question
/// `confirmTrusted` asks before a change) the commands run unchanged, so staging applies the real
/// filter. When git cannot say what a repository would run, the command fails instead of running.
///
/// The answer is kept while the config files and the index it came from are unchanged. A repository
/// whose config includes another file is asked about before every command.
final class IDEGitTrustRunner: GitRunning, @unchecked Sendable {
    private let base: any GitRunning
    private let trust: ProjectTrustStore
    private let lock = NSLock()
    private var cache: [String: GitUntrustedAccess] = [:]

    init(base: any GitRunning, trust: ProjectTrustStore) {
        self.base = base
        self.trust = trust
    }

    func run(
        _ arguments: [String], in directory: URL, stdin: Data?, environment: [String: String]?,
        onProgress: GitProgressHandler?
    ) async throws -> GitOutput {
        guard !trust.isTrusted(directory), !GitUntrustedAccess.needsNoProtection(arguments) else {
            return try await base.run(arguments, in: directory, stdin: stdin, environment: environment, onProgress: onProgress)
        }
        let access = try await access(to: directory, environment: environment)
        return try await base.run(
            arguments, in: directory, stdin: stdin,
            environment: (environment ?? [:]).merging(access.environment) { _, protection in protection }, onProgress: onProgress)
    }

    private func access(to directory: URL, environment: [String: String]?) async throws -> GitUntrustedAccess {
        // A command with its own index (an agent snapshot) can see other submodules; it is not worth keeping.
        guard environment?["GIT_INDEX_FILE"] == nil else {
            return try await GitUntrustedAccess.inspect(directory, runner: base, environment: environment)
        }
        let key = directory.standardizedFileURL.path
        if let known = lock.withLock({ cache[key] }), known.isCurrent { return known }
        let found = try await GitUntrustedAccess.inspect(directory, runner: base)
        lock.withLock { cache[key] = found }
        return found
    }
}
