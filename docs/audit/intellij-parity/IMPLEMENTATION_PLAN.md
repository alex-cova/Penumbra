# IntelliJ parity: implementation plan

Approved 2026-12-30. Branch `intellij-parity`, local commits only, never pushed. Progress is in `PROGRESS.md`.

## Scope

| | |
|---|---|
| Priority | Java: false errors, completion, navigation, refactoring |
| Stack | Gradle with Lombok, MapStruct, JPA metamodel, Dagger, Immutables |
| References | `javac` for errors, IntelliJ Inspect Code for warnings, short manual IntelliJ checks by the user |
| Out of scope | Native Kotlin intelligence, plugin API, settings import |
| Done when | The initiative's definition of done, plus zero false errors on the test projects |

The older scorecard in `audit/intellij/` stays as history; its scores are not changed.

## Design decisions

1. **`javac` owns compile errors.** When `javac` attributed a file, its errors replace the native engine's compile-shaped findings. The native findings fill in only when `javac` cannot check the file (no model or JDK, a parse error, a failed run).
2. **Refactorings preserve behavior or refuse.** Tests compile and run a program before and after each transformation. Compiling alone would miss a setter that does nothing.
3. **Edits apply all or nothing.** Every file is checked against the text the plan was made from before anything is written, and a failed write restores the files already written.

## Test projects

`balatro4j`, spring-petclinic, jhipster-sample-app-gradle (MapStruct, JPA metamodel), halo (Lombok, multi-module), and a repository fixture with every Lombok and processor case including a processor module. Public projects are pinned to a commit and cloned into a cache. Only scratch copies are synced, built or refactored.

## Tasks

| # | Task | Demo |
|---|---|---|
| 1 | Baseline: build, every suite, performance, Phase 0 documents | Documents with results from `HEAD` |
| 2 | Older data-loss and security leads (Git G-01, G-05, input-method edits, repository run configurations) | Each lead fixed or closed with evidence |
| 3 | All-or-nothing apply for workspace edits | A file changed during a preview: Apply changes nothing |
| 4 | Encapsulate Field and Inline Method | Same program output before and after |
| 5 | Inline Variable and Extract refactorings | Extracting `it.hasNext()` from a `while` condition is refused |
| 6 | Move Class, Safe Delete, Organize Imports | Moving a class referenced by full name leaves the project compiling |
| 7 | Conflict checks for Rename and Change Signature | Renaming a local to a field's name warns |
| 8 | False-error sweep over the test projects | Report of false errors by source, file and line |
| 9 | Analysis server with annotation processors | A MapStruct mapper is checked without the CLI fallback |
| 10 | Give `javac` the build's real inputs (`-A`, `--enable-preview`, processor modules, Lombok) | Any single open fixture file shows no `javac` errors |
| 11 | `javac` owns compile errors | Fixing a method in one file clears the error in another |
| 12 | Native Lombok support | `log.` and `toBuilder().` complete |
| 13 | Java 25 grammar, class-output dependencies, `Functions.java` syntax reports | Zero false errors on all test projects |
| 14 | Warnings compared with IntelliJ Inspect Code | Per-rule comparison before and after |
| 15 | Wrong and missing completions | "implement methods" leaves a compiling class |
| 16 | Ranking and assistance | Top-1/top-5 before and after, 20 positions checked in IntelliJ |
| 17 | Navigation and usages | Usages appear as they are found |
| 18 | Search Everywhere and recent files | Probe scenario with expected ranks |
| 19 | Missing refactorings (pull up, push down, extract superclass, move members, rename package) | Pull up a method with preview and undo |
| 20 | Debugging, Gradle, test runs | Watches, set value, attach, test debugging in the probe |
| 21 | Spring Boot | Navigate beans, properties and endpoints in petclinic |
| 22 | Git, database, ACP, LSP | Daily workflows on local fixtures, no paid agents |
| 23 | Editor, performance, memory | Before and after numbers, including 1 MB lines and 1,000 carets |
| 24 | macOS experience, accessibility, security | Keyboard checks, VoiceOver with the user |
| 25 | Developer journeys and final report | Before and after capability matrix |

## Rules

- A failing test first; findings recorded in `FINDINGS.md`; `PROGRESS.md` updated after each task.
- Full suites under `caffeinate -u -d -i -s`. Performance measured in Release.
- Libraries stay App Store safe and independent of the app. Rebuild the bundled jar after changing the analysis server.
- Ask before IntelliJ runs (it must be closed).
