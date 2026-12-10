# Findings (second pass)

This list replaces `../FINDINGS.md`. IDs are `SP-nn`; the first-pass ID is given where there is one.
Line numbers are for the working tree audited on 2026-12-09 (HEAD `2bd98d9d` plus the uncommitted WIP).

**Evidence labels.** *Reproduced*: a test or experiment showed the behaviour. *Source*: read in the code,
not executed. *Carried*: taken from the first pass and not re-checked.

| ID | Level | Summary | Evidence | Introduced by | Was |
| --- | --- | --- | --- | --- | --- |
| SP-01 | **P0** | Discard or stage on a tracked symlink acts on its target | Reproduced, passes with HEAD code | Uncommitted WIP | new |
| SP-02 | P1 | Publish can push somewhere other than the approved repository | Reproduced (destination), source (commit) | Commit `2bd98d9d` | WIP-001 |
| SP-03 | P2 | Swift breakpoints lost in two path-spelling cases | Reproduced | Uncommitted WIP | WIP-011 (re-attributed) |
| SP-04 | P2 | `swift test` can hang on a test that reads stdin | Reproduced at the spawn layer | Uncommitted WIP | new |
| SP-05 | P2 | Excluded-folder store loses settings | Reproduced (corrupt file), first pass (write failure) | Uncommitted WIP | WIP-006 (widened) |
| SP-06 | P2 | SQLite chart parameter prompt never appears; test skipped | Reproduced 5 of 5 | Failure predates WIP; skip is WIP | WIP-004 |
| SP-07 | P2 | Any language-server push restarts diagnostics in every pane | Source | Uncommitted WIP | new |
| SP-08 | P2 | Fold ranges after an edit can differ from a fresh open | Carried; did not recur in 9 runs | Unknown | WIP-002 |
| SP-09 | P2 | Superseded project replace keeps planning | Source | Predates WIP | WIP-007 |
| SP-10 | P2 | No system-input, VoiceOver or XCUITest verification | Carried | Environment | WIP-008 |
| SP-11 | P2 | Deny/close behaviour not verified across process launchers | Carried | Baseline | WIP-009 |
| SP-12 | P3 | Performance gate is nondeterministic and over budget on HEAD too | Reproduced | Predates WIP | WIP-005 (not a regression) |
| SP-13 | P3 | Xcode failure-location test races the live result rows | Reproduced, passes with fixed wait | Uncommitted WIP | WIP-003 (was P1 product bug) |
| SP-14 | P3 | Swift/TypeScript parsing copies the whole buffer per request | Source, unmeasured | Uncommitted WIP | new |
| SP-15 | P3 | Documentation contradicts the code | Source | Mixed | new |
| SP-16 | P3 | Swift 6 isolation warnings | Carried | Mixed | WIP-010 |
| SP-18 | P3 | Swift launch arguments and working directory have no UI | Source | Uncommitted WIP | new |
| SP-17 | P4 | 3,600-line audit probe compiled into Debug app builds | Source | Uncommitted WIP | new |

---

## SP-01 · P0 · Git actions on a symlink act on its target

> **Fixed after the audit (2026-12-09).** `relativePath(for:)` now resolves nothing inside the
> repository; only the way to the root may differ in spelling. Resolving the parent folder, as suggested below,
> would not have been enough: a tracked folder replaced by a link lost data the same way. Regression tests:
> `Umbra/Tests/UmbraTests/IDEGitSymlinkEntryTests.swift` (5 cases, all failed before the change). The description
> below records the defect as audited.

- **Module:** Umbra / Git.
- **Source:** `Umbra/Sources/Umbra/Git/IDEGitStatus.swift:1309` (`relativePath(for:)`), used by
  `stage(paths:)` `:792`, `unstage(paths:)` `:803`, `relativePaths(_:keeping:)` `:827`, `revert(paths:)` `:864`,
  and by file history and blame.
- **Description:** the WIP changed the helper to call `resolvingSymlinksInPath()` on the whole path, including
  the last component. For a tracked symlink it returns the **target's** repository path.
