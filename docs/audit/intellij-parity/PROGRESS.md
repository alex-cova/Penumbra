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
| 8 | False-error sweep | In progress. balatro4j is 0/0 after fixes; petclinic is 0/0; jhipster has DIAG-013 in a build-excluded file. halo exposed REL-001 before its sweep finished and must be rerun |
| 9 | Analysis server with annotation processors | Done; the editor does not use `analyzed` until Task 11 |
| 10 | `javac` build inputs | Done. Processor-project outputs must already have been built; the banner says so when they are not |
| 11 | `javac` owns compile errors | Done. Fresh attributed results replace native compile-shaped findings in the editor and Problems; dependency epoch and banner wired. Quick fixes kept |
| 12 | Native Lombok | Not started |
| 13 | Java 25 grammar and class outputs | Java 25 grammar and JDK module imports done. Library-module imports and class-output dependencies remain |
| 14–25 | Warning comparison, completion, navigation, missing refactorings, debugging, Spring, other tools, editor, macOS, journeys, report | Not started |

## Notes for the next person

- Behavior tests compile and run a Java fixture before and after a refactoring: `Tests/PenumbraTests/JavaIntelligence/Support/JavaBehaviorProbe.swift`.
- Run tests with `JAVA_HOME` set to a JDK 24 or later. Set `PENUMBRA_LOMBOK_JAR` to a Lombok jar (1.18.34 or later) to run the Lombok server test; the jar is not in the repository.
- After editing the analysis server, rebuild the committed jar with `Umbra/Sources/Umbra/Tools/JavaAnalysisServer/build.sh`.
- `Scripts/check-lint.sh 9031fdf6` reports violations added since the start of the branch.
- Scratch material (baseline logs, drafts for Task 3) is in `.build-audit/intellij-parity/`, which Git ignores.
