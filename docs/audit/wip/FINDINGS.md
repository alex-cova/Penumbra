# Prioritized findings

P0 covers data loss, crashes, severe correctness failures and critical security issues. P1 covers release blockers, P2 significant quality and integration gaps, P3 nonblocking debt, and P4 optional enhancements. No confirmed P0 incident was observed in the executed fixtures. Potential impact and observed impact are identified separately.

| ID | Level | Owner | Origin / confidence |
| --- | --- | --- | --- |
| WIP-011 | P1 | Swift debugger | Dirty WIP regression; identical fixture passes on clean HEAD |
| WIP-001 | P1 | GitHub publish | Introduced by committed publish, high source confidence; runtime mismatch path untested |
| WIP-002 | P1 | Penumbra folding | Intermittent, WIP origin unresolved |
| WIP-003 | P1 | Xcode test results | Clean HEAD failed earlier in the same failure workflow; WIP still loses location |
| WIP-004 | P1 | SQLite parameter prompt | Pre-existing, independently reproduced; the unconditional skip is dirty WIP |
| WIP-005 | P1 | Performance gate | Paired counter regressions measured; source change unresolved |
| WIP-006 | P2 | Explorer exclusion store | Introduced by dirty WIP, reproduced |
| WIP-007 | P2 | Project replacement | Source finding, cancellation debt, detached planner already in HEAD |
| WIP-008 | P2 | GUI verification | Local Automation Mode blocker, delivered-app verification gap |
| WIP-009 | P2 | Trust and lifecycle | Cross-subsystem verification gap, baseline architecture |
| WIP-010 | P3 | Build/concurrency diagnostics | Warnings reproduced on build, includes baseline code |

## WIP-001 · P1 · Bind Publish to the approved push destination and commit

Source: `Umbra/Sources/Umbra/GitHub/Publish/IDEGitHubPublishModel.swift:125-158,239-251`, `IDEGitHubPublishWorkspace.swift:42-48,55-65`, `Packages/GitIntelligence/Sources/GitIntelligence/Models/GitRemoteModels.swift:3-13`. Inspect the resume branch with a remote whose configured push destination differs from its fetch destination. The model compares only `fetchURL`, then supplies a named remote to the queued Git operation. Its last commit check also precedes the queued operation, whose source is a branch ref. Existing fixtures cover a taken name and normal push but do not establish this invariant.

Impact: the app can accept a destination different from the one shown or push a commit other than the one approved if the branch moves before the operation runs. No external push was performed for this finding. Complexity M. Dependency: Git mutation-lane contract. Accept when the effective push destination and approved commit are enforced within that lane or the action stops with a typed error. Regression tests need distinct fetch/push destinations, a delayed lane with branch movement, resume, and preservation of upstream configuration on the successful path.

## WIP-011 · P1 · LLDB product session can miss the initial breakpoint

Reproduce with `env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate`. WIP failed three times through the app's debugger session. The identical extended fixture passed against clean HEAD production sources, confirming a dirty-WIP regression. The target terminated before line 7, with no frames. The real baseline adapter smoke passed. Original clean HEAD passes the simpler test. Relevant paths are `Umbra/Tests/UmbraTests/DAPDebugSessionTests.swift:46-104`, `Umbra/Sources/Umbra/Debug/DAPDebugSession.swift:109-137,207-222`, and `LLDBDAPSpike.swift:403-420`. On clean HEAD the identical fixture failed with the same termination after only its breakpoint path was changed from the compile invocation’s `/var/…` spelling to `/private/var/…`. WIP calls `realpath` before sending source paths. This isolates a path spelling mismatch on the tested toolchain. Audit evidence does not establish whether every project root and debug-info producer uses that spelling.

Impact: breakpoint-based Swift debugging can appear to run straight through the chosen line. Fixture uses actual LLDB and a synthetic Swift program. Scope across real projects is open. Complexity M. Dependency: consistent breakout of debug info source paths, canonical paths and adapter generations. Accept when real LLDB reliably stops on the intended source line, then steps over, in and out and evaluates values. Cover both temporary-path spellings and stop during handshake. Keep the production path and direct adapter smoke tests.