- **Reproduce:** commit `real.txt`, `notes.txt` and `link.txt -> real.txt`. Repoint `link.txt` to `notes.txt`
  and add an uncommitted line to `notes.txt`. In Changes, discard `link.txt`.
- **Evidence:** `probes/AuditProbeTests.swift.txt`, driving `IDEGitStatusModel` against real git.
  Output on the WIP: `link now points at notes.txt; notes.txt = "committed notes\n"` (the uncommitted line is
  gone and the link was not restored). Stage on `link.txt` put `notes.txt` in the index. With only
  `relativePath(for:)` restored to its HEAD form, both probes pass.
- **Root cause:** resolving the final component to reconcile `/var` with `/private/var`.
- **User impact:** silent, unrecoverable loss of uncommitted work in a file the user did not select. A link
  that points outside the repository makes the helper return nil, so the action does nothing.
- **Fix:** resolve the repository root and the file's **parent directory** only, then append the original last
  component.
- **Complexity:** S. **Dependencies:** none.
- **Accept when:** stage, unstage, discard, history and blame on a symlink all name the link; the `/var`
  change-stripe case the WIP meant to fix still works.
- **Regression tests:** the two probes, plus a link pointing outside the repository, a symlinked parent
  directory, and the `/var` spelling.

## SP-02 · P1 · Publish does not hold the approved destination or commit

> **Fixed after the audit (2026-12-09).** The push sends the approved commit and sets the upstream separately.
> Every effective push address must name the approved GitHub repository (compared by repository, so an
> `insteadOf` rewrite from https to SSH still works), and the addresses are re-read inside the push action.
> Tests: `GitHubPublishTests`, `IDEGitHubPublishWorkspaceTests`. The description below records the defect.

- **Module:** Umbra / GitHub publish.
- **Source:** `Umbra/Sources/Umbra/GitHub/Publish/IDEGitHubPublishModel.swift:239-251` compares only
  `fetchURL`; `IDEGitHubPublishWorkspace.swift` `push(remote:branch:)` pushes the branch **name**.
- **Reproduce:** `probes/AuditProbePublishTests.swift.txt`: a remote whose fetch URL is the new repository and
  whose push URL is elsewhere. Git produces this with `remote.<name>.pushurl` or `url.<base>.pushInsteadOf`,
  including for a remote Umbra has just added.
- **Evidence:** `pushed to ["git@elsewhere.example:other/repo.git"], failure=nil`. The probe uses a fake
  workspace; no external push was made. The commit race is source-only: the last check runs before an
  asynchronous push, and network actions take no mutation lane.
- **User impact:** code can be sent to a destination, or at a commit, the confirmation did not show. For a
  publish approved as private this is a disclosure risk.
- **Fix:** require `pushURL == url` after `addRemote` and on resume; push `<approved sha>:refs/heads/<branch>`
  and set the upstream in a separate step (`--set-upstream` does nothing for a SHA source).
- **Complexity:** M. **Dependencies:** `GitPushOptions` in GitIntelligence.
- **Accept when:** a differing push URL stops with a typed error and a branch that moves after approval does
  not change what is pushed.
- **Regression tests:** the probe; a delayed push with the branch advanced; resume; upstream set on success.

## SP-03 · P2 · Swift breakpoints are lost when two spellings of a path differ

> **Fixed after the audit (2026-12-09).** Instead of mapping the package root, every spelling of
> each source file is now sent to lldb, at launch and on mid-session changes (JavaScript debugging unchanged).
> The previously red `testBreakpointStopVariablesStepAndEvaluate` passes without changing its fixture.
> The description below records the defect as audited.

- **Module:** Umbra / Debug.
- **Source:** `Umbra/Sources/Umbra/Debug/DAPDebugSession.swift:279-289` (`setLineBreakpoints`, not
  canonicalised) against `resolvedLineBreakpoints` (canonicalised, launch only).
