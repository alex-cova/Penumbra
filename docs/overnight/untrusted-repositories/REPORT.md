# Untrusted repositories running programs (D-6)

- **Starting commit:** `deef0de`
- **Branch:** `claude/project-thread-iwk6xe` (local commits only, nothing pushed)
- **Scope:** defect D-6 of `docs/overnight/regression-prevention/REPORT.md`, and other ways a repository nobody has
  trusted could start a program when Umbra only reads it.

## Findings

Reproduced with `/usr/bin/git` 2.43 on Linux and repositories whose program leaves a marker file.

| What ran the program | Known before |
|---|---|
| A filter in an included file, added later to one, in `config.worktree`, or in a config that is not UTF-8 | Yes, D-6 |
| A filter of a submodule, at any depth, when `status` looks inside it | No |
| A filter whose name holds a `=`, is empty, or is not UTF-8 | No |
| A filter when the opened folder is a folder of the repository, or is itself a git directory. An ordinary clone can contain the second | No |
| The `post-index-change` hook, on a plain `git diff` | No |
| `gpg.program`, on `log` and `show`, when the repository sets `log.showSignature` | No |
| `remote.<name>.uploadpack`, when a partial clone lacks an object | No |

Read in source: views that asked for a file's history or blame before the Git model had loaded, agent snapshots and the
creation of agent worktrees used a runner without any protection.

## Root cause

Umbra worked out by itself, from the text of `.git/config`, what git would run. Git reads more files than that one, and
starts more than filters. When in doubt the old code went on as if there was nothing to run.

## Changes

- `GitUntrustedAccess` (new, GitIntelligence) asks git for the config with its scope, in the repository and its submodules,
  and builds environment variables that switch those programs off. If git cannot say, or a filter cannot be switched off,
  the command fails.
- `IDEGitTrustRunner` applies it to every command except `config` and `rev-parse`, which start nothing.
- `executableExposure()`, the list in "Trust This Repository?", uses the same reading. It now also names submodules' programs
  and hooks, `protocol.ext.allow`, `submodule.<name>.update = !…`, `gpg.ssh.defaultKeyCommand` and config hooks.
- Git lookups without a runner get the protected one. Creating an agent worktree asks for trust, because it runs the checkout
  hook and filters.

## What users will notice

- A repository whose submodules have their own hooks or filters is asked about once, before the first change.
- In a repository that was not trusted, starting an agent worktree can ask the same question.
- Git LFS files may show as modified until the repository is trusted, as before.

## Cost

While nothing changes, a command in an untrusted repository costs a few file attribute reads. After a change to the config or
the index, the next one runs three more git commands. A repository whose config includes another file pays for those three
every time until it is trusted.

## Tests

`GitUntrustedAccessTests` (9, new), `IDEGitTrustRunnerTests` (10, from the regression-prevention branch without the skips,
two new), and additions to `GitExecutableExposureTests`. Each case in `GitUntrustedAccessTests` first runs protected and then
shows that plain git does run the program.

- Linux, Swift 6.2.3, a scratch package with `GitIntelligence`, `SubprocessKit` and the runner: 92 tests, 0 failures.
- macOS, git 2.54.0 (Apple Git-157), both packages build: 305 library tests selected by `Git` pass. Of the app tests selected
  by `Git|IDEAgentTabsTests|IDEAgentWork|IDEAgentSnapshot`, 452 XCTest and 54 Swift Testing cases pass, none fail and 2 skip
  (they need `UMBRA_AGENT_OLLAMA_MODEL` and `UMBRA_GIT_COST_REPO`). The full suites were not run. The app package needed
  `--build-system native`, because the Metal toolchain is not installed there.

## Integration

- `IDEGitTrustRunnerTests.swift` is also on the regression-prevention branch, with the skips. Keep this version.
- `docs/overnight/regression-prevention/evidence/git-trust-trial-fix.diff` is superseded; do not apply it.
- `executableExposure()` now throws. `filterOverrides()` and `GitConfigOverridingRunner` are gone.

## Not verified

- Config hooks (`hook.<name>.command`) are not covered by a test. They are switched off with
  `hook.<name>.enabled=false`.
- The app was not driven by hand, and the cost on a large repository was not measured.
- Resolving a conflict in the merge view stages the file without the trust question (as before).
