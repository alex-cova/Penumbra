# Test verification

Status: baseline only. Integration, GUI and live-provider checks are not yet run.

## Baseline, 2026-12-07

- Revision `2bd98d9d17646884339a0e367b0a103ad559ee8c`, branch `development`, 7 commits ahead of origin, tree clean at start.
- macOS 27.2.1 (26B131); MacBookPro18,1, 10 cores, 32 GiB; Xcode 27.2 (27B52); Swift 6.4.2; macOS 27.2 SDK.
- JDK: Temurin 24.0.2 only. Found: sourcekit-lsp, rust-analyzer, clangd, gradle, mvn, node, npm, cargo, go, uv, docker.
- Not found on PATH: typescript-language-server, pyright, basedpyright, gopls, pnpm, yarn, poetry, cmake.

Test steps ran one after another with `CI=1`. npm locations were redirected to a temporary directory.

| Step | Command | Exit | Seconds | Result |
| --- | --- | --- | --- | --- |
| root-build | `swift build --build-tests` | 0 | 18 (incremental) | |
| root-test | `caffeinate -u -d -i -s swift test --skip-build` | 0 | 1219 | 6554 XCTest, 0 failures, 29 skipped; 20 Swift Testing passed |
| java-ci | `bash Scripts/ci-java-tests.sh` | 0 | 48 | 157 passed (subset of root-test; do not add) |
| pkg-SubprocessKit | `swift test --package-path Packages/SubprocessKit` | 0 | 12 | 53 XCTest, 1 Swift Testing |
| pkg-GitIntelligence | same form | 0 | 2 | 8 Swift Testing |
| pkg-DatabaseKit | same form | 0 | 14 | 77 + 166 + 45 Swift Testing |
| pkg-AgentKit | same form | 0 | 10 | 943 Swift Testing |
| pkg-AgentKitApple | same form | 0 | 4 | 27 Swift Testing |
| pkg-AgentKitMLX | same form | 0 | 9 | 72 + 83 Swift Testing |
| umbra-build | `swift build --package-path Umbra --build-tests` | 0 | 22 (incremental) | |
| umbra-test | `Scripts/ci-umbra-tests.sh` | **1** | 677 | 3817 XCTest, **1 failure**, 104 skipped; 76 Swift Testing passed |
| release-build | `swift build --package-path Umbra -c release --product Umbra` | 0 | 555 | |

Logs: `evidence/baseline/<step>.log`; durations: `evidence/baseline/summary.tsv`.

### The one failure

`IDESQLiteSourceTests.testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult`: the database parameter prompt was nil after the 4 s wait.

The owner identified it as flaky and asked for it to be disabled. It now starts with `throw XCTSkip(...)` (`Umbra/Tests/UmbraTests/IDESQLiteSourceTests.swift:353`, uncommitted). The audit did not itself observe an intermittent pass. This is the only change to a tracked file outside the audit directory. The recorded baseline result stays "1 failure"; the chart-parameter path has no active test coverage from this method.

### After the skip

- `swift test --package-path Umbra --filter IDESQLiteSourceTests`: exit 1; 23 tests, 1 skipped, 1 failure (`evidence/baseline/sqlite-after-skip.log`). The failure was a different method, `testConsoleRunsSelectionAndPromptsBeforeRunningBoundScript`, in its shared 3 s `waitFor` helper (line 409), so the log does not say which wait timed out.
- That method alone, 10 times: 10 passes (`evidence/baseline/sqlite-console-repeat.log`). It also passed in the full run. It is intermittent and remains enabled.
- Both methods drive the SQL console's parameter prompt through timed waits. Whether the cause is test timing or an intermittent fault in the app is not established.

### Skips

- Root (29): opt-in variables (Swift parity, preview pipeline, live LSP, Gradle wrapper fixture, large-file measure, Java quality and differential sweeps, and others). One coverage test skips because JaCoCo 0.8.15 supports up to Java 26.
- Umbra (104): 42 need `UMBRA_UI_TESTS=1`, 16 start real Kiro/Cursor/Muse CLIs, 16 need `UMBRA_PREVIEW_INTEGRATION=1`, 6 need database containers; the rest are other opt-ins.
- `ExternalACPLiveTests` and `IDEConcurrentEditStressTests` are excluded by `Scripts/ci-umbra-tests.sh`.

### Safeguards

- `Scripts/refuse-paid-test-variables.sh`: passed.
- `Scripts/ci-user-state-guard.sh`: user state unchanged.
- `Scripts/ci-agent-tripwire.sh`: 0 PATH-shim hits (`evidence/baseline/tripwire-shim-hits.count`). Its verify step still reports an error in `evidence/baseline/tripwire.log`, because the process poller matches any `codex`/`claude` command line. The `codex` processes still alive afterwards had start times before the first test step, and the other matches were the audit's own Claude Code session. With the owner's approval that log was replaced by a redacted summary, which keeps the failed verdict and its limits.
- `Scripts/ci-network-guard.sh`: **not run** (needs sudo and edits `/etc/hosts`), so network access to AI hosts was not blocked.

## Re-run historical checks

- Explorer symlink fixture: still creates a file outside the project (`evidence/baseline/explorer-symlink-rerun.log`).
- The test classes cited by the 30 November focused runs are part of the full root and Umbra runs above.
