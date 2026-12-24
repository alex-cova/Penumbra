# Regression prevention

- **Starting commit:** `deef0de`
- **Branch:** `claude/project-thread-glyxlk` (local commits only, nothing pushed)
- **State:** finished as far as it can go without a Mac. The first thing to do is run the two suites on one; see "What to run on a Mac first".

## Scope

Test quality and new tests: tests that cannot fail, race, sleep, skip or leak; missing cancellation, lifecycle and error
coverage; protection of the regressions the repository documents. No production code and no CI file was changed.

## What matters most

1. **The app suite has not run to the end in CI since 21 December.** One mouse test read an empty array and trapped, which
   ended the process after 43 cases. Every later test was unreported. Fixed (`a898414`); the trap is certain from the logs,
   the repaired run needs a Mac.
2. **An untrusted repository can still run its own program when Umbra compares a file (D-6).** The protection reads only
   `.git/config`. Reproduced in four ways with a real repository. A trial fix makes all four pass.
3. **Cancelling or closing a SQLite statement can leave it running for ever (D-1 to D-4).** Reproduced; it is also what hung
   the DatabaseKit suite. A trial fix makes all four pass.

## How things were checked

No Mac was available, so evidence comes in three grades, and this report says which one applies.

| Grade | Covers |
|---|---|
| **Ran** (Linux, Swift 6.4.2) | JavaIntelligence, SwiftIntelligence, HexKit, GitIntelligence, SubprocessKit, AgentKit, DatabaseKit (SQLite), and a Foundation-only subset of the app: about 188 source files built in a scratch package with small stand-ins for Apple modules |
| **CI logs** | 73 test-job logs from 30 runs since 20 November, for failures and flakes on real macOS |
| **Syntax check only** | Everything that needs AppKit or the `Penumbra` engine |

New tests were also checked by planting bugs in the code they cover. All 25 planted bugs in the last batch (Docker, Maven, diff
folding, build files, server consent, open files) were caught, two of them only after the tests were made stricter.

## Production defects found, not fixed

Reproductions are in the normal test files but skip unless `UMBRA_KNOWN_DEFECTS=1`, so the default suite stays green. Drop
the skip together with the fix.

| ID | Defect | Evidence | Where |
|---|---|---|---|
| D-1 | Cancelling the Swift task does not stop a running SQLite statement | Ran | `SQLiteKnownDefectTests` |
| D-2 | A cancel that arrives before the first `sqlite3_step` is lost | Ran | same |
| D-3 | Closing a session before the first step leaves the statement running. This hung CI | Ran | same |
| D-4 | Closing during a statement reports "bad parameter or other API misuse" instead of cancelled | Ran | same |
| D-5 | A deleted file is never recorded in Local History: `recordDeleted` has no callers, and an external change to a file that is gone is dropped. So it cannot be restored. (Review item IR-05) | Read in source; the test has not run | `IDELocalHistoryIntegrationTests.testADeletionOnDiskIsRecordedAndCanBeUndone` |
| D-6 | A repository nobody has trusted runs its clean filter on `git diff` when the filter is in an included file, is added later to one, is in `.git/config.worktree`, or the config has one byte that is not UTF-8 | Ran | `IDEGitTrustRunnerTests` |
| D-7 | "Collapse Unchanged Fragments" keeps only one line, not three, below a removal at the very top of a file | Ran | `IDEDiffUnchangedFoldingTests.testARemovalAtTheTopKeepsItsContext` |

**D-6 in detail.** `IDEGitTrustRunner.overrides(for:)` reads `.git/config` as UTF-8 text and treats a decoding failure as "no
filters". It asks git only when the text contains `[filter` or `[include`, and `GitRepository.filterOverrides()` then uses
`git config --local --list`, which leaves out included files and the worktree's config. The cached answer depends on the date of
`.git/config` alone. A cloned repository cannot carry its own `.git`, so this needs a folder received whole, such as an
archive or a shared drive. `GitRepository.executableExposure()` uses the same `--local --list` and so has the same blind spot
in what it shows the user before asking for trust (read in source, not reproduced).
Trial fix: [`evidence/git-trust-trial-fix.diff`](evidence/git-trust-trial-fix.diff). It needs git 2.26 or later for `--show-scope`.

**D-1 to D-4.** Trial fix: [`evidence/sqlite-cancel-trial-fix.diff`](evidence/sqlite-cancel-trial-fix.diff).

Both trial fixes were applied in a scratch copy or reverted after the run. They are not part of this branch.

