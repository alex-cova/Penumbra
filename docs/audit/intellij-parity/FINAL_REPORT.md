# IntelliJ parity final report

Branch `intellij-parity`, local commits only (not pushed). Starting point `9031fdf6`.

## What changed

- **Diagnostics / false errors (Tasks 8, 9–13):** annotation processors run with generated sources in memory,
  processor projects/options/preview flags are modeled (model format 11), a fresh attributed `javac` result
  owns compile errors with a dependency epoch and one banner, native Lombok members cover modern Lombok,
  library modules/class outputs/source excludes are modeled (format 12), and the analysis server handles
  processors reading missing output resources and Lombok classes loaded from the sourcepath.
  Result: petclinic 0/0, balatro4j 0/0, jhipster 0/0, processor fixture 0/0, halo 1,522 files / 0 errors
  (1 unchecked file rechecked directly with the server: analyzed, 0 errors).
- **Completion (Task 15):** declaration header keywords, annotation values (enum constants, booleans,
  class literals), enum `case A, |` lists, member access across newlines, and compiling override stubs
  (bounds, `throws`, imports, qualified conflicts, interface default bodies); `implement methods` uses
  combined import edits. Golden completion corpus baseline ratcheted.
- **Assistance (Task 16):** parameter info lists every overload (up to six rows, active highlighted),
  sizes the panel to the overload list, and re-asks after a nested `)` instead of hiding the outer call.
- **Navigation and usages (Tasks 17–18):** Find Usages streams partial results (first usage immediately,
  batches of 8); the Usages panel groups each file by usage kind (Read/Write/Calls/Implementations/…);
  Go to Implementation includes lambdas, method references and library implementations with attached
  sources; Search Everywhere/Recent Files get a read-only row snapshot and `search-everywhere` probe
  scenario with ranked expectations (0 failures).
- **Refactoring (Task 19):** Pull Up, Push Down, Move Members, Extract Superclass and Rename Package added
  with provider/action/menu wiring and behavior tests; unsafe transformations refuse; pull-up preview + one
  undo verified in the probe (`pull-up`, 0 failures).
- **Debugging/Gradle/tests (Task 20):** probe ops for watches and Set Value; `debug-single-file` verifies
  watch, Set Value + inline values, stepping; `java-test-debug` verifies Gradle test attach/debug.
- **Spring (Task 21):** petclinic beans/endpoints/properties check; Spring Data repository interfaces are
  proxy beans (false “No matching bean candidate” errors removed); Spring suites 106 tests.
- **Daily workflows (Task 22):** GitIntelligence, DatabaseKit, SubprocessKit, LSP, ACP and workspace tests
  pass on local fixtures; no paid agents run.
- **Editor/performance (Task 23):** Release measurements in `PERFORMANCE_AFTER.md`, including 1 MiB lines
  and 1,000 carets; all multicaret blocks restore text and match baseline or improve slightly.
- **Accessibility/security (Task 24):** accessibility and keyboard suites pass; trust-boundary tests pass.

## Before / after capability matrix

`CAPABILITY_MATRIX.md` is updated with evidence; provisional scores were replaced with Run evidence where
this initiative exercised the feature. The largest movement is in Java diagnostics (false errors from
Lombok/processors/sourcepath), completion, navigation, refactoring coverage, Spring Data modeling and
Search Everywhere/Recent Files verification.

## Blocked / needs the user

1. **Task 14 — IntelliJ Inspect Code warning comparison:** `inspect.sh` requires IntelliJ to be closed and
   the existing `audit/intellij/` scores must stay untouched. Ask the user before running it.
2. **Task 16 — IntelliJ top-5 completion manual check:** 20 positions to check in IntelliJ alongside the
   completion corpus/parameter-info work; needs an IntelliJ session.
3. **Task 24 — VoiceOver session:** requires the user to run VoiceOver interactively; automated
   accessibility API tests pass.
4. **Known limitation noted in Task 23:** Java eager parse of a single 1 MiB line reports
   `isSyntaxTreeReady: false` after init (plain text and deferred/viewport paths are unaffected).

## How to re-run

- Root tests: `caffeinate -u -d -i -s swift test` (needs `JAVA_HOME` JDK 24+).
- App tests: `caffeinate -u -d -i -s swift test --package-path Umbra`.
- Sweep: `UMBRA_SWEEP_PROJECT=... UMBRA_SWEEP_REPORT=... UMBRA_SWEEP_JDK=... caffeinate -u -d -i -s swift test --package-path Umbra --filter IDEJavaDiagnosticsSweepTests`.
- Probe: `python3 -I audit/intellij/probe/run_probe.py --scenario search-everywhere` (also `pull-up`, `debug-single-file`, `java-test-debug`).
- Release harness: `swift build -c release --product PerfHarness && .build/out/Products/Release/PerfHarness ...`.