- **What the first pass got wrong:** it called this a regression that makes breakpoints be missed on launch.
  LLDB binds only the exact spelling the compiler recorded. `swift build`, which is what the product debugs,
  records the **realpath** of the package root, so the WIP's `realpath` call **fixes** a HEAD defect for
  projects under `/tmp` or `/var`. The red `DAPDebugSessionTests` case compiles with `swiftc /var/…` directly;
  it passes when the fixture compiles from the realpath.
- **The real defects:**
  1. Any breakpoint change during a session sends the editor's spelling and then sends an empty list for the
     realpath key, which clears the breakpoints that launch bound.
  2. A symlinked source folder **inside** a package is recorded under its in-package spelling; `realpath`
     resolves it away, so the breakpoint never binds. HEAD bound it.
- **Evidence:** probes `testABreakpointAddedWhileStoppedIsHit` (initial hit, added breakpoint never hit,
  session ran to exit) and `testABreakpointInASymlinkedSourceFolderIsHit` (not hit). Real `lldb-dap`.
- **Scope:** projects whose editor path equals its realpath, the usual case under `~`, are unaffected.
- **Fix:** one function that rewrites only the package-root prefix to its realpath, used by both launch and
  `setLineBreakpoints`; compile the test fixture the way SwiftPM does.
- **Complexity:** S. **Dependencies:** none.
- **Accept when:** both probes and the existing end-to-end test pass.

## SP-04 · P2 · A terminal-mode child never sees end of input

> **Fixed after the audit (2026-12-09).** The terminal now carries stdout and stderr only; stdin follows
> `standardInput`. Checked with `swift test`: an input-reading test sees end of input and results still arrive
> while later tests run. Tests: two cases in `SpawnTests`. The description below records the defect.

- **Module:** SubprocessKit, used by SwiftPM and Xcode test runs.
- **Source:** `Packages/SubprocessKit/Sources/SubprocessKit/Subprocess.swift:53` connects the PTY slave to
  fd 0 whatever `standardInput` says; `request.timeout` is nil for these runs.
- **Reproduce:** run `/bin/cat` with `allocateTerminal = true` and default (closed) stdin.
- **Evidence:** without a terminal it exits at once with status 0; with one it runs until the 8 s timeout and
  is killed (status 15). Run against the WIP's `SubprocessKit`.
- **User impact:** a test that calls `readLine()` hangs `swift test` until the user presses Stop; before the
  WIP it read EOF. Whether `xcodebuild` forwards its stdin to the test process was not checked.
- **Fix:** keep the PTY for stdout and stderr, and open `/dev/null` on fd 0 when `standardInput` is `.closed`.
  Reject `.data` with a terminal, which is silently dropped today.
- **Complexity:** S. **Accept when:** the `cat` case exits immediately and live per-test rows still arrive.
- **Regression test:** `SpawnTests`: terminal child with closed stdin reads EOF.

## SP-05 · P2 · Excluded folders can be silently lost

> **Fixed after the audit (2026-12-09).** A damaged file is set aside as a copy before anything is written, and
> a damaged read or failed save is reported as a notification. Tests: `IDEExcludedFoldersTests`. The description
> below records the defect.

- **Source:** `Umbra/Sources/Umbra/Explorer/IDEExcludedFolderStore.swift`: `update` uses `try?` for encode,
  directory creation and write; `load` returns nil for a damaged file, which becomes `[:]`.
- **Evidence:** probe `testACorruptExclusionFileIsNotOverwritten`: one mark in project B on a damaged file
  rewrote it with only B, erasing project A. The first pass reproduced the silent write failure.
- **Fix:** refuse to write over a file that did not decode (move it aside first) and report write failures
  the way `IDESessionWriteReporter` does.
- **Complexity:** S. **Accept when:** a damaged file is preserved and a failed write is visible to the user.

## SP-06 · P2 · SQLite chart parameter prompt

> **Fixed after the audit (2026-12-09).** `executeDatabaseConsole` now reads the document's model text
> when a freshly opened console tab has not yet finished `prepareAndApply` into `textView`, and guards
> against edits to the document (or to `textView` once loaded) instead of the previous tab's
> `contentGeneration`. The unconditional `XCTSkip` in `IDESQLiteSourceTests` is removed and the test
> passes 5 of 5 runs. The description below records the defect as audited.

