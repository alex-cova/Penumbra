# Window probe

Phase 0 of the IntelliJ parity plan: drive the real Umbra window, not the libraries, so the rows that
`INTELLIJ_PARITY.md` lists as "Unverified" become measured or stay unverified for a stated reason.

```bash
python3 -I audit/intellij/probe/run_probe.py                    # Debug build: behaviour only
python3 -I audit/intellij/probe/run_probe.py --release          # Release build with the probe: timings count
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario background-tab
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario project-replace
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario palette
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario editor-basics
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario editor-highlighting
python3 -I audit/intellij/probe/run_probe.py --scenario java-navigation
python3 -I audit/intellij/probe/run_probe.py --scenario editor-appearance
python3 -I audit/intellij/probe/run_probe.py --scenario extract
python3 -I audit/intellij/probe/run_probe.py --scenario completion-context
python3 -I audit/intellij/probe/run_probe.py --scenario index-follow
python3 -I audit/intellij/probe/run_probe.py --scenario completion-chain
python3 -I audit/intellij/probe/run_probe.py --scenario keybinding
python3 -I audit/intellij/probe/run_probe.py --scenario symbols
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
| `quickFix` | `TextView.perform(.showContextActions)` (Alt+Enter), retried until the named row is offered, then the panel's own `onSelectAction` | the key event, the popup's paint, mouse selection |
| `type`, `typeTimed` | `TextView.insertText`, the path after the input method | key events, the input method, key repeat |
| `completion` | `insertText` of the trigger, or `triggerCompletion` when `text` is empty, then `CompletionLatencyTrace` up to `panelDraw`. With `expect`, it keeps reading the popup until those labels are present | the window server putting the frame on screen |
| `action` | `TextView.perform(EditorActionID)`, what a keymap binding calls | the menu item and the shortcut |
| `rename` | `perform(.rename)` → controller → `IDEWorkspace.applyRefactoring`; the name prompt is answered by wrapping `onRequestRename` | the prompt sheet and the preview sheet |
| `undoRefactoring` | `IDEWorkspace.undoRefactoring`, the Edit menu's action | the menu item and ⌘Z |
| `gutterClick` | a left mouse-down at the middle of the line-marker column on a line, through `NSWindow.sendEvent` (the window's own hit test and `GutterLineMarkerView.mouseDown`) when the window is key, else delivered to the view that hit test returns (the report says which: `path`, `windowWasKey`); the menu is taken by `IDERunGutterMenu.auditPresenter` instead of blocking, then an item is chosen with `performActionForItem` | the pop-up's tracking and drawing; the mouse-up is sent but the menu is not tracked |
| `problems`, `clickProblem` | what `IDEProblemsStore.files` lists, and `IDEWorkspace.openProblem(_:)`, which the panel's row click calls | the SwiftUI row and its hit test |
| `findInFiles`, `replaceInFiles` | opens the drawer and runs the workspace search, replacement preview, and Apply action. The fixture checks matching an unsaved buffer, editing a closed file, and restoring both through workspace undo. | keyboard and mouse interaction with the drawer and preview |
| `palette` | presents Find Action, Go to File, or Search Everywhere, inserts the query in the live AppKit field editor, and sends its Return command. | macOS shortcut dispatch and mouse selection |
| `paletteRows` (`search-everywhere` scenario) | opens Search Everywhere, Go to File or Recent Files, types the query in the field editor and reads the ranked rows through the read-only `CommandPaletteController.auditRows` snapshot without confirming. The scenario checks class ordering, exact symbol rank, fuzzy file rank and Recent Files initial selection. | macOS shortcut dispatch, mouse selection and confirming a row |
| `editor-basics` | asserts multi-caret and selection edits, selection restoration through undo, redo, bracket navigation, automatic pairing and indentation, and line and block comment toggles in the live editor. | external shortcut dispatch, mouse, IME, and visual bracket highlighting |
| `editor-highlighting` | reads typeset foreground colours in Java, Swift, and TypeScript before and after the semantic-highlighting preference, and reads bracket-emphasis ranges with automatic insertion on and off. | other languages, pixels, shortcuts, and the mouse |
| `java-navigation` | in a two-file Java folder, completes a field and a method after `.`, completes after a local `var`, then goes to the implementation, the type declaration, and the usages panel. | other languages, members across modules, lambda parameters, overloaded methods, generics, shortcuts, and the mouse |
| `editor-appearance` | changes the editor font, line height, zoom, and theme through the settings apply path, then reads the typeset font, line height, and keyword colour. | a second window, other themes, pixels, shortcuts, and the mouse |
| `extract` | extracts a Java and a Swift variable, then a Java and a Swift method, through the editor action. The probe answers the name prompt. | mutated locals, side effects, a following compile, shortcuts, and the mouse |
| `completion-context` | completes a local in a statement and a field after `.` in Java, Swift, and TypeScript, then accepts an unimported Java class. | Python, private members, a following compile, shortcuts, and the mouse |
| `index-follow` | opens a plain Java folder, then writes and rewrites a class outside the editor and waits for the index. | Gradle modules, TypeScript, a renamed file path, shortcuts, and the mouse |
| `index-rename` | renames a Java file and a TypeScript file outside the editor, then writes and rewrites a TypeScript class. | a second module, shortcuts, and the mouse |
| `swift-quick-fix` | applies Safe delete and Use 'contains(where:)' through the context-actions panel, then `swift build`s the package. | the remaining Swift inspections, the toolbar button, and the mouse |
| `typescript-diagnostics` | opens a TypeScript file with a syntax error, clicks the Problems row, then types the missing character and reads the panel again. | an LSP server, shortcuts, and the mouse |
| `explorer-link` | expands a symlinked folder in the live project tree, lists a nested file, refuses New File, rename, duplicate, trash, and move through the link, and sees a file added outside after expanding again. | the disclosure triangle's hit test and the error modal |
| `excluded-folder` | marks a folder excluded and checks that the Explorer hides it, Go to File drops its file, and Find in Files skips it. | the context menu click and Show Excluded Files in the UI |
| `swift-build-error` | builds a package that does not compile and opens the compiler error from Problems. | the toolbar button and the mouse |
| `swift-package` | runs `swift build` and `swift test` on a package with a library target and a test target. | the toolbar button and a failing test |
| `swift-manifest` | opens a package with two executable products and a test target, then reloads after `Package.swift` gains another executable. | the reload banner's button click |
| `swift-modules` | opens a library target and an executable that imports it, then runs `swift build` and checks the executable product exists. | the toolbar button |
| `swift-stream` | runs an executable that prints to stdout, waits, then writes stderr, and checks both lines arrive in the SwiftPM console while the command is still running. | the toolbar button |
| `swift-cancel` | cancels SwiftPM import while the manifest is still parsing, reloads, then stops `swift run` after the program prints `started`. | the Stop button click |
| `swift-diagram` | opens a package that depends on a local package that depends on another, then runs SwiftPM: Show Package Dependencies from Find Action and reads the diagram tab. | a click on the drawn boxes |
| `swift-conflict` | resolves a package that requires version 2 of a local git package tagged 1.0.0, opens the Problems row, then resolves again after the requirement becomes 1.0.0. | the Problems row click is `openProblem` |
| `swift-launch` | runs two SwiftPM executables with different arguments and working directories and reads what each process printed. | the Run button |
| `swift-toolchain` | selects a stand-in `swift`, then checks that package sync and `swift build` both invoke it. | the Settings field |
| `terminal-pty` | opens the integrated terminal, reads `tty` and `stty size`, resizes the pane, and reads `stty size` again. | the Terminal menu click |
| `terminal-sessions` | opens two terminal tabs, sets a different shell variable in each, switches between them, and closes one. | the tab click |
| `terminal-colors` | prints 16-color, 256-color, and truecolor samples and reads the colors the terminal paints. | the Terminal menu click |
| `terminal-unicode` | prints CJK, a combining character, and an emoji, checks their columns, then copies and pastes them. | the mouse selection |
| `run-config` | saves Application, Java File, Gradle, JUnit, and Maven configurations, stores the Java file one in the project, and runs it. | the dialog buttons |
| `run-config-gradle` | launches saved Gradle run, Application, and JUnit configurations after a Gradle sync. | the dialog buttons |
| `run-config-maven` | launches a saved Maven package configuration. | the dialog buttons |
| `gradle-modules` | syncs a two-module Gradle build, reads its tasks and module link, runs `:app:probeSlow`, then cancels a second run. | the sidebar and the Stop button |
| `gradle-run-config` | saves a Gradle run configuration for `:app`'s `probeApp` task and launches it. | the Edit Configurations fields and buttons |
| `gradle-toolchain` | opens a Gradle 8.14 wrapper, which cannot start on the newest JDK. | the Gradle console |
| `gradle-dependencies` | opens the Gradle library diagram for a module whose dependency asks for an older slf4j than the one Gradle selects. | the sidebar button |
| `maven-reactor` | reads a two-module Maven reactor, opens its library diagram, runs the exec plugin on `app`, then cancels a second run. | the sidebar and the Stop button |
| `maven-error` | compiles a Maven project whose source does not type-check, then opens the compiler error. | the Problems row |
| `maven-toolchain` | opens a Maven project whose toolchain is JDK 8 and a file that uses `HttpClient`. | the Problems list |
| `jdk-lambda` | waits for the JDK index, completes a lambda parameter, then jumps to `List.size`. | the completion list and the opened declaration |
| `rename-modules` | renames a method declared in `:lib` and called from `:app`, then compiles `:app`. | both files and the Gradle compile |
| `test-discovery` | opens a Java test and a Swift test and reads the gutter run buttons. | the gutter labels |
| `test-one` | runs one XCTest from the gutter menu and leaves the other test unrun. | Test Results and the SwiftPM command |
| `test-suite` | runs an XCTest class from the gutter menu so both methods run. | Test Results and the SwiftPM command |
| `java-suite` | runs one JUnit class from the gutter menu and leaves the other class unrun. | Test Results |
| `test-failure` | runs a failing XCTest from the gutter and opens the assertion line. | the editor line |
| `java-failure` | runs a failing JUnit method and opens the assertion from its stack frame. | the editor line |
| `xcode-failure` | creates a macOS app, fails one XCTest, and opens the assertion. | the editor line |
| `git-workflow` | stages, unstages, commits, amends, fetches, merges, pushes, checks out a remote branch, and opens one file's history. | Changes and History |
| `git-diff` | edits a committed file, reads the gutter change stripe, and opens the diff side by side and unified. | the stripe and both diff layouts |
| `nav-access` | goes to a Swift function and a TypeScript function, and reads the editor text area. | the declaration lines and the text area |
| `swift-debug` | debugs a Swift executable from the gutter through a breakpoint, step into, step over, and step out. | the Debug tool window |
| `js-debug` | debugs a JavaScript file under node: breakpoint, step over, into, and out. | the Debug tool window |
| `lsp-swift` | trusts SourceKit-LSP, lists its diagnostic, and goes to a definition in another file. | Problems and the editor |
| `python-completion` | trusts pylsp and completes a member on a typed instance. | the completion popup |
| `inline-completion` | enables the installed local model and shows its ghost text after a Java expression. | the editor |
| `inline-fim` | shows ghost text from a model that fills the hole before a suffix. | the editor |
| `agent-chat` | sends one message through the agent composer to the installed local model. | the agent transcript |
| `agent-context` | sends from two projects and checks each prompt carries only that project's open file. | the agent transcript |
| `agent-approval` | asks the local model to run one command and approves that card. | the agent transcript |
| `cancel-chain` | cancels an index walk, a superseded search, a completion request, and a running command. | the editor, Find in Files, and the run console |
| `java-test-debug` | debugs one JUnit method from the gutter and stops inside it. | the Debug tool window |
| `maven-test-debug` | debugs one Maven Surefire test from the gutter and stops inside it. | the Debug tool window |
| `swift-test-debug` | debugs one SwiftPM test from the gutter and reads the stop. | the Debug tool window |
| `swift-live` | runs an XCTest class and reads Test Results while a later test is still going. | the Test Results tab |
| `xcode-live` | runs an Xcode test class and reads Test Results while a later test is still going. | the Test Results tab |
| `completion-chain` | at `int n = `, asks for completion and reads `box.value` and `inner().value` from the popup. A second file types `al` and records whether `alpha` is listed before `alpine`. | a second hop such as `box.inner().value()`, String chains, a second Ctrl+Space, quality scores, shortcuts, and the mouse |
| `keybinding` | writes `keybindings.json` in the disposable home, then calls the Settings Reload path and reads the open editor's keymap. | the Settings button, menu key equivalents, shortcuts, and the mouse |
| `menu-keybinding` | writes `menu.find` in `keybindings.json` and reads the shortcut the Find menu item uses, then restores the preset. | the Settings button, the other menu items, and the mouse |
| `symbols` | waits until a Java class, a Swift function, and a TypeScript function are indexed, then Go to Symbol opens each declaration. | Python, menu shortcuts, and the mouse |
| `unsaved-definition` | types a method into an open Java buffer without saving, then Go to Definition from the call. | a JDK library class, other languages, shortcuts, and the mouse |
| `rename-languages` | renames a Swift function and a TypeScript export that each have a use in a second file, then undoes both. | a second module, a following compile, shortcuts, and the mouse |
| `buildGradle` | the Build Project toolbar action (`buildGradleProject()`), waiting for Gradle to go idle | the toolbar button |
| `gutterClick` with `action: lineNumber` | the same mouse-down on the line-number column; a plain click toggles a breakpoint. When the app is not the active one the window ignores the click, and the op calls `gutterLineClickHandler` instead (the report's `path` says so) | the mouse event itself, in that case |
| `waitDebugStop`, `debugStep`, `debugEvaluate`, `stopDebug` | `JavaDebugSession` as the Debug tool window's buttons call it (`resume`, `stepOver`, `stepInto`, `stepOut`, `evaluate`), and `IDEWorkspace.stopDebugging()`; the report reads the session, the frames and variables the panel lists, the editors' `lineBackgrounds` (execution line) and `supplementaryInlayHints` (inline values), and whether the Debug tab is selected | the SwiftUI panel's drawing and its buttons' hit tests |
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

1. **FIXED: go to definition did nothing with the caret right after an identifier** (`EditorIntelligenceController.navigate(kind:)` now asks about the name's last character) (`widget|;`, and `apply|/*…*/(`).
   Inside the identifier it moves in about 50 ms. IntelliJ resolves both.
2. **FIXED: undoing a refactoring left an open background tab renamed** (`IDEWorkspace.sourceText` now reads a file-backed tab's captured state via `WorkbenchDocument.storedFileBackedText`; the conflict dialog "Some files changed since Rename" came from the same stale read). Original finding: When a refactoring edits a file that is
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

5. **Debug in a synced Gradle project works end to end** (scenario `debug-session`: tiny offline project, Trust
   Project answered). A click on the line number sets the breakpoint; Debug from the run button's menu runs
   `classes`, starts the adapter and stops on that line about 830 ms after the menu item (Debug build, warm Gradle
   daemon, 2 runs). At the stop the frames list `demo.PauseHere.main:6`, Variables lists `args` and `value = 21`, the
   execution line has its band, and the inline values show `value = 21` on line 6 (and `args = …` on the signature
   line). `value * 2` evaluates to `42` in 11 ms. Step Over lands on line 7 in 67 ms, the band moves, `doubled = 42`
   appears on line 7 and the earlier value stays. Stop ends the session and clears the band and the values.
6. **KNOWN GAP: a lone `main` cannot be debugged** (scenario `debug-single-file`). The gutter menu offers Debug on
   a `main` in a plain folder (or any file that is not in a synced Gradle or Maven project), and choosing it starts
   nothing: `JavaRunConfiguration.supportsDebugLaunch` is false for `.singleFile` and the reason, "can't be
   debugged yet", is written to the Gradle console, which is a surprising place in a folder with no Gradle. Run on
   the same line works. IntelliJ debugs any `main`. The scenario records the gap (it passes while it exists); when
   it is fixed the check must be inverted.

The Gradle scenarios (`build-errors`, `debug-session`) are the only ones that runs with `gradle` on `PATH` and trusts a project: a
two-file offline project written into the disposable root, built with the machine's own Gradle and JDK. The
build takes about 400 ms after the daemon is up.

## Not yet driven

Search Everywhere and recent files (backlogged: they need palette hooks), the Debug tool window's other panes
(Console, Memory, Overhead), Smart Step Into, Run to Cursor, watches and Set Value, debugging a test, attaching to a
running JVM, and clickable errors **in the console** (the Problems rows are driven; a click on a path in the Gradle or
Run console is not). The Gradle-trusted benchmark on a real project and the cold-cache launch are also open.

## Real project and cold launch (opt-in)

`--scenario real-project --fixture <gradle project>` trusts the project, types through the whole sync, waits for
`canProveAbsence` and reports Gradle time, typing cost and stalls. `--scenario cold-launch` opens the project and
times the first indexed class and first Java open; run it right after `sudo purge` in a Terminal. Neither runs by
default. `--sample-at <step> <seconds>` starts `sample` when a step begins. The profile's Gradle home is empty, so a
run downloads Gradle's dependencies; give it JAVA_HOME for the project's JDK.

The roughly 300 ms stall at project open of a Gradle project is the trust sheet's animation (see PLAN_6_TO_9.md item 11).

## Quick fixes on compiler errors (scenario `quick-fixes`, Phase 2)

A plain folder with three files (`Fixes.java`, `Flow.java`, `Semi.java`; a parse error in one would hide the others' compiler errors, and flow errors such as an uninitialised variable only appear when attribution is clean). Each fix is taken from the real context-actions panel, and the buffer text after it is checked. Debug build, 2026-12-03: all seven pass (Create method, Create local variable, Cast, Remove `final`, Make static, Initialize variable, Insert `;`). The first panel after the file opens waits about 2 s for the warm `javac` to start; later rows are offered within about 50 ms of the compiler result being there. **Finding, fixed:** a missing `;` on the last statement of a block (`n = 3` before `}`) showed "Unexpected 'n'" because the tree-sitter problem was not recognised as a missing `;` and javac's own `';' expected` is dropped on that line; `JavaMissingSemicolon` now recognises the shape and the fix is keyed on the `java-syntax` source too. Release build (`359112ff`): the same seven pass. The "offered after" numbers are not latencies of the panel: the op waits up to 1.5 s for the panel, then retries every 0.4 s, so 1.9 to 2.0 s means the first attempt found no action yet (the compiler had not answered) and the next one did; the 26 to 50 ms rows were offered at the first attempt. The compiler's own latency from edit to error was not isolated.

## Edit to compiler error (scenario `error-latency`, `editAndWait`)

`editAndWait` makes one edit with `TextView.insertText` and polls `TextView.diagnostics` every 2 ms until a `javac` marker whose message starts with `name` is there; the clock starts when `insertText` returns. Six trials on a plain folder with the warm server, Release build (`359112ff` plus the change below): **before** the change 646 to 667 ms (median 651); **after** 353 to 382 ms (median 356). The cause was two waits stacked: the adapter's content debounce (`contentRefreshDebounce`, the 300 ms Autoreparse Delay) and the compiler service's own idle wait (also set to the Autoreparse Delay), then about 55 ms for the warm compile. `JavaCompilerDiagnosticsService.diagnostics(for:)` now skips its own wait when the compile will go to the warm server (the cold CLI keeps it). What is left is the Autoreparse Delay (a setting, 300 ms by default) plus about 56 ms. Not measured: a synced Gradle project, a large file, and the time for an error to **leave** (the marker drops with the edit that overlaps it, so the removal trials only restore the file).

### On a synced Gradle project (`quick-fixes-gradle`, `error-latency-gradle`)

Same steps, in a one-module offline Gradle project (`plugins { id 'java' }`, no dependencies) after the trust sheet and a finished sync (`synced(modules: 1, dependencies: 0)`, `canProveAbsence` true, about 5 s). Release build, 2026-12-03: all seven fixes pass; edit to compiler error 370 to 395 ms, warm median 372 ms (72 ms beyond the 300 ms Autoreparse Delay), against 356 ms on the plain folder. The extra 16 ms is not explained (more overlay and module work, or noise from six trials). **Limits:** the project has no dependency jars and one tiny file, so this is not a measurement of a real project; the real-project run (`real-project`, balatro4j) did not include these scenarios.

### Second batch (`quick-fixes-more`, `quick-fixes-more-gradle`)

Remove `@Override`, Replace with assignment, Change type, Change return type, Add method body, Remove unreachable statement, Remove catch clause. Release build, 2026-12-03, plain folder and one-module synced Gradle project: all seven pass in both. **Findings, fixed:** the first run failed two of them because the warm server reports `already.defined` over the whole declaration and writes types as `java.lang.String`; the CLI does neither, and unit tests built on CLI-shaped input passed. The two flow-phase fixes (unreachable, never thrown) show the 2 s first-attempt wait seen before: the compiler had not answered yet when the file was opened.

### Third batch (`quick-fixes-rest`, `quick-fixes-rest-gradle`)

Make not abstract, Make public, Remove extra argument, Add missing argument, Rename class to the file name. Release build, 2026-12-03, plain folder and synced one-module Gradle project: all five pass in both on the first run (the two fixes that depend on the warm server's ranges were written after the second batch's findings). Still without a fix: a wrong argument *type* with the right count, an access error whose declaration is in another file, an abstract class declared in another file, and `cant.resolve` for a field or class (only imports and local variables are offered).

### Real project (`real-project-errors`, opt-in)

`--scenario real-project-errors --fixture <gradle project>`, with a `JAVA_HOME` the project's wrapper supports (the probe inherits yours). balatro4j, Release, 2026-12-03, Gradle synced (3 modules, 15 dependencies, `canProveAbsence` true), edits in `Functions.java`: edit to javac marker first 596 ms, then 493, 471, 453, 455, 443 (warm median 455 ms, 155 ms past the 300 ms Autoreparse Delay, against 356/372 ms on the tiny projects). Cast to int, Create local variable and Remove final were each offered in 62 to 106 ms and applied. Worst main-thread stall of the run 573 ms (5 over 200 ms), not attributed.

Two failed runs first: with `JAVA_HOME` on JDK 27, the wrapper's Gradle 9.4.1 failed the sync with `Unsupported class file major version 71`. The console showed only "Gradle exited 1", and the app chose JDK 27 without a warning. Also seen, not investigated: `Functions.java` reports two `java-syntax` problems (lines 16 and 84) before any edit.

## Main-thread stalls on balatro4j (Phase 9, 2026-12-03)

The 573 ms worst stall of the earlier `real-project-errors` run sits on the `trust` step: it is the Gradle trust sheet's animation (PLAN_6_TO_9.md item 11), not editing. The 305 ms one during `synced` (the wait for Gradle and the Java index) was re-run with `--sample-at synced 45`. That run's latency numbers (edit to marker about 2.1 s, worst stall 1,117 ms, 38 over 200 ms) are **not comparable** with the earlier one: `sample` at 1 ms and a loaded machine perturb it, and the stalls fall in the add/rest steps after the sample window had ended. Do not quote them as a regression without a clean re-run.

What the sample does show (main thread, 26.5 s window): about 1.7 s busy, 1.1 s of it in `NSHostingView.layout` → SwiftUI graph update (no Umbra frames are symbolised inside it, so which view is unknown), and about 100 ms in `IDEProjectWatcher` batch → `IDEWorkspace.noteExternalChange` → `refreshPresentation` → `pathBreadcrumbItems`. The last one was avoidable: `noteExternalChange` refreshed the whole presentation on every watcher batch, and a Gradle sync writes files for minutes. It now refreshes only when a hex tab was among the changed paths. Not re-measured on Release.

Open: which SwiftUI view re-evaluates during sync. Next step is `IDEBodyDiagnostics.note` counters on the status bar, toolbar and Problems views while a sync runs.

### Body counters and observation fires (2026-12-03)

`real-project-errors` now reports, per step, how many times each view's `body` ran (`IDEBodyDiagnostics`, a `bodies` field on each step; views noted: root, toolbar, status bar, left sidebar, editor layout and tabs bar, Explorer and its rows, Structure, Problems, Gradle panel, terminal panel) and, over the whole run, how often each group of reads was invalidated (`observed`, `ObservationFireCounter` in `IDEAuditProbe.swift`, also written into the progress file so a hung run keeps it). Use the fires to find *what* wakes a view whose body count is high.

**Found and fixed.** During the 63 s Gradle sync the left sidebar and the terminal panel each re-evaluated about 140 times (2 per second) with nothing visible changing. Cause: the sidebar tabs and the bottom tabs ask `showsSourceControlTab`, which read `gitStatus.refreshState`, and the probe's copy of balatro4j has no `.git`, so every watcher batch ran `.loading` (tab visible) then `.unavailable` (hidden). In a real non-git folder the Changes and GitHub tabs did the same flicker. Now `IDEGitStatusModel` keeps `isKnownNotRepository` (no `.loading` announced again once a pass found no repository) and `isChromeVisible` (a stored flag that moves only when the answer does, so a git repository's stale/idle refreshes wake nobody). After: sync window 0 evaluations of both, `showsSourceControlTab` fired 2 times instead of 142. Not changed by it: the worst stall (571 ms, the trust sheet) and the edit-to-error latency (median 456 ms).

Runs vary: two runs on this machine read a warm median near 2 s with 38 stalls over 200 ms while WindowServer was busy; the same binary read 450 ms the next time. Repeat before believing a latency number.

Still open for Phase 9: `IDEFileTreeRow` evaluates 20 rows on every step (140 over the run) with nothing changing, and `IDEStatusBarPanel` 94 times; the 305 ms stall at `synced` is not attributed.

### Timing the sync stall separately from model publication

Three balatro4j runs used the same Release binary (`066e53374bd673e5`), JDK 25, a fresh project copy per run and the full `real-project-errors` scenario. All three passed. Times below are for the `synced` step only. Heartbeat measures main-queue round trip. The run-loop observer measures elapsed time from wake to sleep, which can include time off CPU.

| Run | Longest heartbeat | Run-loop passes over 50 ms |
| --- | ---: | --- |
| Unsampled | 305 ms | 328 ms, 72 ms |
| Time Profiler 1 | 54 ms | 56 ms, 83 ms |
| Time Profiler 2 | 65 ms | 69 ms, 112 ms |

In the unsampled run the 328 ms pass began at +69.327 s on the stall monitor. It ended about one second before the model cache write. This ordering uses the cached model file's modification time and an approximate wall-clock origin derived from report copy time minus probe duration. The runner polls for the report every 250 ms. The app assigns the new Gradle model after the cache write in `IDEGradleProjectSystem.syncGradleProject`.

For the two traces, the first progress file write anchors the monitor to the trace clock within a few milliseconds. The first long pass in each trace overlaps the cache write. Main-thread stacks include recursive directory enumeration in `GradleBuildFiles.collect` under `GradleProjectModelCache.store`, Gradle tree construction and rendering. The later pass includes AppKit window-region updates and SwiftUI display-list work. Neither trace captured a 300 ms sync pass. The earlier unsampled event remains unattributed. A targeted capture should retain main-thread stacks **before** cache publication and record the cache write and stall boundaries on the same monotonic clock.

Use `--capture-sync-stacks` with the Release `real-project-errors` scenario to sample the main thread on Apple silicon. During `synced`, the first sample is taken after a heartbeat has waited 50 ms, then approximately every 20 ms until the queue answers. The JSON report records up to 512 samples under `stalls.syncStacks`. Each contains the sample time and main-thread frames, innermost first. Match `atMs` against the heartbeat and run-loop intervals. `stalls.cacheMarks` brackets the model cache store on the same monotonic clock. Stack collection leaves the main thread runnable, so individual stacks can be partial. Sample counts describe observations, not exact time spent in a function.
