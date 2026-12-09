# Build and test verification

Environment is Apple M1 Pro, 10 CPU cores, 32 GiB, macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2, JDK 24.0.2 in `java_home -V`; Java parity discovered a JDK 27 installation separately. Benchmarks and test times are wall-clock elapsed unless labeled otherwise. XCTest summary counts assertion failures, whereas failed-case counts below count each method once. Swift Testing total includes condition-skipped cases even when its summary string says passed. This ledger counts per-case pass/skip separately.

## Builds and complete credential-free selections

| Run | Command | Exit | Wall seconds | Total | Pass | Fail cases | Skipped |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Root Debug + tests | `swift build --build-tests` | 0 | 10.2 | — | — | — | — |
| Umbra Debug + tests | `swift build --package-path Umbra --build-tests` | 0 | 105.7 | — | — | — | — |
| Full root Release | `swift build -c release` | 0 | 33.5 | — | — | — | — |
| Root Release harness | `swift build -c release --product PerfHarness` | 0 | 293.8 | — | — | — | — |
| Umbra Release product | `swift build --package-path Umbra -c release --product Umbra` | 0 | 660.8 | — | — | — | — |
| Root XCTest | `swift test --skip-build` | 1 | 1127.4 | 6569 | 6538 | 1 | 30 |
| Root Swift Testing | Same invocation | 1 overall | same | 20 | 20 | 0 | 0 |
| Umbra XCTest | `bash Scripts/ci-umbra-tests.sh` | 1 | 918.4 | 3858 | 3751 | 1 (2 assertions) | 106 |
| Umbra Swift Testing | Same invocation | 1 overall | same | 76 | 76 | 0 | 0 |
| Clean HEAD Umbra Debug | `swift build --package-path Umbra --build-tests -j 4` | 0 | 752.5 | — | — | — | — |
| Clean HEAD root Debug | `swift build --build-tests -j 6` | 0 | 121.5 | — | — | — | — |

Initial invocation of each of the four WIP builds exited 1 after about 1.0 s when the sandbox blocked the compiler module cache. The approved retries passed. Both paid-variable guard invocations returned 0. No signed/notarized distribution verification is implied. The Umbra CI script filters out live ACP and the quarantined edit stress test. It also verified 225 deterministic ACP cases across 18 suites. The stress test was run separately below.

## Focused, package and baseline verification

| Run | Command | Exit | Wall seconds | Total | Pass | Fail cases | Skipped |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Java CI | `bash Scripts/ci-java-tests.sh` | 0 | 58.1 | 157 | 157 | 0 | 0 |
| SubprocessKit | `swift test --package-path Packages/SubprocessKit` | 0 | 9.2 | 57 | 57 | 0 | 0 |
| GitIntelligence | `swift test --package-path Packages/GitIntelligence` | 0 | 8.7 | 8 | 8 | 0 | 0 |
| DatabaseKit | `swift test --package-path Packages/DatabaseKit` | 0 | 52.4 | 288 | 216 | 0 | 72 |
| AgentKit | `swift test --package-path Packages/AgentKit` | 0 | 17.5 | 943 | 920 | 0 | 23 |
| AgentKitApple | `swift test --package-path Packages/AgentKitApple` | 0 | 9.1 | 27 | 22 | 0 | 5 |
| AgentKitMLX | `swift test --package-path Packages/AgentKitMLX` | 0 | 37.2 | 155 | 144 | 0 | 11 |
| Window integration | `env UMBRA_UI_TESTS=1 swift test --package-path Umbra --skip-build --filter 'IDEEditorSplitLayoutTests\|IDEEditorSplitMirrorTests\|IDETabDragInteractionTests\|IDEHostedWindowRetentionTests'` | 0 | 84.0 | 30 | 30 | 0 | 0 |
| Concurrent edit stress | `swift test --package-path Umbra --skip-build --filter IDEConcurrentEditStressTests` | 0 | 11.7 | 1 | 1 | 0 | 0 |
| WIP SQLite | `swift test --package-path Umbra --skip-build --filter IDESQLiteSourceTests` | 0 | 4.4 | 23 | 22 | 0 | 1 |
| Clean HEAD SQLite | Same command, clean archive | 1 | 21.3 | 23 | 22 | 1 | 0 |
| WIP Xcode | `swift test --package-path Umbra --skip-build --filter testRealTemplateTestsPassWithTheRealToolchain` | 1 | 43.2 | 1 | 0 | 1 | 0 |
| Clean HEAD Xcode original | Same command, original assertions | 0 | 29.7 | 1 | 1 | 0 | 0 |
| Clean HEAD + WIP Xcode assertion | `swift test --package-path Umbra -j 4 --filter testRealTemplateTestsPassWithTheRealToolchain` | 1 | 183.1 | 1 | 0 | 1 | 0 |
| WIP fold replays, in order | `swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours` | 0, 1, 0 | 15.2, 12.7, 12.1 | 3 | 2 | 1 | 0 |
| Clean HEAD fold, three runs | Same command, clean archive | 0, 0, 0 | 13.9, 13.9, 11.9 | 3 | 3 | 0 | 0 |
| ACP GUI preflight | `bash Scripts/ci-gui-preflight.sh` | 1 | 0.5 | 0 | 0 | 0 | 0 |