- **Source:** `Umbra/Tests/UmbraTests/IDESQLiteSourceTests.swift:353` (unconditional `XCTSkip`), `:377`.
- **Evidence:** with the skip removed, 5 of 5 runs failed at `:377`, `XCTUnwrap` of a nil prompt. The skip
  message says "flaky"; on this machine it is deterministic. The first pass saw the same failure on clean HEAD.
- **Not established:** whether the product or the test is wrong. Trace the chart launch in
  `IDEDatabaseSupport.swift` first.
- **Complexity:** M. **Accept when:** the skip is gone and the case passes repeatedly.

## SP-07 · P2 · Diagnostics refresh fan-out (source only)

> **Fixed after the audit (2026-12-09).** `refreshEditorDiagnostics(matching:)` now matches only open
> text panes whose resolved file path equals the pushed URI and coalesces bursts over 50 ms, cancelling
> on teardown (`IDEDiagnosticsPushCoalescingTests`). `LanguageServerClient.requestDiagnostics` checks
> `LSPServerCapabilities.supportsPullDiagnostics` (`diagnosticProvider != nil`) before sending
> `textDocument/diagnostic` while keeping `.diagnostics` enabled for push-only servers
> (`LSPFakeServerTests.testPushOnlyServerReceivesNoPullDiagnosticRequestAndReturnsPublishedDiagnostics`).
> The description below records the defect as audited.

- **Source:** `Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift:3620` ignores which file was pushed and calls
  `refreshDiagnostics()` on every pane. That method has no debounce: it cancels the running pass and starts
  another, copying the whole buffer. `Sources/EditorIntelligenceLSP/LSPServerCapabilities.swift:23` also
  enables `.diagnostics` for every server, so `textDocument/diagnostic` is now sent to push-only servers.
- **Possible impact:** while a server indexes and pushes for many files, repeated work and diagnostics that
  keep being cancelled. **Not measured.**
- **Fix:** refresh only panes whose document matches the URI (compare resolved URIs), coalesce for a short
  interval, and pull only from servers that advertise `diagnosticProvider` or are known to need it.
- **Complexity:** S. **Accept when:** a fake server pushing 500 files causes a bounded number of refreshes.

## SP-08 · P2 · Fold parity (carried)

The first pass saw `testMovingASwiftUIBlockLeavesNoStaleColours` fail twice. In this pass it passed in the full
suite and in 8 isolated runs. It stays open as intermittent. **Accept when** a deterministic interleaving test
identifies the writer. Do not close it on repeated passes. Complexity M.

## SP-09 · P2 · Project replace planning is not cancelled

> **Fixed after the audit (2026-12-09).** Planning runs through `runDetached` and stops between files once
> cancelled. Test: `IDEWorkspaceFindInFilesPlanTests`.

`Umbra/Sources/Umbra/Workspace/IDEWorkspace+FindInFiles.swift`: the planner is an awaited `Task.detached`
with no cancellation check. The WIP's generation guard stops stale results being shown, but the reads still
run. Use `runDetached`, as `docs/PERFORMANCE_RULES.md` §4 requires. Complexity S.

## SP-10 · SP-11 · P2 · Unverified release gates (carried)

- **SP-10:** XCUITest, keyboard-only and VoiceOver checks on a signed build. Needs a runner with Automation
  Mode. Complexity M. Accept when `Scripts/ci-acp-ui-tests.sh` runs green and the checklist is recorded.
- **SP-11:** for every launcher (Gradle, Maven, SwiftPM, Xcode, npm, LSP, terminal, agents) show that Deny
  spawns nothing and closing the window ends owned children. Complexity L.

## SP-13 · P3 · Xcode failure-location test

> **Fixed after the audit (2026-12-09).** `testRealTemplateTestsPassWithTheRealToolchain` now waits
> for `!workspace.testResults.isRunning` alongside `!xcode.isRunningTasks` so result-bundle import
> finishes before checking `sourceFile` and `line`. The description below records the defect as audited.

