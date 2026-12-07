# Final verification

The Gradle runner uses a live event journal, a disk-backed console and task-scoped retries. Release-app acceptance is tracked separately from the component and launcher evidence below.

## Test results

| Check | Result |
| --- | --- |
| Pre-change targeted suite | 24 passed, 0 failed. |
| Gradle core | 39 existing XCTest cases and 8 Swift Testing cases passed in the targeted run. |
| SubprocessKit | 53 XCTest cases and 1 streaming sink case passed. |
| Umbra targeted suites | 43 tests passed, including the live-journal integration test. The cancellation test also verifies the workspace reservation through drain. |
| Real Gradle fixture | 24 scenarios passed across three Gradle releases. Nine Gradle exits were intentionally nonzero and were verified against the exact failing tests. An additional Gradle 9.9.2 edge run passed worker exit, build-cache restoration, client cancellation and recovery checks. |
| 1 MiB to 1 GiB component logs | Raw export byte comparison passed at every input size. |
| 100,000 test nodes | All 200,000 start/finish records decoded and 100,000 terminal nodes reconciled in 0.974 s. Process peak RSS was 241.47 MiB. |
| December 6 follow-up, library tests | 46 XCTest and 11 Swift Testing cases passed, including exact replay through the production command runner with a generated Gradle 9.4.1 wrapper. |
| December 6 follow-up, hosted Debug results | 48 tests passed with the UI gate enabled. The 1,200-result fixture recorded a longest sampled main-actor gap of 105 ms. |
| December 6 follow-up, Release | 49 focused Umbra tests passed with the UI gate enabled. The hosted fixture recorded a longest sampled main-actor gap of 102 ms. Two additional Release integration tests passed for Java debugger attach preparation and editor coverage rendering. |
| Instruments, Release hosted results | The 8.14 s Time Profiler trace covered a passing 1,200-result fixture. The exported potential-hang table was empty. The fixture recorded a longest sampled main-actor gap of 100 ms on that run. |

Early verification caught an intentional Stop state change, a filesystem alias issue under `/tmp`, and autorelease retention during export. The reservation now outlives the visible active state. Report ownership uses canonical filesystem identities even before Gradle creates a report directory. Bounded autorelease scopes keep each export block reclaimable.

## Verified matrix

| Gradle / launcher JDK | Java + JUnit 4, duplicate classes, parallel workers, included build | Java + JUnit 5 JVM Test Suite | Retry and caching |
| --- | --- | --- | --- |
| 7.6.4 / Corretto 17.0.18.9.1 | Passed | Passed | Two separate method retries, complete rerun, up-to-date and configuration-cache reuse passed. |
| 8.14.5 / Oracle 21.0.11 | Passed | Passed | Same checks passed. |
| 9.9.2 / Oracle 21.0.11 | Passed | Passed | Same checks passed. |

The JUnit 5 fixture exercised parameterized, repeated, nested and dynamic tests. The granular retries asserted the exact method and task that executed. The December 6 follow-up used Corretto 21.0.11 and passed with a generated Gradle 9.4.1 wrapper and an installed Gradle 9.8.2 distribution. Both ran a method in a renamed included build and rejected a retry with a mismatched build directory before any task started. The production command runner also captured and replayed the wrapper launch and resolved the same distribution and JDK. Launch arguments and environment remain in process memory.

Gradle 9.8.2 ran TestNG, Spock, Spring Boot and Kotlin/JVM fixtures. Each published one passed test through the production listener. The 9.8.2 edge run also covered a worker exit with status 23, build-cache restoration, client cancellation and a successful follow-up run. The hosted Debug fixture covers failure filtering and navigation for an aborted test and its failed task.

Two Gradle 9.8.2 launches with Umbra's coverage init script and bundled JaCoCo each reran the selected JUnit method, published its journal result and produced fresh execution data containing the expected class. This checks Gradle and the collector. The in-app Coverage panel journey remains open.

## Performance and remaining work

The component benchmark reduced peak RSS from 213.41 MiB to 10.53 MiB at 100 MiB of output. The 1 GiB component peaked at 10.56 MiB. The journal stress test is an offline load. At around 241 MiB for 100,000 nodes, result graph and projection costs deserve separate optimization and an allocation trace. App memory, steady-state footprint, worker footprint, P95 visibility below 100 ms, main-thread work below 4 ms, the 16.67 ms frame budget and ordinary expansion below 100 ms remain unverified. [Performance baseline](PERFORMANCE_BASELINE.md)