Seen in source only, without a reproduction:

- A change to an open file that lands between a reload and the baseline read after it goes unnoticed. The reliability branch
  addresses this.
- An automatic reload that fails is swallowed (`try?`) and leaves an old text with no banner.
- `DocumentLoader.load` looks at cancellation before and after the scan, not during it, so cancelling a very large file waits
  for the scan.
- `DocumentLoader.chunkByteCount` is read by no production code. The tests that set it to split a character across chunks
  therefore test nothing about chunks.

## Problems in the tests, their causes, and what changed

| Problem | Cause | Change |
|---|---|---|
| One failed case ended the suite | Indexing results that a failed step never produced | `EditingEndToEndTests` and `JavaReceiverFidelityTests` stop the test with a reason |
| Broken features reported as skips | `XCTSkip` used for "the feature did not work". CI does not fail on a skip | 37 places in 24 files now throw `TestFailure`; `XCTSkip` is left for what the machine lacks. None of the 37 had fired in the logs |
| Tests that could not fail | `isEmpty \|\| !isEmpty`, printing instead of asserting, silent `return`, accepting every outcome | Rewritten to check results: folding concurrency, highlight providers, document loader, BSON depth, Java grammar shapes (now a fixture) and others |
| Fixed sleeps before a check | "Long enough" on an idle machine | About 30 replaced by waiting for the event. The remaining sleeps prove that nothing happens |
| Races | The test raced a parse or a compile it meant to hold | Gates in the deferred parse, Java coalescing and reset tests; a cancelled load now always sees its cancel |
| A hang | D-3 | The SQLite tests close only after the first row; the hang is kept apart as a reproduction |
| Leaks between tests | Preferences not restored | Restored in the parse scheduling and profile hint tests |
| `testDiffReview` always failed | The changed files list starts closed | The test opens it first. **Not run** |

No assertion was loosened and no time limit was raised to hide a failure.

## New tests

| File | Cases | Protects |
|---|---|---|
| `IDEOpenDocumentDiskSyncTests` | 12 | Files that change, vanish or return while open; closing a tab while a change is judged |
| `IDEDockerCLITests` | 12 | Docker's errors, cancelled logs and checks, closed input, names that look like options. Uses a script, not Docker |
| `IDEGitTrustRunnerTests` | 5, and 4 for D-6 | Opening a repository runs none of its programs |
| `IDEMavenSummaryTests` | 9 | What the agent is told after a build; old reports are not read as new |
| `IDEMavenTreeTests` | 7 | Which goal runs on which module; filtering; row identity |
| `IDEDiffUnchangedFoldingTests` | 6, and 1 for D-7 | A collapsed diff never hides a change |
| `IDEDependencyBuildFilesTests` | 4 | Which files a dependency update may edit |
| `IDELanguageServerTrustTests` | 4 | Consent is for one folder and one server |
| `SQLiteKnownDefectTests` | 4, all known defects | D-1 to D-4 |

## Tests run

| What | Result |
|---|---|
| App subset, all classes, at the end | 421 passed, 2 failed, 7 skipped. One failure needs `/private`, which Linux lacks. The other flags only a stand-in file of the scratch package |
| New app tests, repeated | The first five new classes: 45 passed in each of 5 runs. Open files: 18 of 18 runs earlier |
| Known defects with `UMBRA_KNOWN_DEFECTS=1` | D-1 to D-4, D-6 and D-7 fail as described; D-1 to D-4 and D-6 pass with the trial fixes |
| DatabaseKit | 168 passed, 1 failed because the container runs as root |
| AgentKit | About 1,029 run; 4 fail on Linux only (CRLF) |
| Java suites touched | 46, 17, 14, 12 (2 skipped), 4 and 2 passed |
| `Penumbra` and AppKit tests | **Not run.** Syntax check only |

## Measurements

| | Before | After |
|---|---|---|
| DatabaseKit suite on Linux | Still running after 280 s | About 4 s |
| App tests that can run without a Mac | None | 421 pass, in the scratch package (not part of the repository) |
| `aPromptCarriesAKey…` in recent CI runs | Failed in all | Unknown until CI runs; it no longer depends on 300 ms |

## Documented regressions

- Every test cited for F-01 to F-24 exists.
- Git audit items G-01 to G-16, G-19, G-21 and G-23 have tests.
- The changed or deleted file strip had no direct test. Its state is now covered; how it looks is not.
- IR-03 is fixed here. IR-05 is D-5. IR-01 (a dropped PostgreSQL connection) needs a live server and has no test.

