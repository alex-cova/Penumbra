# Architecture and reliability audit

Umbra is a SwiftUI shell around a custom AppKit editor, rather than an AppKit text storage adapter. App state assembles package-local services. The root manifest separates shared editor/language contracts, native semantic systems, grammars and rendering. Umbra depends on root libraries and service packages. The inspected manifest edges point from shell to libraries; no package dependency cycle surfaced during builds. Cross-module runtime ownership is the material risk.

```mermaid
flowchart LR
    UI["SwiftUI workspace and AppKit responders"] --> WS["Workspace and feature state"]
    WS --> Editor["Penumbra buffers, layout and rendering"]
    WS --> Providers["Native providers and external language hosts"]
    WS --> Tools["Project, Git, database and agent services"]
    Editor --> Syntax["Tree-sitter and grammar packages"]
    Providers --> Processes["SubprocessKit and protocol transports"]
    Tools --> Processes
    Tools --> Persistence["Workspace files, result stores and Keychain"]
    Editor --> Persistence
```

## Production paths

| Workflow | User-to-result path | Boundary or gap |
| --- | --- | --- |
| Edit and save | Menu/responder or AppKit input → TextView and PieceTree → layout/Tree-sitter → host document → Workspace save and recovery | Direct changes are covered by scenario tests. Incremental fold parity and display latency fail or remain open |
| Find and bulk edits | Find panel → Workspace → intelligence controller → ProjectSearchEngine → planner → diff approval → workspace edit / undo | Dirty buffers are included. Project revisions fence publication, but detached planning outlives cancellation |
| Explorer exclusions | Context menu → Workspace → shared IDEExcludedFolderStore → file/palette filters and language service invalidation | App-local JSON, shared by windows. Store suppresses persistence errors and nominally accepts an unsaved mark |
| Java/Swift/TypeScript intelligence | Editor trigger → host/registry → language-specific support → index / parser / provider → semantic styling or panels | Native tiers give useful results before external tooling. Overlapping native/LSP features need stable precedence and generation tests at workspace changes |
| External LSP | Settings/trust → IDELanguageServerHost → SubprocessKit and OutputBridge → LanguageServerClient → sync/capabilities/diagnostics → editor or Problems | Explicit start/restart/stop and request deadlines. Normal pipe delivery uses an unbounded AsyncStream, whose backlog is unknown |
| Build/test/debug | Sidebar, gutter or Run → IDEWorkspace + selected provider → project trust and subprocess / DAP / Java debug → log/result store / Problems → navigation | One real-toolchain Xcode fixture imports a failed case without location. The current app probe navigates to a multiline assertion in a different fixture. The Swift DAP path fails its breakpoint fixture due to a path spelling mismatch. Xcode provider explicitly returns false for `canDebug` at `IDEXcodeRunProvider.swift:117`. SwiftPM LLDB evidence does not cover Xcode targets |
| GitHub | Welcome/File/palette or sidebar → browse/publish model → typed OAuth/REST → repo selection/cache → Git setup and mutation lane → progress/outcome | Bounded typed read client and per-account isolation. Write approval must travel through the actual Git command |
| SQL and Mongo | Sidebar/console → DatabaseSupport → connection/session → result-store snapshots → grid/transaction edits | Driver code and bounded spill store exist. SQLite chart handoff timing and external-driver transport verification remain open |
| Native AI/ACP | Agent workspace → provider or adapter → in-process APIs or ACP subprocess → tool/approval routing → transcript/workspace diff/snapshots | Fixture-backed ACP flow. Local/remote model behavior, terminal cancellation, and subscription account state still require explicit verification |

## Ownership and concurrency

- `IDEWorkspace.swift` is 6,918 lines and connects preferences, open/close, editor panes, terminal, exclusions, menus, Git and project changes. Its manual invalidation fan-out at lines 5783–5800 makes omitted teardown or stale ordering observable as source results in a new workspace. Own project transitions in one tested transaction and keep cancellation semantics local to each subsystem. File length alone is not a reason to split it.
- The app already has scoped collaborators, including `IDEGitHubPublishWorkspace`, language host, terminal registry and recovery store. Use their seams for deterministic tests of cancellation while a mutation is queued. Checked continuations in the Git wrapper require each path to complete exactly once. Existing tests cover closed project cancellation, not retargeting during queued work.
- The build emitted actor-isolation diagnostics in test and benchmark code. Strict Swift 6 mode in manifests did not eliminate these diagnostics in the observed Swift 6.4.2 build. `OutputBridge` at `IDELanguageServerHost.swift:442` is an `@unchecked Sendable` holder. Its locks are reviewable; concurrency escape-hatch counts are review inputs, not demonstrated races. No deadlock was reproduced.
- MainActor exclusion persistence performs synchronous small JSON reads/writes and content stamp checks. The project replace planner moves I/O off actor but lacks an owned cancellation lifecycle. Measure both with instrumented call counts before optimizing.
- The prior report documents a selection-overlay retention fix at `ab99a8f2`, already in baseline. Current 30 window tests include host retention. They do not bound RSS after repeated project/document, PTY, DB or AI churn.
- Local agent/client choices, native versus LSP providers, JDWP versus DAP, and SwiftPM versus Xcode are purposeful paths with different capabilities. A type named `LLDBDAPSpike` is called from production, so its name alone does not identify abandoned code. No other local feature branch contains commits outside HEAD. The audit harness grew sharply, but lives under an explicit `Audit` subtree; keep its execution opt-in and packaging behavior testable.

## Trust, data integrity and operations

- GitHub, database and agent credential stores use Security.framework. Tests frequently inject memory stores. The [GitHub progress report](../../github/PROGRESS.md) also records a historical Developer ID Keychain probe and its entitlement fallback. Current signed-build credential migration, deletion and missing-entitlement behavior were not exercised.
- GitHub transport uses fixed authorities, typed errors, private account cache and byte limits. Publish crosses a distinct Git credentials boundary. The ownership gap is [WIP-001](FINDINGS.md#wip-001--p1--bind-publish-to-the-approved-push-destination-and-commit). A source scrubber exists for some agent output patterns. Logs, transcript persistence and child environment inheritance have not had a comprehensive synthetic-secret audit across adapters and database drivers.
- Gradle, Maven, SwiftPM, Xcode, npm, Git and language hosts use subsystem consent paths. User refusal and workspace changes have different lifecycles. Treat a cross-subsystem trust claim as open until the same deny/close checklist exercises every launcher. SubprocessKit tests cover bounded collection and local process behavior including WIP controls. Service-specific process groups still need end-to-end stop verification.
- Recovery store writes versioned manifests and bodies, validates load and reports corrupt entries. Current tests cover write/read and quarantines. App crash while saving, restart, external edits and multi-window recovery require a production session fixture before a release claim. The modern database result store spills chunks and enforces row/byte limits, superseding historical reports of universal full in-memory materialization. Driver-specific cancellation and spool cleanup still need live tests.
