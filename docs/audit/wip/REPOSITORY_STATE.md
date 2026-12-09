# Repository state

Snapshot 2026-12-09, local refs. The audited checkout is `development` at `2bd98d9d17646884339a0e367b0a103ad559ee8c`. No remote refresh was performed. Before the audit there were 110 modified tracked files, all unstaged, and 12 untracked files. The tracked working diff is 10,033 insertions and 1,537 deletions. The worktree, branch and index were preserved.

| Comparison | Meaning | Result |
| --- | --- | --- |
| `origin/main...HEAD` | Remote default branch as recorded locally | Merge base `fbc3a5d2a40a81c820e7b2123dd1552e1d0d8b78`; 0 behind, 83 ahead |
| `origin/development...HEAD` | Integration branch comparison | `5a6e8b62` is the direct ancestor; 0 behind, 7 ahead; 42 files, +3,005/−289 |
| `HEAD` vs working tree | Dirty capability audit and engineering changes | 110 tracked + 12 untracked. No staged changes |
| Local `main` vs `origin/main` | Local default-named branch is stale | `249be098`, 18 behind |
| Archive of `HEAD` | Clean pre-dirty executable baseline | Built Umbra in an isolated directory from `git archive`; this excludes all 122 dirty paths |

The last seven commits are `5499cf5e` (serialized GitHub tests), `29b68e2f` (typed, bounded GitHub reads), `0e9b5afb` (installation status and typed failures), `cf256af2` (stable selection and shared worktree config), `467d88bc` (browse/clone), `f0159f0e` (smoke documentation) and `2bd98d9d` (publish). The preceding inlay/Code Vision sharing, memory-retention fix, Java inspection scheduling and Gradle log/test work are part of the integration baseline. Small Java and generic Git changes in the seven commits appear in the raw inventory.

## Change groups

| Module / layer | Purpose | Risk | Completion evidence |
| --- | --- | --- | --- |
| GitHub App adapters, Git repository, Git status and watcher | Read coordination, installation browsing, clone, publish, shared config observation | High, external writes | Fixtures and local push exist. Publish approval invariant and live create remain open |
| Penumbra AppKit input, Find, command palette, line layout | Stale query rejection, replacement, keymap focus, bracket emphasis, accessibility and inline completion | High, core editing | Fresh suite has one inconsistent fold snapshot. Focused controller and editor tests pass within their scopes |
| EditorIntelligence indexing/search, app Explorer and palette | Excluded folders, symlink browsing, path validation, project-change invalidation | High, filesystem and shared indexes | Traversal tests exist. Exclusion write failure independently reproduced |
| Java intelligence and Spring | Extract variable, module-aware member search, inference/scanning, structural search, JUnit reports, endpoint providers | High, edits and semantics | Fixtures and app probes exist. Refactoring does not have broad compiler and failure-path parity |
| Swift/TypeScript analysis and LSP | Exclusion-aware indexing, Swift completion quality, request cancellation and deadline, server options | High, shared async state | Native and fake-server fixtures. Runtime coverage varies by server |
| Umbra Run, Workspace, Debug, Projects and result presentation | Build/run and rerun, Swift/Xcode failure parsing and navigation, JDWP/DAP lifecycle | High | Real Xcode test count import works, but new failure-location assertion failed. Other build-system evidence is scoped |
| SubprocessKit, Terminal and workspace panels | Process spawn controls, debugger output, streaming and terminal interactions | High, lifecycle | Local fixture evidence; long-session retained memory and cross-tool termination need measurement |
| Settings, menus and shared services | Keymap validation, menu dispatch, terminal navigation, shared stores | Medium | Controller coverage; system shortcut and VoiceOver verification remains open |
| Audit harnesses and docs | Isolated app window scripts, capability matrix and reports | Medium, evidence provenance | Most dirty added lines are probe or matrix material. No production-readiness inference from their presence |

Git ancestry shows all other local branch tips are reachable from HEAD, including the ACP chunk branches, Markdown fixes, editor plan stack, and Swift preview/project wizard. That establishes ancestry only. The one attached agent worktree points to `0900015b`; Git also records one missing, prunable detached worktree. Neither was touched. The loaded audit docs show conflicting snapshots of exclusions, symlinks and Xcode navigation. Use the latest reproducible fixture and current call path for each claim.

## Package and CI boundaries

Root SwiftPM tools 6.0 declares macOS 14. Umbra tools 6.2 requires macOS 26. Root includes Penumbra, language grammars, SourceKit-adjacent and native intelligence, Git/SubprocessKit, the smoke test and PerfHarness. Umbra consumes the root and AgentKit, MLX, Apple, DatabaseKit, DiagramKit, Sparkle, xcode-project-format, and a checked-in Ghostty VT XCFramework. Lockfiles exist separately. The manifests include local vendored dependencies and remote pins. `.gitmodules` is empty and the index has no gitlinks. Release packaging uses [build-app.sh](../../../Scripts/build-app.sh). [editor-ci.yml](../../../.github/workflows/editor-ci.yml) separates editor, Java, agents, Umbra and XCUITest. Pages/web releases have separate workflows.

[Evidence and full path inventory](EVIDENCE.md)

## Documentation reconciliation

- [Umbra README](../../../Umbra/README.md) describes an editor with Sublime-style basics. The app also wires native project/build systems, provider configuration, database tooling, debug adapters and workspace recovery. Support statements should identify the implemented tier by language and project system.
- [Website feature list](../../../umbraweb/app/page.tsx#L27) mostly maps to source, including Metal fallback, memory-mapped storage and native language intelligence. Xcode targets are excluded by the debug provider, large-file policy disables expensive features and switches to read-only, and native Java only matched a subset of the synthetic javac oracle. The site's broad latency/memory language at line 174 lacks delivered-app and long-session verification.
- The earlier capability audit marked one Xcode failure navigation window probe VERIFIED. This audit's real-toolchain test repeatedly imported the failed row without a location. Different entry points and test shapes need separate evidence; the old probe cannot override current failing reproduction.
- [CI documentation](../../CI.md) describes the Umbra suite exception for live ACP. The current script also excludes `IDEConcurrentEditStressTests`, which passed once when executed separately. The root CI workflow builds the suite and runs selected tests. Its green result cannot be treated as a complete root test pass.
- [GitHub progress](../../github/PROGRESS.md) says account, branch and commit changes void publish approval. The separation between the final check and the later queued write leaves that guarantee open. Prior live sign-in and signed Keychain observations do not cover publish.
- Existing database and editor audit files include historical failures and performance numbers from other configurations. Current source shows spill/limits for database results, opt-in large-file tiers, and different isolated measurement boundaries. Keep dates, toolchains and workload labels next to any quoted figures.
