# Window probe

Phase 0 of the IntelliJ parity plan: drive the real Umbra window, not the libraries, so the rows that
`INTELLIJ_PARITY.md` lists as "Unverified" become measured or stay unverified for a stated reason.

```bash
python3 -I audit/intellij/probe/run_probe.py                    # Debug build: behaviour only
python3 -I audit/intellij/probe/run_probe.py --release          # Release build with the probe: timings count
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario background-tab
```

`--release` builds into `Umbra/.build-audit` with `-Xswiftc -DUMBRA_AUDIT_PROBE`, so the shipped release
build is untouched. Logs and JSON reports go to `audit/intellij/logs/probe-*`.

## How it works

- `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift`, compiled only with `DEBUG` or `UMBRA_AUDIT_PROBE`.
  It reads a JSON script (`UMBRA_AUDIT_PROBE_SCRIPT`), runs each step on the main actor and writes a JSON
  report. It refuses to start unless `UMBRA_AUDIT_PROBE_ROOT`, `HOME`, `CFFIXED_USER_HOME` and
  `--session-dir` are inside one disposable folder and the executable is named `UmbraAuditProbe-…`.
- `run_probe.py` copies the fixture into that folder, launches a copy of the binary with a clean
  environment, collects the report, checks it, and deletes the folder and the defaults domain.
- Each scenario is a fresh launch on a fresh copy of the fixture.

## What a step does, and what it does not

