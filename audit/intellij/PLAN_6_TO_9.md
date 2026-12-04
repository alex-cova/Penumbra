# Plan: IntelliJ parity from 6/10 to 9/10

Scope: `INTELLIJ_PARITY.md` scores the Java IDE experience at 6/10. This plan raises it. **Out of scope: the plugin API and settings import.**

Target: overall mean of at least 8.5, with gaps 1 to 3 of `INTELLIJ_PARITY.md` closed and verified on a second project. Project model is capped at about 7 without the plugin API and settings import.

This file is the phase list in short, plus the state of Phase 0. The phase descriptions were condensed from the plan as first written; the Phase 0 section is the current record.

## Phases

| Phase | Name | What it does |
| --- | --- | --- |
| 0 | Measure | A window probe that drives the real Umbra window, and a harder benchmark, so "Unverified" rows become measured or stay unverified for a stated reason |
| 1 | Error-tolerant model | **DONE (partial scope):** the stored reference graph works on a file that does not parse, without trusting a recovered tree to move declarations (gap 1). Sound members stored, damaged members and their names resolved on demand; unbalanced braces stay unstored. Completion/inspection on a red file still use the live tree |
| 2 | Compiler errors in the buffer | **Mostly done:** the warm server feeds keyed diagnostics to the buffer; key-driven fixes now cover cannot-find-symbol (method, local variable), lossy cast, uninitialised variable, non-static from static, assign to final, missing `;`, plus the existing import, throws, implement and return fixes. All seven new ones driven through Alt+Enter in the window (probe `quick-fixes`, Debug). Edit to compiler error measured on Release: 650 ms before, 356 ms after removing a stacked wait (Autoreparse Delay plus about 56 ms). Same seven fixes and 372 ms median on a synced one-module Gradle project (no dependencies). Second batch of six fixes (remove @Override, unreachable, replace with assignment, change type, add method body, remove catch) also driven in the window. Real project (balatro4j, Release): 455 ms warm median edit to compiler error, and three fixes applied. Open: a third batch (wrong argument count, private access, abstract instantiation, public class in the wrong file) also driven; no fix yet for a wrong argument type, for declarations in other files, or `cant.resolve` of a field or class, and keys with no fix (other incompatible types, already.defined, access errors, cant.apply.symbol) |
| 3 | Inspection depth | **Started:** package and type nullness defaults (`@NullMarked`, `@NonNullApi`, ...) from source, `package-info.java` and class files (done, unit-tested; not driven on the fixture or swept on Spring). `@Contract` (done, unit-tested): same file, and across files and libraries through the stub (index v10), class-file annotations and a call prepass; not swept on a project with JetBrains annotations, cost not measured. Open: provably un-overridden public methods (gap 2). `unreachable-code` on a folded branch is deliberately not flagged: the analyzer matches javac, as IntelliJ's own report there is "condition always true/false" |
| 4 | Refactoring completeness | Drive the refactoring transaction and undo in the window, fix what it finds (gap 4) |
| 5 | Navigation and search | Type filters on structural search (gap 5), Search Everywhere and recent files verified |
| 6 | Run, test and debug in the window | Gutter run and test, clickable errors, debugger surfaces in the editor |
| 7 | Formatter and version control | Formatter ranges on a broken file, rearrange, shelve (gaps 6, 8, 9) |
| 8 | Project model | Whatever the project model can reach without a plugin API or settings import (cap about 7) |
| 9 | Responsiveness | Main-thread stalls, typing during indexing, cold start |

## Standing constraints

- Commit or push only when asked.
- The backlog board, `https://github.com/users/alex-cova/projects/2`, is public: file class names and plain descriptions only.
- Do not put the user's personal details in external requests.
- Do not build the palette hooks unprompted; they are on the board.
- Release numbers from the probe are a best case until a run exists with Gradle trusted and synced on a real project.

## Phase 0: state

Tooling: `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift` (compiled only with `DEBUG` or `-DUMBRA_AUDIT_PROBE`) and `audit/intellij/probe/run_probe.py`. Details, limits and findings: `audit/intellij/probe/README.md`.

### Done

| Row of `INTELLIJ_PARITY.md` | How it was driven | Result |
| --- | --- | --- |
| Popup paint | `completion` step, `CompletionLatencyTrace` up to `panelDraw` | Release best case 20 to 29 ms first draw |
| Completion and go to definition in the window | `completion`, `action` steps | Go to definition: 32 to 46 ms inside an identifier; **does nothing with the caret right after one** (finding) |
| Back and forward | `navigateBack` / `navigateForward` actions in `main` | Driven |
| Refactoring undo | `rename`, `undoRefactoring`, `readFiles` | Exact text restored with no background tab; **undo leaves an open background tab renamed and dirty** (finding) |
| Main-thread monitors | heartbeat thread and run-loop observer, checked against known answers (`monitor-check`) | Both pass their controls |
| Gutter Run | real mouse-down on the line-marker column (`gutter-run`, `gutter-run-plain`) | Menu is right; plain folder starts a session in about 85 ms and prints `42`; a Gradle project shows the trust sheet |
| Clickable build errors in Problems | `problems`, `clickProblem`, `build-errors` (real Gradle build) | Rows open the file at the right line and column. Found and fixed: Gradle's indented javac output made rows unopenable (`JavacOutputParser`) |
| Debugger in the window | `debug-session`: breakpoint by line-number click, Debug from the gutter menu, stop, frames, variables, execution band, inline values, step, evaluate, stop | All pass; about 830 ms from Debug to the stop in a small Gradle project (Debug build) |

### Not done

Each item says why and what it needs.

**Rows still Unverified**