Subsets overlap the full selections. They are not additive. Only one current flaky case was directly observed to alternate between pass and fail, the fold comparison. SQLite chart was disabled in the WIP and failed in the clean execution; no current alternating result for that method was observed.

## Failure attribution

- **Fold comparison, unresolved origin.** The full and one focused WIP run show five duplicate range occurrences relative to fresh open. Two WIP replays passed, as did three clean HEAD focused runs and the historical clean suite. Small sample and different exposure under load leave attribution unresolved. Preserve exact range comparisons and test reorder/cancellation in [FoldingManager](../../../Sources/Penumbra/TextView/Folding/CodeFoldingManager.swift).
- **Xcode Test Results assertion location, pre-existing broader integration gap; WIP advances failed-case import.** Clean HEAD passed its original test because that version only asserts successful runs. The unchanged new failing-assertion test was copied to the temporary baseline directory after the original test ran. Clean HEAD then failed earlier, importing no case. WIP imported a failed case, but both WIP runs returned nil URL and line. The clean baseline's inability to import the case prevents comparison of the specific navigation-only failure. Production sources in the archive were unchanged. Inspect the raw result path at [IDEXcodeRunProvider.swift](../../../Umbra/Sources/Umbra/Languages/IDEXcodeRunProvider.swift#L339).
- **SQLite chart, pre-existing.** The archived HEAD test expected a non-nil `IDEDatabaseParameterPrompt` and failed at line 377. The historical December 7 log reports the same failure. The dirty skip changes verification, not the established baseline behavior.
- **ACP UI, environmental.** Preflight confirms Aqua and Node and reports disabled Automation Mode. The probe's standard-library error also limits session inspection. The repo's 20-case XCUITest selection was not executed.
- **Performance budget, see paired/absolute results.** The benchmark failed several existing budgets. The failed initial Gradle measurement launch and the invalid zero-input selection scenario are recorded in [Performance Audit](PERFORMANCE_AUDIT.md).

## Test quality and outstanding coverage

The strongest evidence compares incremental and fresh state, edits real temporary SQLite files, uses real xcodebuild and local Git, and addresses teardown. The Xcode integration test exposes two failures that fixture JSON parsing alone misses. GitHub's scripted URLProtocol and memory-key-store fixtures cannot establish live token installation, signed Keychain behavior, or a queued push against changed state. Fake LSP and ACP servers establish transport semantics for scripted behaviors. The next negative-path cases should cover delayed/late callbacks, many concurrent requests, server crash and retried launch, blocked filesystem writes and shared workspace lifetimes. Preserve thresholds and assertion locations during follow-up.

Root skips include parity/differential corpora, optional language tooling, coverage and large-file opt-ins. Umbra skips include in-process GUI, preview integrations, live adapters, databases and benchmark fixtures. Postgres/MySQL/Mongo require isolated services; `docker info --format '{{.ServerVersion}}'` reported a missing Docker daemon socket. Paid calls and provider account smoke tests were not made. Current XCUITest and external provider gaps remain even where historical logs exist. Tests were run under `CI=1`, using the repository's test-process temp stores, and a temporary npm cache. The CI host-file networking guard was not applied on this workstation.

## Additional opt-in verification

