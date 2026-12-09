# Build and test verification (second pass)

Machine and toolchain: see `PERFORMANCE_AUDIT.md`. `CI=1`. Builds were incremental, so durations are not
clean-build times.

## Builds and suites on the unmodified working tree

| Command | Exit | Seconds | Result |
| --- | ---: | ---: | --- |
| `swift build --build-tests` | 0 | 56 | pass |
| `swift build --package-path Umbra --build-tests` | 0 | 163 | pass |
| `swift build -c release` | 0 | 32 | pass |
| `swift build -c release --package-path Umbra` | 0 | 592 | pass |
| `caffeinate -u -d -i -s swift test --skip-build` | 0 | 1029 | XCTest 6569: 6539 passed, 0 failed, 30 skipped. Swift Testing 20/20 |
| `bash Scripts/ci-umbra-tests.sh` | 1 | 857 | XCTest 3858: 3751 passed, **1 failed**, 106 skipped. Swift Testing 76/76 |
| `swift test --package-path Packages/SubprocessKit` | 0 | 15 | XCTest 56, Swift Testing 1, no failures |
| `swift test --package-path Packages/GitIntelligence` | 0 | 4 | Swift Testing 8/8 |
| `swift test --package-path Packages/DatabaseKit` | 0 | 43 | Swift Testing run of 45 passed; container-backed cases not exercised |
| `swift test --package-path Packages/AgentKit` | 0 | 16 | Swift Testing run of 943 passed |

`ci-umbra-tests.sh` excludes `ExternalACPLiveTests` and `IDEConcurrentEditStressTests`. Skipped cases are not
counted as passed. `AgentKitMLX`, `AgentKitApple`, Java CI as a separate script, XCUITest, Docker-backed
databases and `UMBRA_UI_TESTS=1` window tests were **not run in this pass**.

## Failures and flakes

| Case | Observation | Baseline | Classification |
| --- | --- | --- | --- |
| `IDEXcodeTestFlowTests.testRealTemplateTestsPassWithTheRealToolchain` | Failed in the full run. Passed once when the wait also required `!testResults.isRunning` | HEAD lacks the live rows | Test race introduced by WIP (SP-13) |
| `DAPDebugSessionTests.testBreakpointStopVariablesStepAndEvaluate` (opt-in, `UMBRA_LLDB_DAP=1`) | Passed once when the fixture compiled from the realpath | First pass: red on WIP, green on HEAD | Fixture does not match how the product builds (SP-03) |
| `IDESQLiteSourceTests.testChartAggregation…` | Skipped in the tree. Skip removed: failed 5 of 5 | First pass: fails on HEAD | Predates WIP, hidden by WIP (SP-06) |
| `testMovingASwiftUIBlockLeavesNoStaleColours` | Passed in the full suite and 8 of 8 alone | First pass: 1 isolated failure of 3, plus one in the full run | Intermittent, unattributed (SP-08) |

## Defect probes

Run in a **copy** of the working tree, never in the repository. Each asserts correct behaviour, so a failure is a
reproduction. Sources: `probes/`.

| Probe | Result on WIP |
| --- | --- |
| discard on a symlink keeps the target's uncommitted work | fails (SP-01); passes with HEAD's `relativePath(for:)` |
| stage on a symlink stages the link | fails (SP-01); passes with HEAD's helper |
| publish stops on a differing push URL | fails (SP-02), fake workspace |
| damaged exclusion file is not overwritten | fails (SP-05) |
| breakpoint added while stopped is hit | fails (SP-03), real `lldb-dap` |
| breakpoint in a symlinked source folder is hit | fails (SP-03), real `lldb-dap` |

SP-04 was reproduced with a separate harness over the WIP's `SubprocessKit` (`/bin/cat`, 8 s timeout).

## Test quality

The suites are large and mostly drive real components. The gaps this pass exposed share a shape: new path
handling was tested with the one spelling it was written for. Symlinked files in Git, a second breakpoint after
launch, a child reading stdin and a damaged store each had no case.