The console supports wheel navigation between bounded viewports and persists per-stream escape checkpoints for arbitrary byte offsets. History retains generated HTML reports and relative assets for report trees within the build and within the archive budget. Test Results can compare a uniquely identifiable test with its original outcome. Test gutter badges are scoped to the matching root-build task and declaration.

Rerun uses the normal launch path to prepare a fresh debugger, collector or before-launch steps when the original configuration is still in memory. Included-build retries use the recorded composite name and verify its directory before Gradle executes tasks. If source metadata is absent, a literal selector from the live journal requires confirmation because it can broaden the run. On the Gradle 9.4.1 JUnit 5 fixture, the three tested invocation-index selectors found no tests. The ordinary method filter selected both parameterized cases. Umbra therefore requires confirmation before rerunning a broader selector.

Native selection across console viewports remains open. macOS UI scripting was disabled in this session, so live keyboard and VoiceOver checks remain open. The debugger and JaCoCo coverage panel still need live rerun journeys. The hosted Release trace does not establish the full pre/post performance matrix or separate app, daemon and worker budgets.

## Changed components

- SubprocessKit gained a throwing streaming sink and bounded pipe read turns.
- JavaIntelligence gained disk logging, incremental diagnostics, the versioned sidecar and journal reader, report provenance, retry planning, persisted run history and Kotlin/JVM declaration discovery.
- Umbra's Gradle project system now owns the task through settlement. Its Gradle console and Test Results panel use the session model. The Maven, Swift and Xcode result paths retain their prior result models.
- The dedicated Gradle path no longer uses unverified XML or fabricated cases from console summaries. The public legacy marker parser and its tests remain for compatibility.

## Remaining-work status (2026-12-06)

| Item | Status | Evidence |
| --- | --- | --- |
| 1. Selection across viewports | Done | Raw-byte selection with a per-line source map (`GradleSessionLog.displaySourceLines/displayText/export(range:)`). 9 library tests (`GradleSessionLogSelectionTests`), 9 pure Umbra tests, one hosted window test (`UMBRA_UI_TESTS=1`), and `Scripts/gradle-log-benchmark.py --mode selection` for 1 MiB to 1 GiB. Copy is capped at 32 MiB decoded; Export Selection writes the exact raw bytes. |
| 2. Debugger and JaCoCo reruns | Done (automated) | `IDEGradleInstrumentedRerunTests`, real wrapper 9.4.1, fixture JDK, real debug adapter and JaCoCo. Debug and Release both pass. The debugger rerun stops at the breakpoint in a different worker pid (read from the process table) and the new summary has `original` set. The JaCoCo rerun writes a new run directory with newer `.exec` data and `Greeter` is partly covered in the Coverage panel rows. Run: `PENUMBRA_GRADLE_WRAPPER_FIXTURE=<fixture> PENUMBRA_GRADLE_FIXTURE_JDK=<jdk> swift test [-c release] --package-path Umbra --filter IDEGradleInstrumentedRerunTests`. The test found and fixed a real bug: reruns through the launch path lost their `original` id (`gradleRerunOrigin`). A by-hand run in `./run.sh` is not done. |
| 3. Keyboard and VoiceOver journeys | **Skipped by decision** | You chose to skip the live journeys (UI scripting was still disabled: `UI elements enabled = false`). No transcripts or screenshots exist. No hosted `NSAccessibility` assertions were added either, so the accessibility surface has no repeatable check beyond the earlier work. |
| 4. Before/after Release matrix | **After only** | `IDEGradleFullAppPerfTests` (gated, Release): first row 3.46 s then about 0.73 s on reruns, main-actor stall at most 52 ms on the first run and about 8 ms after, collapse+expand about 67 ms, daemon about 480 MiB, worker about 70 MiB. Table and limits in `PERFORMANCE_BASELINE.md`. There is **no before column**: `763fc47e` has no event stream to measure, so the test cannot run there. No separate Gradle client number, no frame-timing or allocation trace of the full app. |
| 5. Parameterized retry confirmation | Done | Policy kept (confirmation stays). `Scripts/gradle-test-runner-fixture.py --parameterized-selectors` re-tests the selectors on the pinned Gradle. |

Release run of `IDEGradleInstrumentedRerunTests|IDEGradleLogSelection|IDEGradle|IDETestResults|IDEProjectConsole` with `UMBRA_UI_TESTS=1`: 61 tests, 0 failures; longest main-actor heartbeat gap in the results test was 0.0996 s.

Accounted for, with gaps: item 3 was skipped by your decision, and item 4 has full-app numbers without a before comparison, frame timing or a client measurement. Items 1, 2 and 5 are done. Not run: a by-hand `./run.sh` rerun.