| Run | Command | Exit | Wall seconds | Total | Pass | Fail cases | Skipped |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Remaining window integration | `env UMBRA_UI_TESTS=1 swift test --package-path Umbra --skip-build --filter 'IDEGradleLogSelectionHostedTests\|IDERootViewInvalidationTests\|IDEDatabaseUXTests\|IDEDatabaseGridFrameTimingTests\|IDEExplorerRenderCostTests\|IDEViewFocusTests\|IDEGradleTestResultsPerformanceTests'` | 0 | 87.3 | 23 | 23 | 0 | 0 |
| LLDB DAP | `env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter 'DAPDebugSessionTests\|LLDBDAPSpikeTests'` | 1 | 37.0 | 3 | 2 | 1 (2 assertions) | 0 |
| LLDB DAP WIP focused | `env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate` | 1, 1 | 17.7, 3.8 | 2 | 0 | 2 | 0 |
| LLDB DAP clean HEAD originals | Same command, earlier fixture | 0, 0 | 5.0, 3.7 | 2 | 2 | 0 | 0 |
| Java parity | `env JAVA_PARITY=1 swift test --skip-build --filter JavaParityCorpusTests` | 0 | 6.2 | 1 | 1 | 0 | 0 |
| Large-file read-only tier | `env LARGE_FILE_MEASURE_MB=520 swift test --skip-build --filter LargeFileModeTests/testMeasureOpen` | 0 | 31.2 | 1 | 1 | 0 | 0 |
| Release bundle | `env CODESIGN_IDENTITY= APPLE_ID= APPLE_NOTARIZATION_PASSWORD= APPLE_TEAM_ID= UMBRA_GITHUB_CLIENT_ID= UMBRA_GITHUB_APP_SLUG= DIST_DIR=/tmp/umbra-wip-audit/dist bash Scripts/build-app.sh` | 0 | 118.6 | — | — | — | — |

The WIP LLDB product-path test exits before the first breakpoint, with empty frames and a DAP event timeout. Lower-level real adapter smoke passed. The original clean HEAD test covers a shorter source fixture and passed twice. The identical extended WIP fixture passed when rebuilt against clean HEAD production sources, confirming a dirty-WIP regression. See WIP-011. The parity fixture selected JDK 27 even though `java_home -V` lists 24. It reported zero valid-fixture false positives, but overlap with javac for only 3 of 12 generated errors. Its pass is a narrow test gate and does not establish javac parity.

| Run | Command | Exit | Wall seconds | Total | Pass | Fail cases | Skipped |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| LLDB DAP clean HEAD, identical WIP test | `env UMBRA_LLDB_DAP=1 swift test --package-path Umbra -j 4 --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate` | 0 | 50.0 | 1 | 1 | 0 | 0 |
| Live LSP | `env PENUMBRA_LIVE_LSP=1 swift test --skip-build --filter LSPLiveServerTests` | 0 | 104.9 | 1 | 1 | 0 | 0 |
| Packaged JaCoCo layout | `env UMBRA_PACKAGED_APP=/tmp/umbra-wip-audit/dist/Umbra.app swift test --package-path Umbra --skip-build --filter testThePackagedAppHasTheJarsWhereTheLookupLooks` | 0 | 163.3 | 1 | 1 | 0 | 0 |
| Standalone Debug app | `swift build --package-path Umbra --product Umbra` | 0 | 151.6 | — | — | — | — |

The LSP test ran clangd and rust-analyzer, with messages about missing parameters and a final rust-analyzer lens answer of zero. It reports three missing server executables, gopls, typescript-language-server and pyright. Those are absent subcases inside one passing test, rather than three independently reported XCTest skips.

| Isolated Debug app scenario | Exit | Wall seconds | Passed harness checks |
| --- | ---: | ---: | ---: |
| editor-basics | 0 | 23.1 | 10 |
| excluded-folder | 0 | 5.5 | 3 |
| project-replace | 0 | 7.5 | 5 |
| xcode-failure | 0 | 30.1 | 4 |

Exact invocation for each row is `python3 -I audit/intellij/probe/run_probe.py --no-build --scenario <scenario> --timeout 100 --out /tmp/umbra-wip-audit/probe-<scenario>`. These are live-window harness assertions, separate from XCTest and XCUITest counts. The Xcode panel probe reports line 4 and message `failed - audit assertion`; the independent provider fixture still fails its own line/file assertions.

The **LLDB path probe** repeated the clean-HEAD command with only the fixture’s breakpoint path varied. It exited 1 in 43.6 s, one case failed and no cases skipped. It produced the same terminated state, empty frames and event timeout. The source compilation path and assertions were preserved. This narrows the failure to the path passed to LLDB rather than the new wait loop or extended step sequence. [Reproduction](EVIDENCE.md#baseline-reproduction)

For skip triage, 46 of the 106 Umbra XCTest skips name a window-server gate, 16 name preview integration, 16 start real Kiro/Cursor/Muse CLIs and six require database containers. The remainder include local models, Gradle fixtures, Java tooling and the quarantined chart test. The separate 53-case window selection includes cases already enabled in the default run, so it cannot be subtracted directly from the default skipped count. Root includes five Swift parity skips, four preview skips, and a JaCoCo Java 27 compatibility skip. [Coverage configuration](../../CI.md#opt-in-suites-not-in-the-default-run)