## Remaining issues

Tests that failed repeatedly in the logs and were not changed:

| Test | Failing runs | Note |
|---|---|---|
| `IDEHostEditCostTests` | 13 | Already moved to a manual clock in mid December |
| `SwiftModelTests` syntax ceiling | 10 | Passes on the current sources |
| `IDEStructureRefreshTests` | several | "Structure tree never appeared". Needs a Mac to find the cause |
| `IDERecoveryWorkspaceTests.testEveryCaretComesBack` | 6 | Changed on 21 December; look at the next runs |
| `IDESQLiteSourceTests.testConsoleRunsSelection…` | 5 | May be D-2 |
| `LargeFileModeTests` 52 MB in under 5 s | 4 | A real limit measured on a shared runner. Do not raise it |
| `IDEACPAdapterStoreTests.testALaunchDuringActivations` | 3 | A production fix has landed |
| `IncrementalHighlightConsistencyTests.testMovingASwiftUIBlock` | 2 | May be a real defect |

Also: `AppearanceChangeSmokeTests` show only that switching appearance does not crash, and `ParityTestSupport` never
removes the folder of its server build.

## Recommendations for other areas

- **Reliability or Git:** apply and review the D-6 trial fix, and use the same reading in `executableExposure()`.
- **Database:** apply the D-1 to D-4 trial fix. After that the skip at `editor-ci.yml:163` can go.
- **Local History:** record deletions (D-5).
- **Diff viewer:** D-7 is one condition in `IDEDiffUnchangedFoldingProvider`.
- **CI owner:** report skips. A skipped test looks the same as a passed one today, and failed cases are retried once in silence.

## Integration risks

- With the app suite running past case 43 again, failures hidden since 21 December may appear. They are not caused by this branch.
- The 37 skips that are now failures can turn a run red where a feature really does not work.
- `XCTestManifests.swift` is deleted; nothing used it.
- The code-hygiene branch also changes `SQLiteSession.swift`, so the SQLite trial fix may need adjusting there.
- The reliability branch changes `IDEOpenDocumentDiskSync`. The first 11 of the 12 new tests passed against its version.

## Unverified

- Whether the changed AppKit, `Penumbra` and UI tests compile and pass on macOS. This includes the main fix in `EditingEndToEndTests`.
- Why mouse presses never reached the editor on the hosted runner. The suite now survives it; the test itself may still fail.
- D-5 as a running test.
- The new app tests on macOS. They passed on Linux with Swift 6.4.2.

## What to run on a Mac first

```bash
caffeinate -u -d -i -s swift test --package-path Umbra --filter 'EditingEndToEndTests|IDELocalHistoryIntegrationTests|IDEDockerCLITests|IDEGitTrustRunnerTests'
caffeinate -u -d -i -s swift test
caffeinate -u -d -i -s swift test --package-path Umbra
UMBRA_KNOWN_DEFECTS=1 swift test --package-path Umbra --filter 'IDEGitTrustRunnerTests|IDEDiffUnchangedFoldingTests|IDELocalHistoryIntegrationTests'
```

## Commits and files

`git log deef0de..` has one commit per subject; `git diff --stat deef0de` lists the files. All are tests, fixtures or this folder.

- `a898414` Keep one failed mouse test from ending the whole app suite
- `b305cea` Make two Java coalescing tests independent of the machine's speed
- `dcfd876` Wait for the event instead of 300 ms in the ACP tests
- `06fd752` Stop two deferred-parse tests from racing the parse they wait for
- `56e792f` Fail, not skip, when the feature a test drives does not work
- `c9adbf6` Reproduce four SQLite cancel and close defects, and stop the hang in the suite
- `5739c6e` Check the Java grammar shapes instead of printing them
- `6eeb228` Make tests that could not fail check their result
- `ce33f8c` Wait for the event instead of a fixed time
- `2fe8ad4` Stop a Java test before it reads a result that is not there
- `8190079` Open the changed files list before the diff review test uses it
- `8a56f3f` Test how open files follow their file on disk
- `5219e0c` Keep a reproduction of the missing deletion in Local History
- `91cebb1` Test that opening an untrusted repository runs none of its filters
- `8030c38` Test Docker calls against a stand-in, with their failures and cancelling
- `3c457f4` Test Maven's summary for the agent and its tool window rows
- `dd68dc6` Test collapsed diffs, dependency build files and language server consent
