# Progress

Branch `intellij-parity`, started from `9031fdf6`. Commits are local and have not been pushed. Task numbers refer to `IMPLEMENTATION_PLAN.md`.

| Task | What | Status |
|---|---|---|
| 1 | Baseline | Done (`BASELINE.md`, `PERFORMANCE_BASELINE.md`) |
| 2 | Security and data-loss leads | Done |
| 3 | Atomic apply for multi-file edits | Done |
| 4 | Encapsulate Field and Inline Method | Done |
| 5 | Inline Variable and the extract refactorings | Done |
| 6 | Move Class, Safe Delete, Optimize Imports | Done |
| 7 | Rename and Change Signature conflicts | Done. Renames that would change what runs or what a name means are refused or qualified |
| 8 | False-error sweep | Done. balatro4j 0/0, petclinic 0/0, jhipster 0/0 after source excludes, processor fixture 0/0; halo full rerun: 1522 files, 0 errors, 1 unchecked (`ContentWrapper.java` timed out under concurrent load; manually checked with the server: analyzed with 0 errors) |
| 9 | Analysis server with annotation processors | Done; the editor does not use `analyzed` until Task 11 |
| 10 | `javac` build inputs | Done. Processor-project outputs must already have been built; the banner says so when they are not |
| 11 | `javac` owns compile errors | Done. Fresh attributed results replace native compile-shaped findings in the editor and Problems; dependency epoch and banner wired. Quick fixes kept |
| 12 | Native Lombok | Done. Native Lombok members (`log`, `toBuilder`, `@SuperBuilder`, `@Singular`, `@FieldNameConstants`, `@Delegate`), records/enums and qualified annotations; server retries Lombok classes named through a static-context receiver |
| 13 | Java 25 grammar and class outputs | Done. Java 25 grammar, JDK and library module imports, project class outputs on the classpath, Gradle source excludes (model format 12) |
| 14 | Warnings compared with IntelliJ Inspect Code | Blocked: needs the user to close IntelliJ before `inspect.sh` is run; the IntelliJ scores under `audit/intellij/` are untouched |
| 15 | Wrong and missing completions | Done. Declaration keywords, annotation values, enum case lists, newline member access, compiling override stubs with bounds/throws/imports; corpus baseline ratcheted |
| 16 | Ranking and assistance | Partial. Parameter info lists every overload (up to six rows) and re-asks after a nested `)`; top-1/top-5 against IntelliJ still needs an IntelliJ run |
| 17 | Navigation and usages | Done. Find Usages streams partial results; Usages panel groups by kind (read/write/call/implementation); Go to Implementation includes lambdas, method references and library implementations with attached sources |
| 18 | Search Everywhere and recent files | Done. Read-only `paletteRows` probe action and `search-everywhere` scenario pass: class order, exact symbol first, fuzzy file match, and Recent Files putting the active file first and selecting the previous one (0 failures) |
| 19 | Missing refactorings (pull up, push down, extract superclass, move members, rename package) | Done. All five are wired through the provider, editor actions and Java Refactor menu; behavior tests compile and run before/after, unsafe moves refuse; preview and undo use the existing preview sheet and refactoring transaction |
| 21 | Spring Boot | Done. Petclinic opt-in test navigates beans, endpoints and properties; Spring Data repository interfaces are recognized as beans (false "No matching bean" errors removed). Spring suites: 106 tests pass |
| 20 | Debugging, Gradle, test runs | Done. Probe `debug-single-file` (watch, set value, inline values, steps), `java-test-debug` (Gradle test attach/debug), and existing debug scenarios pass; adapter attach covered by `debug-surfaces` |
| 22 | Git, database, ACP, LSP | Done on local fixtures: GitIntelligence 8, DatabaseKit 45, SubprocessKit 60, LSP 91 (1 skipped live), ACP/LSP/Git workspace 99 tests pass |
| 23 | Editor, performance, memory | Done. Release PerfHarness after numbers: 1 MiB line open 94 ms plain / 136 ms Java, keystroke p95 0.07 ms; 1,000 carets Enter 260 ms p50; 20k-line Enter/scroll within baseline noise (see PERFORMANCE_AFTER.md) |
| 24 | macOS experience, accessibility, security | Keyboard/accessibility/security suites pass; VoiceOver with the user not run (blocked on user) |
| 25 | Developer journeys and final report | Done. See FINAL_REPORT.md and updated CAPABILITY_MATRIX.md; remaining gaps are Task 14 IntelliJ warning comparison, Task 16 IntelliJ top-5 check, and the Task 24 VoiceOver session with the user |

## Notes for the next person

- Behavior tests compile and run a Java fixture before and after a refactoring: `Tests/PenumbraTests/JavaIntelligence/Support/JavaBehaviorProbe.swift`.
- Run tests with `JAVA_HOME` set to a JDK 24 or later. Set `PENUMBRA_LOMBOK_JAR` to a Lombok jar (1.18.34 or later) to run the Lombok server test; the jar is not in the repository.
- After editing the analysis server, rebuild the committed jar with `Umbra/Sources/Umbra/Tools/JavaAnalysisServer/build.sh`.
- `Scripts/check-lint.sh 9031fdf6` reports violations added since the start of the branch.
- Scratch material (baseline logs, drafts for Task 3) is in `.build-audit/intellij-parity/`, which Git ignores.