## WIP-002 · P1 · Incremental SwiftUI fold snapshot can diverge

Reproduce with `swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours`. [The test](../../../Tests/PenumbraTests/IncrementalHighlightConsistencyTests.swift#L84) compares production incremental state to a freshly opened buffer at several scroll points. The first full WIP run failed and one of three isolated WIP runs failed. The decisive diff is the number of occurrences of several fold ranges. This does not independently establish stale colors or user-visible gutter behavior. The exact writer and origin are open. The two failed WIP runs have identical excess range occurrences, while three archived HEAD replays passed.

Impact: fold metadata after edits may differ from a fresh open. Complexity M. Dependency: preserve the test fixture and source generation tags. Accept when both render paths produce equivalent fold ranges after settled and burst edits, including duplicates only when the structure requires them. Retain repeated exposure plus a deterministic interleaving test that would fail for the identified writer.

## WIP-003 · P1 · Xcode failed-test rows can lose source location

Reproduce with `swift test --package-path Umbra --skip-build --filter testRealTemplateTestsPassWithTheRealToolchain`. The new fixture at `Umbra/Tests/UmbraTests/IDEXcodeTestFlowTests.swift:608-625` generates a project, runs Xcode, imports one deliberate failing assertion and requires its URL and line. Both are nil in full and focused WIP runs. The result reader at `IDEXcodeRunProvider.swift:344-401` relies on parsed failure location or a class file mapping. `Sources/SwiftIntelligence/Xcode/XcodeTestCommand.swift:242-248` looks for nested location nodes. Clean HEAD with the same assertions fails earlier because it imports no failed case. WIP advances that workflow but still cannot navigate. The running-app probe separately opens the line 4 assertion in an already-open project and source file. Different fixture shape and app state prevent treating this as the same test. Preserve the raw location details from both paths and compare them.

Impact: Test Results registers a failure without reliable navigation to its assertion. Complexity M. Dependency: raw XCTest and Swift Testing XCResult samples on supported Xcode releases. Accept when the URL and correct line survive real-toolchain import, reopen and selection, with graceful degraded output for unrecoverable locations. Keep the real-toolchain assertions and add parser coverage for both result schemas.

## WIP-004 · P1 · SQLite chart parameter prompt failure is hidden by a skip

On clean HEAD run `swift test --package-path Umbra --skip-build --filter IDESQLiteSourceTests`. `testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult` fails at clean `IDESQLiteSourceTests.swift:377` because the expected prompt is nil. Both the historical baseline and this audit reproduced it. WIP line 353 skips the whole test. The separate console test has historical mixed outcomes and passed the current focused run. Reason for the missing prompt remains open.

Impact: parameterized chart follow-up and source-result preservation lose coverage. Complexity M. Dependency: trace chart launch into `IDEDatabaseSupport.swift:918-1047` and identify the new-console handoff. Accept when the test runs without the unconditional skip, observes a stable prompt, correctly binds parameters, and preserves the prior result. Cover cancel, rapid console switches and an immediate chart query with no parameters.

## WIP-005 · P1 · Editor release performance budget is red

Reproduce with the two perf-gate commands in [Performance Audit](PERFORMANCE_AUDIT.md). Initial WIP missed 120k fresh Enter top/middle, 20k walked-end glyph extraction count, and 20k Select All Occurrences. 120k Select All Occurrences took about 1.21 s. The later paired gate had no timing or absolute-budget violation but failed on 120k fresh mid-file Enter, where WIP took 12 versus 6 glyph extractions and held 242 versus 196 live line handles. Clean HEAD also took 1.17 s to select all occurrences at 120k. Initial-run and paired signature differences leave attribution to a specific source change unresolved.

Impact: global selection can visibly stall large files, and the paired extraction and handle backstops is unresolved. Complexity L for the broad latency work, S to isolate the extract delta. Dependency: same-session release binaries and workload parity. Accept when a paired run passes checked-in thresholds and GUI input-to-pixel validation meets the documented target without weakening thresholds. Run large-file selection with sparse/dense matches, scrolling with many selections, and 20k/120k Enter.

## WIP-006 · P2 · Excluded-folder settings silently disappear after a write failure

`Umbra/Sources/Umbra/Explorer/IDEExcludedFolderStore.swift:57-78` modifies memory and suppresses filesystem/codec errors. A disposable fixture used a regular file as the configured store's parent. The same instance reported the exclusion, no file was written, and a new store returned no exclusion. This is WIP-only code.

Impact: Explorer and index filters seem to apply, then disappear at restart. Complexity S. Dependency: caller feedback in Workspace or Explorer. Accept when a failed save surfaces a persistent error or rolls back the optimistic change, valid prior settings survive corrupt/replaced storage, and close/reopen round-trips succeed. Test write failure, invalid JSON, two windows and recovery after storage becomes writable.

## WIP-007 · P2 · Superseded project replacement keeps planning

`Umbra/Sources/Umbra/Workspace/IDEWorkspace+FindInFiles.swift:34-39,139-184`. Search generation suppresses obsolete results. Planning awaits a detached loop with no internal cancellation checks, and hiding the drawer clears focus without cancelling. Source inspection establishes the ownership gap. User-visible latency and retained memory are unmeasured. The core detached pattern exists on HEAD.

Impact: redundant I/O and allocations can continue during project switches or large replacements. Complexity M. Dependency: explicit policy for hiding and snapshot lifetime. Accept when superseding a plan cancels its I/O promptly, any result after invalidation cannot present a preview, and restore/apply still honors stale checks. Add a deterministic blocking-reader fixture spanning project switch, new search and explicit cancel.

## WIP-008 · P2 · System interaction and accessibility release gate is incomplete

`Scripts/ci-gui-preflight.sh`, `Scripts/ci-acp-ui-tests.sh`, `Umbra/UITests/README.md`. Running preflight on this host reported disabled Automation Mode and unavailable authentication-free enablement. Local window tests did run. The preflight's CoreGraphics Swift probe also hit the sandbox toolchain cache error. Historical app probes frequently call production handlers, so they support wiring while leaving system event delivery unverified.

Impact: keybindings, focus, real ACP installation dialogs and VoiceOver can regress despite passing unit fixtures. Complexity M. Dependency: GUI-enabled test runner. Accept when the real XCUITest workflow runs and the keyboard/focus/accessibility checklist passes in a signed candidate. Ensure attempted-but-blocked UI tests are represented distinctly in CI evidence.

## WIP-009 · P2 · Trust and cancellation ownership differs across launch paths

`IDEGradleProjectSystem.swift:400`, `IDEXcodeProjectSystem.swift:104-111,367-385`, `IDELanguageServerHost.swift:118-152,208`, `Agent/IDEAgentHost.swift:208`. Source traces show individual gates and lifecycle owners. A global deny/close walkthrough for all registered launchers was not observed. LSP's default `AsyncStream<Data>` uses unbounded buffering; backlog behavior should be measured before choosing a mitigation.

Impact: release claims cannot guarantee a uniform safe-open and shutdown workflow. Complexity L. Dependency: register actual launch entry points, including externally managed agents. Accept when fixture instrumented launches show deny never spawns and closing a workspace stops owned children, pending requests and approval flows. Cover a noisy, slow-reading language server using bounded or backpressured transport with preserved messages.

## WIP-010 · P3 · Swift 6 isolation warnings impair verification clarity

Repeat the Debug Umbra test build and Release PerfHarness build. Current diagnostics include actor isolation of `IDEAgentChangesPill.accessibilityLabel` in tests and a region-isolation warning at `Tools/PerfHarness/Sources/MarkdownPreviewProfile.swift:51`. The clean HEAD Umbra build also emits isolation diagnostics. No race is established merely by the warning.

Impact: the harness may access AppKit outside its intended actor, and important new diagnostics are hard to distinguish from familiar ones. Complexity S/M. Dependency: target-local diagnostic classification. Accept when harness UI entry points use explicit MainActor ownership and audited targets are clean under the supported compiler configuration. Add targeted actor/Sendable verification and rerun the corresponding smoke scenarios.