- **Source:** `Umbra/Tests/UmbraTests/IDEXcodeTestFlowTests.swift`, the third `waitUntil`.
- **Cause:** the WIP adds provisional rows from console lines (`noteRunningCase`, no file or line) and reads
  the result bundle in a later task. `failedCount == 1 && !isRunningTasks` is true before that task runs.
- **Evidence:** adding `&& !workspace.testResults.isRunning` makes the real-toolchain case pass. `xcresulttool`
  returns `sourceLocation` where the parser reads it.
- **Fix:** that condition. XS. **This is the only failing case in either default suite.**

## SP-14 · P3 · Whole-buffer copies in Swift and TypeScript parsing (source only)

> **Fixed after the audit (2026-12-09).** `TextRangeReader.fullText()` caches one materialized copy per
> snapshot (up to 4M UTF-16 units), `EditorIntelligenceController.buildLiveDocument()` reuses the
> reader across requests for the same `contentGeneration`, and `SwiftAnalysis.parse(document:)` and
> `TypeScriptAnalysis.parse(document:cache:)` share that copy and memoize the last two parsed models.
> Test: `SwiftElidedCompletionTests.testMultipleProvidersShareOneMaterializedCopyForElidedDocument`.
> The description below records the defect as audited.

`Sources/SwiftIntelligence/SwiftAnalysis.swift:57`, `Sources/TypeScriptIntelligence/TypeScriptAnalysis.swift:76`.
The WIP fixes providers returning nothing for file-backed buffers by reading the whole text on each `parse`.
It is off the keystroke, but every provider pays it. Measure completion on a 20k-line file, then share one
materialised copy per document version. Complexity M.

## SP-15 · P3 · Documentation

> **Fixed after the audit (2026-12-09):** the three statements below.

- `Umbra/README.md` "System requirements" says macOS 12.0; `Info.plist` and the package require 26.0.
- `Umbra/README.md` says only `last-window.json` is restored; the code restores every window from `windows.json`.
- `Umbra/Sources/Umbra/Run/CLAUDE.md` says Swift tests cannot be debugged; the WIP adds that.

## SP-16 · SP-17 · Debt

- **SP-16 (P3, carried):** isolation warnings in test and benchmark code.
- **SP-17 (P4):** `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift` grew by about 2,750 lines to 3,600+. It is
  gated by `#if DEBUG || UMBRA_AUDIT_PROBE`; consider keeping probe scenarios out of the product target.

## SP-12 · P3 · The performance gate cannot be trusted as it stands

- **Evidence:** six `PerfHarness enter-session` runs per version and size. `enter_fresh_middle` counters take two
  states on **both** HEAD and the WIP (about 6 extracts and 196 to 200 live handles, or 12 to 13 and 242 to 249).
  The gate compares one median with another, so a paired run fails or passes by chance. The first pass failed
  it at 120k lines; this pass failed it at 20k. Enter times are unchanged (`PERFORMANCE_AUDIT.md`).
- **Also:** `select_all_occurrences` is over its 88 ms budget at 20k lines on HEAD (96 ms) and WIP (92 ms), and
  takes about 1.17 s at 120k on both.
- **Fix:** make the counter state deterministic before sampling (find what differs between the two states, likely
  background work landing before or after the measurement). Treat select-all as its own performance task.
- **Complexity:** M. **Accept when:** ten paired HEAD-against-HEAD runs all pass.

## SP-18 · P3 · Swift launch settings are not reachable

> **Fixed after the audit (2026-12-09).** Run ▸ Edit Launch Settings… (also in the palette) saves them per
> package, and Run, Debug and Profile use them. Debug and Profile had ignored them as well. The dialog itself
> has not been seen on screen.

`Umbra/Sources/Umbra/Languages/IDESwiftRunProvider.swift:52` stores arguments and a working directory per
executable. The only caller of `setLaunchSettings` is `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift:2777`, so a
user cannot set them, and the dictionary is in memory only. Either add the run-configuration UI and persist it,
or drop the claim. Complexity M. Accept when a value set in the UI reaches the process and survives relaunch.