1. **Search Everywhere, recent files, recent locations.** No scriptable entry point. Backlogged as "Audit probe: palette hooks for Search Everywhere and recent files" (planned as `@_spi(Audit)` accessors, after `@_spi(Benchmarks)`). Needs the user to say go.
2. **Debug tool window, remaining parts.** Console, Memory and Overhead panes; Smart Step Into; Run to Cursor; watches and Set Value; debugging a test; attaching to a running JVM. The session methods the panel's buttons call exist; the probe has ops only for resume, step over, step into, step out and evaluate.
3. **Swift (LLDB DAP) and TypeScript (js-debug).** Java's result does not transfer. Not started.
4. **DONE for the Gradle/project console (Release, `build-errors`): clickable paths.** The Gradle, Maven, npm, SwiftPM and Xcode console had no links at all; `IDEConsoleLocations` now links `path:line[:col]` (javac, Kotlin, Swift, Maven shapes) in process output, and a click opens the file at that position (`IDEWorkspace.openConsoleLocation`). The probe finds the console's text view, clicks the link through its delegate and checks the caret. The Run console's stack-frame links were already there and are not driven.
5. **Refactoring undo from the menu and ⌘Z, and its conflict alert.** The probe calls `IDEWorkspace.undoRefactoring`; the menu item, the shortcut and the alert were not clicked.
6. **Popup paint on screen.** The probe stops at the controller's own `panelDraw`; the window server putting the frame on screen is not measured.

**Measurements that need something the probe does not have**

7. **DONE (balatro4j, Release probe, 2026-12-03): Gradle-trusted real-project benchmark.** `--scenario real-project --fixture <project>`: synced 3 modules and 15 dependencies in about 58 s from an empty Gradle home (downloads included), `canProveAbsence` true, first Java file open about 330 ms. Original note: Every number above is a best case from a fixture. Needs a project the user picks, with Gradle trusted and synced, and network access or an offline dependency cache.
8. **DONE with a caveat: cold-cache launch.** After `sudo purge` (run by the user in Terminal; `sudo` cannot prompt through `!`): class resolves 675 ms after the folder opens, first Java open 306 ms, worst main-thread stall 334 ms. The probe copies the binary and the project after the purge, so those files were warm: this is cold for the system and JDK caches, not for the app binary or the project. Original note: Needs `sudo purge`, which the agent cannot run. The user can run it, or run the launch after a reboot.
9. **DONE: typing during indexing.** 1,100 characters typed 60 ms apart across the whole sync and jar indexing (about 70 s): `insertText` p50 0.85 ms, p95 1.09 ms, max 4.7 ms; no main-thread stall of 50 ms or more after the first file opened. Original note: The fixture indexes in under a second, so typing never overlaps an index build. Needs the real project from item 7.
10. **Release run of the newer scenarios.** `gutter-run`, `gutter-run-plain`, `problems`, `build-errors`, `debug-session` and `debug-single-file` ran on the Debug build only. Their behaviour is established; their timings are not Release timings. Rebuild with `-Xswiftc -DUMBRA_AUDIT_PROBE` into `Umbra/.build-audit` (about 3 minutes) and run with `--release --no-build`.

**Open questions and findings without a root cause**

11. **EXPLAINED: about 300 ms heartbeat stall at project open is the Gradle trust sheet.** `sample` shows `promptGradleTrust` → `IDEAlert.present` → AppKit's sheet animation in a nested run loop (`NSSheetMoveHelper`); the main queue waits 300 to 580 ms. Control: the same fixture without Gradle files has no such stall (3 of 3 runs, worst 177 to 197 ms, from window creation and first text open). Not an app block. Original note: The two monitors disagree and `sample` shows an idle main thread. Do not report it as an app stall. Next step: instrument `openProjectFolder` and what it starts, one piece at a time, against both monitors.
12. **FIXED in `bddb4f5a`, no test or probe run behind it yet.** Background-tab undo bug. Root cause read from code only (`openBufferText` sees an empty model text for an open tab that is not showing, so the transaction falls back to disk). Not traced with a debugger or a test.
13. **FIXED in `bddb4f5a`** (`EditorIntelligenceController.navigate` asks about the name that ends at the caret), no probe re-run. Go to definition at the end of an identifier. Reproduced; the cause is not traced.
14. **Chain completion site.** Why the chain-completion site yields no chain at invocation 2 is not explained. A change to the site was tried and reverted.
15. **FIXED in `6215f2df`; `debug-single-file` passes on Release (stop at the breakpoint, variables `args` and `value = 21`, `value * 2` evaluates to 42, Stop ends it).** Was: a lone `main` cannot be debugged. `JavaRunConfiguration.supportsDebugLaunch` is false for `.singleFile`; the gutter still offers Debug and the reason goes to the Gradle console. Recorded by `debug-single-file`, which passes while the gap exists; invert its check when fixed. Belongs to Phase 6.

**Housekeeping**

16. **STALE (committed).** Uncommitted work. The debug ops and scenarios (`IDEAuditProbe.swift`, `run_probe.py`, `README.md`) are not committed. Last commit: `cda03765`.
17. **Parity doc not updated.** `INTELLIJ_PARITY.md` still lists the rows above as Unverified and the Debugger and Run scores as "editor was not stopped" / "gutter was not clicked". Update it when Phase 0 closes.

### Not in Phase 0

From the Unverified list of `INTELLIJ_PARITY.md`, these belong to later phases or need things outside the repo: Move Class visibility warnings (needs a Gradle project model in the harness), format on save against an `.editorconfig`, shelve, a measured comparison against IntelliJ itself, and typing latency on the current revision (F-02).

### Phase 0 is done when

Each row above is measured, or stays Unverified with a stated reason that is written in `INTELLIJ_PARITY.md`. Items 7 to 9 and 11 are the ones that change a score; items 1 to 6 change only whether a row says "Unverified".
