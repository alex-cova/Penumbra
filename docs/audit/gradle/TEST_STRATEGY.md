# Test strategy

## Deterministic tests

```sh
swift test --filter 'GradleNativeRunner|GradleOutputLineSplitter|GradleCommandRunner|GradleProblemMatcher|GradleTestEventParser|JUnitXMLReportParser'
swift test --package-path Packages/SubprocessKit
swift test --package-path Umbra --filter 'IDEGradle|IDETestResults|IDEProjectConsole'
```

The core target exercises JSON decoding, duplicate sequences, out-of-order terminal transitions, cancellation, counters, UTF-8 splitting, oversized lines, stream-tagged page reads, raw export and search, stale and ambiguous XML, Kotlin declarations, task-local retry planning and restart recovery. The subprocess suite injects sink failure. The Umbra suite checks the visible Stop transition and the separate reservation through teardown. The existing parser and console assertions remain.

## Real Gradle fixtures

```sh
python3 Scripts/gradle-test-runner-fixture.py \
  --gradle /path/to/gradle/bin/gradle \
  --java-home /path/to/jdk \
  --root /tmp/new-umbra-gradle-fixture
```

The runner uses locally cached JUnit artifacts listed in the script and an isolated Gradle home. It runs the production listener source against duplicate classes in multiple modules, an included build, parallel workers and a JVM Test Suite. It verifies executed retries and report materialization after configuration-cache reuse. The first invocation starts a cold daemon and subsequent invocations reuse it. Add `--edge-cases` to exercise a worker exit, Gradle build-cache restoration and a client cancellation followed by another run.

Add `--wrapper-cache` with the cached `gradle-<version>-bin` distribution directory to generate a wrapper and use its local cache. Set `PENUMBRA_GRADLE_WRAPPER_FIXTURE` to the generated fixture root and `PENUMBRA_GRADLE_FIXTURE_JDK` to the JDK home when running `GradleCommandRunnerTests/testExactReplayThroughARealCachedWrapper`. This runs the production command runner and verifies the replayed method and included build from the journal.

Add `--frameworks` to exercise TestNG, Spock, Spring Boot and Kotlin/JVM in separate scratch builds. This option fetches the pinned dependencies into the fixture's isolated Gradle home. Each scenario asserts that the production listener reports its single test as passed.

Add `--coverage-tools Umbra/Sources/Umbra/Tools/JaCoCo/build` to run an initial test and a rerun with the bundled JaCoCo agent. The fixture verifies a fresh execution-data file and the expected class on both runs.

## GUI and release acceptance

Use a release app and an otherwise idle macOS session for the three-process comparison. Measure Umbra, Gradle client and daemon, and test workers separately. Record before and after Instruments runs for all input sizes. Exercise live search, scrolling, selection, keyboard navigation, expected and actual values, source links, history restart, Stop and VoiceOver. Use the same project, JDK and pinned Gradle distribution for each comparison. Record release process footprints and signpost latency independently of component benchmarks. The status of those checks is in [Final verification](FINAL_VERIFICATION.md).

## Added in the final pass

- `GradleSessionLogSelectionTests` (library): source maps, ranged decode and ranged export, including interleaved streams, escapes, CR overwrite and checkpoint splits.
- `IDEGradleLogSelectionTests` (pure) and `IDEGradleLogSelectionHostedTests` (`UMBRA_UI_TESTS=1`): byte selection mapping and a real text view, page forward, shift-extend and copy.
- `IDEGradleInstrumentedRerunTests`: real debugger and JaCoCo reruns from Test Results. Needs `PENUMBRA_GRADLE_WRAPPER_FIXTURE` and `PENUMBRA_GRADLE_FIXTURE_JDK`.
- `IDEGradleFullAppPerfTests`: full-app run matrix. Needs `UMBRA_GRADLE_PERF_REPORT` plus the same fixture variables.
- `Scripts/gradle-log-benchmark.py --mode selection`; `Scripts/gradle-test-runner-fixture.py --parameterized-selectors`.