| Step | Path taken | Not covered |
| --- | --- | --- |
| `type`, `typeTimed` | `TextView.insertText`, the path after the input method | key events, the input method, key repeat |
| `completion` | `insertText` of the trigger, then the controller's own `CompletionLatencyTrace` up to `panelDraw` | the window server putting the frame on screen |
| `action` | `TextView.perform(EditorActionID)`, what a keymap binding calls | the menu item and the shortcut |
| `rename` | `perform(.rename)` → controller → `IDEWorkspace.applyRefactoring`; the name prompt is answered by wrapping `onRequestRename` | the prompt sheet and the preview sheet |
| `undoRefactoring` | `IDEWorkspace.undoRefactoring`, the Edit menu's action | the menu item and ⌘Z |
| `gutterClick` | a left mouse-down at the middle of the line-marker column on a line, through `NSWindow.sendEvent` (the window's own hit test and `GutterLineMarkerView.mouseDown`) when the window is key, else delivered to the view that hit test returns (the report says which: `path`, `windowWasKey`); the menu is taken by `IDERunGutterMenu.auditPresenter` instead of blocking, then an item is chosen with `performActionForItem` | the pop-up's tracking and drawing; the mouse-up is sent but the menu is not tracked |
| `problems`, `clickProblem` | what `IDEProblemsStore.files` lists, and `IDEWorkspace.openProblem(_:)`, which the panel's row click calls | the SwiftUI row and its hit test |
| `buildGradle` | the Build Project toolbar action (`buildGradleProject()`), waiting for Gradle to go idle | the toolbar button |
| `waitSheet`, `dismissSheet` | the alert sheet's text, and `performClick` on the named button | |
| stall monitor | a thread posts to the main queue every 5 ms and times the round trip; gaps of 50 ms or more are recorded with the running step | a slow frame that never blocks the queue |

## Limits that move the numbers

- **No Gradle.** The throwaway profile has no Gradle trust and no `gradle` on `PATH`, so the sync fails
  (`Gradle sync failed: No gradle found`) and `canProveAbsence` stays false. Missing-class checks and other
  classpath-based work stay off, and a real project's sync and extra indexing are not in any timing here.
  Read every release number as a best case until a run exists with Gradle trusted and synced; the
  real-project benchmark is where that run belongs. Go to definition, rename and undo do not depend on it.
- **Release means this build only.** `--release` is the probe build in `Umbra/.build-audit`, with a warm
  file cache from the build that just ran.
- **The fixture indexes in under a second**, so "typing during indexing" does not overlap an index build here.

## Release numbers (best case: no Gradle; fixture, warm cache; 2 launches, then 1 with `--sample`)

| Measurement | Value |
| --- | --- |
| Keystroke to the completion panel's first draw (`widget.`, 33 items) | 26.6 ms (presented at 20.4 ms) |
| Go to definition, caret inside the identifier | 32 ms to `WidgetProcessor.java:4` |
| `insertText` synchronous cost while the project opens | p50 0.48 ms, p95 1.28 ms, max 2.34 ms |
| Stall monitors at project open | **unresolved**, see below |

## Unresolved: ~300 ms at project open

Opening the 189-file fixture as a project makes a `DispatchQueue.main.async` heartbeat wait about 300 ms
(295–309 ms, 3 of 3 runs, in the 1.5 s after `openFolder`, while the probe itself is idle). The same opens
with no project folder never exceed 142 ms. Whether this is the app blocking its main thread is **not
established**:

- The heartbeat and a main-thread run-loop observer both pass known-answer controls (a 300 ms block reads
  295 ms and 300 ms; every core busy with the main thread idle reads nothing). The observer saw a 366 ms busy
  pass in one of three project-open runs and nothing over 147 ms in the others.
- `sample` of a run in which the heartbeat reported 293 ms shows the main thread idle in its run-loop wait
  for 6,378 of 6,571 ms and busy or waiting on anything else for 189 ms in total, with no synchronous wait.
- So a 300 ms contiguous block is not in the sample, and the heartbeat's number is not explained. A first
  claim in this file that the stall was "in the first document open" was wrong: it was an attribution bug (a
  stall was named for the step running when it ended, not when it happened; fixed with a label log), and the
  `no-folder` and `first-open` scenarios showed it follows `openFolder`, not the first open.

Not a pass or a fail in `run_probe.py` until it is explained. Next step: instrument `openProjectFolder` and
what it starts, one piece at a time, against both monitors.

## Findings so far

1. **Go to definition does nothing with the caret right after an identifier** (`widget|;`, and `apply|/*…*/(`).
   Inside the identifier it moves in about 50 ms. IntelliJ resolves both.
2. **Undoing a refactoring leaves an open background tab renamed.** When a refactoring edits a file that is
   open in a pane but not showing, `openBufferText` sees an empty model text and the transaction falls back
   to the file on disk. Undo then reports success and the tab stays renamed and dirty (scenario
   `background-tab`, A). If the tab is selected before the undo, the undo is refused (B). Not yet traced
   past reading `sourceText(for:)` and `IDEWorkspace.perform(_:)`.

Rename, one undo and the closed files and the open buffer: restored byte for byte when no background tab is
involved (scenario `main`).

3. **Gradle's compile errors were listed with a path that cannot be opened** (scenario `build-errors`, fixed).
   Gradle prints `javac`'s lines two spaces in. `JavacOutputParser` kept the indent as part of the file name, so
   `fileURL(for:)` read an absolute path as relative and the row's file was `<project>/  /private/…/Bad.java`;
   clicking it made `openDocument` raise a modal error alert (which blocked the whole app). The caret column
   also counted the indent (19 and 10 where the line has 17 and 8), and the last error's message swallowed
   Gradle's trailer (`2 errors`, `* Try:`, `BUILD FAILED`) because the summary line was indented too, so the two
   copies of that error were not merged. Fixed in `JavacOutputParser` (`testGradleIndentedLinesKeepPathAndColumn`
   fails without it). After the fix: two rows, each opens the file on the right line and column.
4. **Run on a `main` in an untrusted Gradle project shows the trust sheet and starts nothing** (scenario
   `gutter-run`). That is the intended behaviour, and the probe now reads and answers the sheet. In a folder that
   is not a Gradle project (`gutter-run-plain`) the same click starts a run session: item chosen to running
   session in about 85 ms (Debug), the program's output `42` in the console.

The Gradle scenario (`build-errors`) is the only one that runs with `gradle` on `PATH` and trusts a project: a
two-file offline project written into the disposable root, built with the machine's own Gradle and JDK. The
build takes about 400 ms after the daemon is up.

## Not yet driven

Search Everywhere and recent files (backlogged: they need palette hooks), inline values and the debug tool
window, and clickable errors **in the console** (the Problems rows are driven; a click on a path in the Gradle or
Run console is not). The Gradle-trusted benchmark on a real project and the cold-cache launch are also open.
