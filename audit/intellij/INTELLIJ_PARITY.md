# IntelliJ parity

Java, compared with IntelliJ IDEA, on a 184-file multi-module Gradle fixture. Swift is a second column, against AppCode and current Xcode, cited from `docs/SWIFT_PARITY.md` and not re-run here. TypeScript is a third, short column from the sources. The previous editor audit (`audit/REPORT.md`) is referenced by finding number and was not repeated.

**Verdict.** Semantic IDE for Java, **6/10**. A rename of `WidgetProcessor.apply` updated the interface, the default method, all eight implementations and the call site, left `ApplyShadow.apply` alone, and `./gradlew test` of the passing test stayed green. Change Signature then changed the method's return type, access and `throws`, and kept a delegating overload, and that result compiled and the same test stayed green. That is past an LSP-shaped IDE. It is still thinner than IDEA: the stored reference graph refuses a file that does not parse, the inspector is not the compiler, structural search does not take types, and there is no plugin API.

Swift is not this tier. The numbers in `docs/SWIFT_PARITY.md` were not regenerated on this revision. As that document stands, native type-error recall against `swiftc` is 0% on every key, and native completion is 37/54 against a sourcekit-lsp ceiling of 53/54. With SourceKit-LSP trusted, Swift is an LSP-level IDE. TypeScript is a syntactic index of the project's own exports.

What moved since the previous write-up of this file (revision `249be098`, overall 6). Inspections go from 6 to 7: cross-file nullness is now a pass on this fixture, and the two compiler-shaped rules report with 0 false positives on the 168 compiling files. Responsiveness goes from 6 to 7: a release Umbra process put the fixture in the window title. The overall stays 6. The mean of the eleven area scores is 6.3, and the gaps that separate this from IDEA (an error-tolerant program, the compiler's own errors, a plugin API) are still open.

Machine: Apple M5 Max, 64 GB (`hw.memsize` = 68719476736), macOS 27.2.1 (`26B131`). Revision `14ea19a2a7150b95dbc6f5a94a570da819c90195`. JDK: Corretto 27.0.1 via `JAVA_HOME` (`/usr/libexec/java_home` finds nothing on this machine). Gradle 9.9.1.

Logs: full run `audit/intellij/logs/harness-stdout.log` (`AUDIT start 2026-12-03T00:03:20Z`), persist reload `audit/intellij/logs/harness-persist.log` (`2026-12-03T00:04:18Z`), app launch `audit/intellij/logs/umbra-launch-4.log`. The harness drives the libraries. The launch is the only time a window was opened.

Re-run:

```bash
python3 audit/intellij/generate_fixture.py
swift run -c release --package-path audit/intellij/harness AuditIntelliJ audit/intellij
audit/intellij/harness/.build/release/AuditIntelliJ audit/intellij --persist-only
```

The second command truncates `audit/intellij/logs/harness.log`. The full run is `harness-stdout.log`.

## Scores

| Area | Score | Status | Depth |
| --- | --- | --- | --- |
| Code model | 7 | Partial | Semantic, stored per clean file |
| Completion | 7 | Partial | Semantic |
| Inspections and quick fixes | 7 | Partial | Semantic, including one cross-file nullness case |
| Refactoring | 7 | Partial | Semantic where the harness compiled the result |
| Navigation | 7 | Partial | Semantic; structural search is syntactic |
| Debugger | 6 | Partial | Window probe (`debug-session`, Java, Gradle project): breakpoint by line-number click, Debug from the gutter, stop in the editor, frames, variables, execution band, inline values, step, evaluate and Stop all pass, about 830 ms from Debug to the stop (Debug build). A lone `main` now debugs too (`debug-single-file`). Swift, TypeScript, Smart Step Into, Run to Cursor and attach were not driven |
| Run, build, and test | 6 | Partial | Gradle task; the gutter Run menu was clicked by the window probe: a plain folder starts a session in about 85 ms, a Gradle project shows the trust sheet. Build errors in Problems open at the right line and column |
| Version control | 6 | Partial | Hunk staging and Local History measured |
| Formatter | 5 | Partial | Wraps; a broken file is refused |
| Project model and extensibility | 4 | Partial | Gradle modules, IntelliJ keymap, no plugins |
| Responsiveness | 7 | Partial | Window timed; main-thread stalls, typing during a real Gradle sync and cold-cache launch measured by the window probe (Release, one real project) |
| **Overall** | **6** | | |

An IntelliJ power user on Java feels a semantic IDE that is thinner than IDEA: the refactorings that were compiled are real, and the error-tolerant program, the data-flow contracts, the typed structural search, and the plugin surface are not. A Swift user feels AppCode's absence and, with the language server on, something closer to Xcode's SourceKit.

## What the model is

`JavaIndexScheduler` wrote the source roots in 9 ms (183 classes in the shards, 183 project classes). `JavaNameIndex.build` wrote the name shards in 4 ms. A second process with `force: false` skipped every root as up to date in 0 ms and found `refs.idx` on disk. Touching one bulk file and rebuilding the name index took 1 ms. The persist directory is 168 KB (18 `.idx` files, 126,365 bytes). The harness RSS after the run was 67.4 MB.

The scored scenarios call `index.setSources(sources, classpathComplete: false)` (`audit/intellij/harness/Sources/AuditIntelliJ/Engine.swift`). No JDK was on that index. A separate pass turns the JDK on for the two compiler-shaped rules (`INSPECT jdk-index`, 217 ms to load, `classpathComplete true`).

`JavaNameIndex` (`Sources/JavaIntelligence/References/JavaNameIndex.swift` lines 3–8) stores which files mention an identifier. `JavaReferenceGraph` (`Sources/JavaIntelligence/References/JavaReferenceGraph.swift` lines 3–10) stores what those identifiers resolved to, and a search uses the stored answer only when the file's stamp, dirtiness and open-buffer hash say it is the text that was resolved. On this fixture the sync extracted 180 files and left 2 unstorable, in 42 ms. Comparing every declared symbol with and without the graph: 745 symbols, 1,766 usages, **0 mismatches**, 40,451 file lookups answered from the store and 469 resolved on demand, 811 ms stored against 1,927 ms resolved.

A file that does not parse still answers some questions from the live tree. Completion inside `Broken.members` (`widget.` followed by `@@@`) returned `id`. The clean method `stillAnalysed` in the same file was inspected: `null-dereference` on `label.length()` after `label = null`. `JavaInspectionPipeline` (`Sources/JavaIntelligence/Inspections/JavaInspectionPipeline.swift` lines 21–30) keeps import and allowlisted rules when the tree has a syntax error, and does not build the full semantic context. The reference graph drops that file rather than storing a recovered tree (`JavaReferenceGraph.swift` lines 9–10).

## Scenario results

| # | Scenario | Result | Time | What happened |
| --- | --- | --- | --- | --- |
| 1 | Rename `apply` across the override family | Pass | 3679 ms, including Gradle | Interface, default method, eight implementations, and `ApplyClient` became `transform`. `ApplyShadow.apply` stayed. `javac` ok. `:app:test` of `labelsStayStable` succeeded. A second rename with text occurrences on added 16 comment and string hits and warned. |
| 2 | Extract the 15-line report | Pass | 3642 ms, including Gradle | `LongReport` gained `private void summarize` and the call `summarize(builder, widget)`. `javac` ok. Gradle succeeded. |
| 3 | Add a parameter at 30 call sites, then move it first | Pass | 3640 ms, including Gradle | `Pipeline.stage` gained `int attempt`. 30 of 30 callers passed `0`. A second change put that parameter first at all 30. `javac` ok. Gradle succeeded. |
| 4 | Implementations and callers | Pass | not timed separately | Go to implementation listed the eight processors. Call hierarchy listed `ApplyClient.run` and `WidgetProcessor.applyTwice`. Usages were 11 (`call=3,implementation=8`). Type hierarchy also listed `Incomplete`. |
| 5 | Five quick fixes | Pass | batch inspect 3 ms | Import, remove unused local, optimize imports, add `return 0`, and implement `apply` each rewrote the buffer from the inspector's own finding. The last two ran on the JDK-backed index. `Incomplete` gained `@Override` and `import com.umbra.audit.api.Widget`. |
| 6 | Conditional breakpoint and evaluate | Pass | 515 ms | Stopped on `PauseHere.java:5` with `value == 21` and evaluated `value * 2` to 42. Field, method, and exception breakpoints, Smart Step Into, and attach also passed (`debug-surfaces`, 1005 ms). |
| 7 | Failing test, fix, rerun | Partial | 5964 ms | `countsWidgets` failed (`first 1`), then passed after `count()` returned 2 (`after-fix 0`), via `:app:test --rerun --tests …`. The gutter click was not driven. |
| 8 | Stage two of five hunks | Pass | 147 ms | The index diff had `ALPHA` and `GAMMA` and not `BETA`. The unstaged diff still had `BETA`. |
| 9 | Restore a revision from ten minutes ago | Pass | 1 ms | Two revisions. The older text came back as `ten minutes ago`. |
| 10 | Cold open until completion and navigation work | Partial | 43 ms in the harness; 0.956 s to the fixture's window title | Harness: members included `id`, definition of `processor.apply` landed on `WidgetProcessor.java`. The release app showed `Untitled · fixture-project` at 0.956 s (see Responsiveness). The window probe later drove completion and go to definition in the window (go to definition 32 to 46 ms inside an identifier; first popup draw 20 to 29 ms, Release best case). |

Also run, and not in the ten. Rename of parameter `item` on `stage` became `token` and left `note` and `announce` alone (977 ms, `javac` ok). Rename of type `Movable` to `Relocated` renamed the file and the import (986 ms, `javac` ok). Renaming `ApplyShadow.apply` to `other`, after a same-signature `other(int)` was added to that class, warned `ApplyShadow already declares other(int)`. Renaming the type `Overloads` to `ApplyShadow` was blocked: `ApplyShadow.java already exists in this folder` (104 ms). Safe delete removed the unused helper and refused the used one (`2 usages in MovableUser.java, WidgetCounterTest.java`, 105 ms). Inline replaced the local with `(2 + 3)` and the call with `((n) * 2)` (`javac` ok). Move class landed only at `app/src/main/java/com/umbra/audit/app/Movable.java` and updated the import (`javac` ok, 994 ms). Extract interface created `Counting`, added `implements`, and retyped three declarations (`javac` ok, Gradle succeeded).

Change Signature's header, on `Pipeline.note` and `Pipeline.announce` (`change-signature-header`, 3647 ms). `note` became `public Object note(…) throws RuntimeException`. `announce` was renamed to `announceNow` with the same `throws`, and the old `announce` stayed as a delegate that `return announceNow(item)`. `use` still calls `note(item)` and `announce(item)`. `javac` ok. Gradle succeeded.

Structural search is recorded as `FAIL` in the log and the operation succeeded. The harness requires exactly one `$s$.trim()` match. The fixture has two, both real: `Pipeline.java` and `FlowFacts.java`. The replacement to `strip()` left `javac` and the Gradle test green. `$p$.apply($w$)` found 1 call. A `for (int …)` pattern found 0; the fixture contains no `for (int`. 184 files, 2–3 ms a query.

## Capability scorecard

Gap severity is how an IntelliJ power user feels the difference. "Model" means the gap needs a stored, error-tolerant, project-wide program. "UI" means the library behavior exists and this run did not drive the window. "Product" means the library itself does not do it.

### 1. Code model and indexing

| Item | Status | Depth | Severity | Evidence |
| --- | --- | --- | --- | --- |
| Persistent name index and class stubs | Present | Semantic | — | Cold 9 ms + 4 ms. Reload 0 ms, `refs.idx` on disk. `JavaNameIndex.swift` lines 3–8. |
| Stored reference graph | Partial | Semantic | High, Model | 180 files extracted, 2 unstorable, 0 mismatches against resolving on demand (`harness-stdout.log` `XREF`). A file that does not parse is not stored (`JavaReferenceGraph.swift` lines 9–10). Override families are still built from the index. A lambda that implements a method is not a reference (`Sources/JavaIntelligence/CLAUDE.md`, "Stored reference graph"). |
| Incremental update | Present | Semantic | — | `INDEX incremental-names 1ms` after appending a comment to `Bulk001.java`. |
| Editor stays usable while indexing | Measured | — | Medium, UI | `RESPONSIVENESS index-gap max 7ms` is a 5 ms sleep on a cooperative pool, 2 samples, because the index finished immediately. Typing 1,100 characters across a real Gradle sync and jar index (balatro4j, Release probe) gave `insertText` p50 0.85 ms, max 4.7 ms and no main-thread stall of 50 ms or more once the first file was open. |
| Works while the file is broken | Partial | Semantic | High, Model | Completion and one clean method's nullness survived `Broken.java`. The stored graph does not. Typed rules still need a clean tree (`JavaInspectionPipeline.swift` lines 21–30). |

IntelliJ keeps a project-wide PSI and answers inspections on a red file, including facts that cross methods. This run keeps declarations, a name posting list, and a per-file resolution of the files that parse.

### 2. Code completion

| Item | Status | Depth | Severity | Evidence |
| --- | --- | --- | --- | --- |
| Member completion | Present | Semantic | — | `id,tag,label,owner,region,weight,channel,revision`. Cold 0 ms, warm median 0 ms, p95 0 ms. The unit is whole milliseconds, so this is under 1 ms. |
| Expected-type ranking | Present | Semantic | — | At the expected-type site the in-scope `Widget` parameter `widget` was rank 0 (`COMPLETION expected top widget`). |
| Auto-import | Present | Semantic | — | `Box` rank 0, one additional edit, from another module. |
| Second-level chains on this fixture | Partial | Semantic | Medium | `widget.` at invocation 2 returned the same 8 members. `JavaCompletionProviderTests.testSecondInvocationAddsChainsWhenAnExpectedTypeLocalAlreadyFits` shows a chain held back on invocation 1. That test was not re-run here. The harness's own chain site found no chain (`COMPLETION chain invocation2 chains` empty). |
| Postfix and live templates | Present | Syntactic | Low | Postfix top `if`. Live templates `sout`, `soutm`, `soutv`. |
| Popup under 100 ms | Measured | — | Low, UI | The provider is under 1 ms. Release probe best case: 20 to 29 ms from the keystroke to the panel's first draw (the window server's own frame is not measured). |

### 3. Inspections and quick fixes

Batch inspect of the problems tree plus `DeadBranch.java`: 3 ms, 11 files with findings. Severity override of `unused-local-variable` to error succeeded. With the JDK on the index, `MissingReturn.java` reports `missing-return-statement` and `Incomplete.java` reports `unimplemented-abstract-method`. The same two rules over the 168 compiling files of `:api`, `:core` and `:app`: 0 findings.

| Check | Status | What the batch reported |
| --- | --- | --- |
| Unused local | Present | `UnusedLocal.java`, `DeadBranch.java`: `unused-local-variable`. The quick fix removed it. |
| Unused import | Present | `UnusedImport.java`: `unused-import`. The quick fix removed it. |
| Always-true / constant condition | Present | `AlwaysTrue.java`: `condition-always-constant`. `DeadBranch.java`: `condition-always-constant` and `constant-condition`. |
| Redundant cast | Present | `RedundantCast.java`: `redundant-type-cast` (weak warning). |
| Null / force-style dereference | Partial | `FlowFacts.java`: one `null-dereference` (the field write), one `nullable-dereference` (the same-file return), one `redundant-null-check` (the check after `refresh()`). `CrossFileNull.java`: exactly one `nullable-dereference`, on `NullableLibrary.maybe(n).length()`, and not on the guarded call (`INSPECT cross-file PASS`). Still absent, by the inspection notes in `Sources/JavaIntelligence/Inspections/CLAUDE.md`: package-level `@NullMarked` / `@NonNullApi`, `@Contract`, and a public method proved nullable because nothing in the project overrides it. |
| Unreachable code | Partial | `DeadBranch.java` is the constant-folded dead branch. The finding ids do not include `unreachable-code`. |
| Shadowing | Partial | `FieldShadow.java` is absent from the batch log. Its only clash is the setter parameter `name`. `parameter-hides-field` skips constructors and setters (`JavaInspectionRule.swift` line 491). |
| Suppression | Present | `Suppressed.java` is not in the batch as `unused-local-variable`. It reports `local-can-be-final` only. |
| Missing return, unimplemented method | Present | `MissingReturn.java` reports `missing-return-statement` in the batch, before the JDK pass. `Incomplete.java` reports `unimplemented-abstract-method` only once the JDK is indexed, which is when the hierarchy is closed. |
| Whole-project run, severity, suppression | Present | `JavaBatchInspector` grouped by severity. One severity override was applied. Profiles and `//noinspection` are in `Sources/JavaIntelligence/Inspections/CLAUDE.md`. This run did not open Settings. |

IntelliJ's on-the-fly analysis is the compiler plus a large inspection profile, and Alt+Enter fixes the compiler's own errors. Two of those errors are now native rules and their fixes no longer wait for a `javac` code. Every other compiler error still does. The warm `JavacTask` server exists (`Sources/JavaIntelligence/CLAUDE.md`, "Warm javac analysis server") and was not the source of these findings.

### 4. Refactoring

| Operation | Status | Depth | Result |
| --- | --- | --- | --- |
| Rename method, type, parameter | Present | Semantic | Scenario 1, the parameter run, and the type run. Strings and comments are opt-in and previewed (`JavaRenameTextOccurrences.swift`). |
| Rename conflict | Present | Semantic | `rename-conflict PASS`. Same-signature method: warning. Type whose file already exists: blocking error. |
| Extract method, variable | Present | Semantic | Both `javac` ok. Extract method also kept the Gradle test green. |
| Inline variable and method | Present | Semantic | `javac` ok. The window's inline preview was not opened. |
| Change signature | Present | Semantic | Insert and reorder at 30 sites, `javac` ok. Header: return type `Object`, `public`, `throws RuntimeException`, and a delegate, `javac` ok, Gradle succeeded (`change-signature-header`). A lambda that implements a changed method is still not edited (`Sources/JavaIntelligence/CLAUDE.md`, "Change Method Signature"). |
| Extract interface | Present | Semantic | `Counting` created, `implements` added, three declarations retyped. Gradle stayed green. |
| Move class | Partial | Semantic | The file moved to the `app` source root and the import updated. The harness passes `targetRoot` itself. It does not load a Gradle model, so the visibility warnings were not exercised. |
| Safe delete | Present | Semantic | Unused helper removed. Used helper blocked with the two files that reference it. |
| Preview before apply | Partial | — | The plan is a value the harness applies immediately. Umbra has prompts (`IDEJavaSignaturePrompt`, `IDEMoveClassPrompt`). They were not driven. |
| One undo for the whole operation | Partial | — | `IDERefactoringTransaction` (`Umbra/Sources/Umbra/Workspace/IDERefactoringTransaction.swift` lines 5–12) records open and closed files, renames, creations and deletions, and undoes them as one record. `IDERefactoringTransactionTests` covers that. The menu and the conflict alert were not clicked, and the harness does not drive them. |

### 5. Navigation

| Item | Status | Depth | Evidence |
| --- | --- | --- | --- |
| CamelHumps | Present | Text on names | `WiCo` matches `WidgetController` at tier 2 and does not match `ApplyShadow` (`NAV camel`). |
| Go to declaration, type, super | Present | Semantic | Definition `WidgetProcessor.java`. Type definition `Widget.java`. Super `WidgetProcessor.java`. |
| Implementations | Present | Semantic | Eight processors. |
| Find usages grouped | Partial | Semantic | Counts are `call=3,implementation=8` with a `kindLabel`. The list is flat. A type's derived classes are what the type hierarchy shows, not Find Usages of the type. |
| Call and type hierarchy, structure | Present | Semantic | Callers `ApplyClient.run` and `applyTwice`. Subtypes include `Incomplete`. Structure `WidgetController:handle(Widget)`. |
| Back and forward | Measured | — | `navigateBack` / `navigateForward` driven by the window probe. |
| Search Everywhere, recent files, recent locations | Unverified | — | No scriptable entry point; palette hooks are on the backlog and need a go-ahead. |
| Structural search and replace | Partial | Syntactic | Tree match, not types. Replacement compiled. No type constraint. The harness count check failed because two real `trim()` calls exist. |

### 6. Debugger

| Item | Status | Depth | Evidence |
| --- | --- | --- | --- |
| Conditional line breakpoint and evaluate | Present | JDI | Scenario 6, 515 ms, result 42. |
| Field, method, exception breakpoints | Present | JDI | `debug-surfaces`: field, method, exception ok. |
| Smart Step Into | Present | JDI | `smartStepInto ok`. |
| Attach | Present | JDI | `attach ok` against a JDWP JVM. |
| Inline values, watches, the tool window | Measured | — | `inlineValueHints` is called from `IDEWorkspace+Debugger.swift` (the static search in the log lists line 823). The window probe stopped inside the editor: execution line band and inline values shown (`debug-session`). |
| Swift / LLDB | Unverified | — | `DAPDebugSession` and `lldb-dap` are described in `Umbra/Sources/Umbra/Debug/CLAUDE.md`. Not run. |

The Java debugger is a JDI adapter (`Umbra/Sources/Umbra/Tools/JavaDebugAdapter/build/java-debug-adapter.jar`), not a thin view over the whole of LLDB. Evaluation of `value * 2` went through that adapter.

### 7. Run, build, and test

| Item | Status | Evidence |
| --- | --- | --- |
| Gradle test, rerun one test | Present | Scenario 7. `GradleTestRetryPlan.granular` logged `:app:test --rerun --tests com.umbra.audit.app.WidgetCounterTest.countsWidgets`. |
| Gutter run | Measured | A real mouse-down on the line-marker column (`gutter-run`, `gutter-run-plain`): the menu is right, a plain folder runs and prints its output. |
| Rerun Failed in the panel | Present in source, not driven | `IDETestResultsPanel.swift` (the static search lists the "Rerun Failed Tests" button at line 301). |
| Run configurations | Present in source, not driven | `JavaRunConfiguration` / `JavaRunConfigurationStore`, described in `Sources/JavaIntelligence/CLAUDE.md`. |
| Clickable build errors | Measured | In Problems: a row opens the file at the right line and column (`build-errors`). Gradle's indented javac output made rows unopenable; fixed in `JavacOutputParser`. A click on a path in the Gradle console is driven (`build-errors`, `IDEConsoleLocations`). The Run console's stack-frame links were not. |

### 8. Version control

| Item | Status | Evidence |
| --- | --- | --- |
| Partial commit of hunks | Present | Scenario 8, 147 ms. |
| Local History | Present | Scenario 9, 1 ms. Store described in `Umbra/Sources/Umbra/LocalHistory/CLAUDE.md`. |
| Gutter change popover | Present in source, not driven | Not clicked. |
| Blame, three-way merge, interactive rebase | Present in source, not re-run | The static search hits `conflictStages` and `interactiveRebase`. The November git audit is `docs/audit/git/06_FEATURE_GAPS.md` and was not repeated. |
| Shelve, as distinct from stash | Missing | Not found. Local History is what scenario 9 used. |

### 9. Formatter

| Item | Status | Evidence |
| --- | --- | --- |
| Reformat and wrap | Present | `format-wrap`: 170 files, 0 refused, 0 unstable, 12 files wrapped, 27 extra lines, 8 lines still over 60 characters, 105 ms of formatting, then `javac` ok and Gradle green. Right margin 60. |
| Broken file | Missing | `FORMAT broken nil true`. A file that does not parse is refused. |
| Optimize imports, format on save | Present in source | `reformatOnSave` is in `IDEPreferencesSavingPane.swift` (the static search). Not driven on the fixture. |
| EditorConfig | Partial | F-05: the editor applies the standard keys, `charset` is a save-time rule, and `max_line_length` is ignored by the editor engine. This run did not format a file whose `indent_size` differs from the global tab width. Java reformat reads EditorConfig `indent_style` / `indent_size` (`Sources/JavaIntelligence/CLAUDE.md`, "Reformat: wrapping and style"). That path was not driven on the fixture. |
| Per-construct style, rearrange, join lines | Missing | `JavaWrapOptions` exists. There is no rearrange, and the default `JavaFormatter.format` call on a long line kept 2 lines (`FORMAT long-line newlines 2`) because wrapping is off unless asked. |

### 10. Project model, settings, extensibility

| Item | Status | Evidence |
| --- | --- | --- |
| Multi-module Gradle | Present | `:api`, `:core`, `:app`. Move class crossed source roots. |
| Excluded folders | Partial | `problems/` and `probes/` are out of `settings.gradle` and still indexed (the cross-file nullness files live there and were inspected). There is no user-facing scope editor in this run. |
| IntelliJ keymap preset | Present | `KeymapPreset.intelliJ` (`IDEPreferences.swift`). The static search hits `KeymapPreset`. |
| Settings import/export | Missing | The static search for `plugin API`, `PluginAPI`, `exportSettings`, `importSettings` over `*.swift` outside `audit/intellij` exited 1 (no hits). |
| Plugin API | Missing | Same search. |

### 11. Responsiveness

| Measurement | Value | Scope |
| --- | --- | --- |
| Cold source index | 9 ms | 183 classes, no JDK |
| Cold name index | 4 ms | same |
| Persist reload | 0 ms | six roots skipped |
| Completion provider | under 1 ms warm p95 | member completion |
| Harness RSS | 67.4 MB | harness process, not Umbra |
| Index-loop gap | max 7 ms | not a UI freeze measurement |
| First on-screen window | 0.296 s | release `Umbra/.build/release/Umbra`, title `Umbra`, RSS 126 MB. File cache was warm: this binary had been launched in the same session. |
| Window titled with the fixture | 0.956 s | `Untitled · fixture-project`, RSS 216 MB (`umbra-launch-4.log`). Two seconds later, RSS 254 MB. A second on-screen window, 410×336, had no title; it was not identified. |
| Project index on disk | written before the process was killed at 3.1 s | `sources.idx`, `roles.idx` and `refs.idx` under the throwaway `HOME`, hashed to the fixture path. A JDK `ct.sym` shard (3.3 MB) was written in the same launch. |
| Typing | see F-02 | `audit/REPORT.md`: a 1 MB line types at p50 36.8 ms on revision `0c1d19f2`. Ordinary files in that audit were p95 5.6–7.4 ms. Not re-measured. |
| UI freeze over 200 ms | Measured | The window probe's monitors found one real source: opening a Gradle project shows the trust sheet, whose animation holds the main queue 300 to 580 ms (not app work; absent without Gradle files). The first Java file opens in about 300 ms. A cold-cache launch (`sudo purge`) resolved a class 675 ms after the folder opened; the app binary and project were warm. |

The launch used a throwaway `HOME`, `CFFIXED_USER_HOME` and `GRADLE_USER_HOME`, plus `--session-dir` and `--open-folder` of the fixture. An earlier sample that asked System Events for the window title reported `Balatro4j`, which is a different project the user had open in `/Applications/Umbra.app` (pid 91937, left running). `CGWindowList` filtered by the launched pid is the measurement above. Completion and navigation were not invoked in the window, so scenario 10 stays Partial.

## Swift (AppCode and Xcode) and TypeScript (WebStorm)

No second fixture. These rows were not produced by this harness.

| | Java (this run) | Swift | TypeScript |
| --- | --- | --- | --- |
| Reference | IntelliJ IDEA | AppCode, and current Xcode | WebStorm |
| Model | Name index, stubs, stored references for files that parse | Cited, not re-run. Tree-sitter plus swift-syntax for paused work. `SwiftResolver` does not infer through generics. The SDK is a hand-written table (`Umbra/Sources/Umbra/Swift/CLAUDE.md`). | `TypeScriptIndex` of the project's exports. `node_modules` is not resolved (`TypeScriptIndex.swift` lines 4–6). |
| Diagnostics | Inspections plus two native compiler-shaped rules. The warm `javac` server was not the source of the findings. | Cited, not re-run. Native `SwiftDiagnosticProvider` is syntax warnings only, so type-error recall is 0% in `docs/SWIFT_PARITY.md`. | Syntactic. Not measured here. |
| Completion | Members, expected type, auto-import, under 1 ms in the provider. | Cited, not re-run. 37/54 native, 53/54 through sourcekit-lsp (`docs/SWIFT_PARITY.md`). | A member access that cannot be resolved returns nothing (`TypeScriptCompletionProvider.swift` lines 5–7). |
| Refactoring | The Java scenarios above. | Not run on a fixture here. | Not scored. |
| Debugger | JDI scenario passed. | LLDB DAP, not run. | js-debug, not run (`Umbra/Sources/Umbra/Debug/CLAUDE.md`). |

AppCode's users would miss semantic rename across a protocol, type-aware completion of SDK members, and the compiler's errors while typing, unless SourceKit-LSP is on. With it on, the ceiling measured in `docs/SWIFT_PARITY.md` is the language server. Those numbers were not regenerated on `14ea19a2`.

## Gaps, by impact

1. **The stored program drops a file that does not parse. High. Model.** IntelliJ answers Find Usages, completion and inspections from a PSI that survives a half-typed method. Umbra stores resolved references for files that parse (`JavaReferenceGraph.swift` lines 3–10) and this fixture matched on-demand resolution with 0 mismatches. A syntax error drops the file's entry. **Phase 1 (2026-12-03):** a red file whose braces balance is now stored for its sound members (damaged members and the names they may declare are resolved on demand), checked by a 60-round random-damage campaign with 0 mismatches against search without the graph; a file with unbalanced braces, or a damaged package/import, is still unstored. Completion and one clean method's nullness still work from the live tree (`Broken.java`). Prerequisite: an error-tolerant extract that does not trust tree-sitter's recovery to re-shape declarations away from the error. The current code refuses to store that, on purpose. This blocks any feature that has to be right on a red file without re-parsing it, and it is why "works while the file is broken" stays Partial.

2. **Nullness crosses one file boundary and stops at the cases the index cannot close. High, narrowed. Model.** On this fixture, `NullableLibrary.maybe` (a static method of a final class whose body returns null on one path) is a `nullable-dereference` at the call in another file, and the guarded call is not (`INSPECT cross-file PASS`). `refresh()` writing `cached = "x"` is visible to the caller in the same file (one `null-dereference`, one `redundant-null-check`). **Phase 3 (2026-12-03):** `@NullMarked`, `@NonNullApi`, `@ParametersAreNonnullByDefault` and `@MethodsReturnNonnullByDefault` now default unannotated parameters and results to `@NonNull`, from a class's own annotation, from `package-info.java` and from a dependency's `package-info.class` / class annotations (tests `JavaNullDefaultsTests`; not yet driven on the fixture or swept on Spring). Still open, from `Sources/JavaIntelligence/Inspections/CLAUDE.md`: `@Contract`, a public or protected method judged from its body, field-write summaries across files, and a helper predicate inferred from its body. Prerequisite: the same summaries, extended. The stored graph is not what answers these; the stub header's nullness sets are.

3. **The inspector is not the compiler. High, partly closed. Product.** Missing return and an unimplemented interface method are native findings, with 0 false positives on the 168 compiling files and on the JDK-backed pass. Every other compiler error is still `javac`'s. IntelliJ's Alt+Enter runs on the compiler's own errors as you type. The warm `JavacTask` server already exists and was not the source of this run's findings. Prerequisite: feed that server's codes into the open buffer. It does not wait for gap 1. **Phase 2 (2026-12-03):** the compiler's errors already reached the buffer; fixes now exist for the common keys (Create method, Create local variable, Cast, Initialize variable, Make static, Remove final, Insert `;`) and were taken from the real Alt+Enter panel in the window (Debug build). A second batch (Remove @Override, Remove unreachable statement, Replace with assignment, Change type, Add method body, Remove catch clause) was driven the same way on Release. A third batch (wrong argument count at the call site, private access, abstract instantiation, public class in the wrong file) was driven too. Still without a fix: a wrong argument type, errors whose declaration is in another file (an edit there is outside a code action's single document), `cant.resolve` of a field or class.

4. **A multi-file refactor's one undo was not clicked. High. UI.** The record exists (`IDERefactoringTransaction.swift` lines 5–12) and `IDERefactoringTransactionTests` covers open and closed files. The window probe now renames, calls `IDEWorkspace.undoRefactoring` and reads the files back: exact text restored, and it found and fixed a background tab left renamed. The menu item, ⌘Z and the conflict alert are still not clicked. Prerequisite: none of the model.

5. **Structural search matches shape, not types. Medium. Model for the type half.** `$p$.apply($w$)` found the qualified call and the replacement compiled. IntelliJ can require `$w$` to be a `Widget`. Prerequisite for type filters: the resolver, per match. The stored graph would make that cheap. It is not required to start.

6. **No plugin API and no settings import. Medium. Product.** The search for `PluginAPI`, `exportSettings` and `importSettings` exited 1. An IntelliJ keymap preset exists. IntelliJ's power users live in plugins and a shared settings repository. Prerequisite: none of the Java model.

7. **The gutter test control was not the thing that ran the test. Medium. UI.** Scenario 7 reran one Gradle test from the task. The panel has Rerun Failed (`IDETestResultsPanel.swift`). The icon in the gutter was not clicked. Prerequisite: a window probe.

8. **The formatter refuses a broken file and does not rearrange. Medium. Product.** Wrapping at margin 60 was stable and compiled. Eight lines stayed over 60 characters. `void run( {` formats to nil. IntelliJ formats the regions it can still parse. Prerequisite: an error-tolerant format range, independent of the reference graph.

9. **Shelve was not shown. Low. Product.** Hunk staging worked (scenario 8). Shelve, as distinct from stash and from Local History, was not found. Local History covered scenario 9.

Closed since the previous write-up, and not listed above as open: a same-signature rename now warns; Change Signature's return type, access, `throws` and delegate compiled on this fixture; cross-file nullness of a final class's static method is a finding here; the two compiler-shaped rules are what the quick fixes consume.

## Where this already wins

Measured here, Release, 184 Java files. IntelliJ was not timed on this machine, so these are absolute figures, not a side-by-side. The app number is a warm file cache: the binary had been launched earlier in the same session.

- Cold source index 9 ms, name index 4 ms, 183 classes. Reload 0 ms. On-disk indexes 126 KB. Harness RSS 67.4 MB.
- The release app showed a window titled `Untitled · fixture-project` at 0.956 s, RSS 216 MB, and 254 MB two seconds later. The project name index was on disk before the process was killed at 3.1 s.
- Completion provider: cold 0 ms, warm median 0 ms, p95 0 ms. Auto-import of `Box` was rank 0 with one edit.
- Semantic rename of an override family, then a green Gradle test, in 3.7 s, most of it the test run. Change signature at 30 sites, then the same test, in 3.6 s. The header change, then the same test, in 3.6 s.
- Stored reference graph: 0 mismatches against resolving on demand, 811 ms against 1,927 ms for the same 745 symbols.
- Conditional breakpoint and evaluate, 515 ms. Field, method, exception, Smart Step Into, and attach in one further 1005 ms.
- Local History restore, 1 ms.

From `audit/REPORT.md` section C, on revision `0c1d19f2`, not from this run: ordinary-file typing p95 is 5.6 ms (10 MB), 7.4 ms (100k lines), 5.2 ms (emoji). F-02 stands and was not re-measured: a 1 MB line types at p50 36.8 ms.

## Roadmap

**Foundation.** Make the stored graph usable on a file that does not parse, without trusting a recovered tree to move declarations (gap 1). Extend the nullness summaries to package-level defaults, `@Contract`, and a public method the project can prove is un-overridden (gap 2). Gap 1 is the prerequisite for Find Usages and rename staying right in a red file. Gap 2 does not wait for it: the stub header already carries the nullness the cross-file pass used. Wiring the existing `javac` server to the open buffer (gap 3) is the shorter path to Alt+Enter on the compiler's own errors, and it does not wait for either. Roughly a quarter of the remaining Java-intelligence work is gap 1. Gap 3 is weeks.

**High leverage.** Depends on the foundation where noted. Type filters on structural search (gap 5) need a type per match; the resolver can do that one file at a time. Driving the existing refactoring transaction (gap 4) and the gutter test click (gap 7) is window work and does not need a new model. `unreachable-code` on a constant-folded branch, and `parameter-hides-field` on a setter, are rule changes and are smaller than the foundation.

**Polish.** Formatter ranges on a broken file, rearrange, settings import, a plugin API, shelve (gaps 6, 8, 9). The plugin API does not depend on the Java model and is the largest of these. Swift's native type checker is a separate program of work. Until it exists, SourceKit-LSP is the Swift ceiling cited in `docs/SWIFT_PARITY.md`, and that document was not re-measured here.

## Unverified

The window probe (`audit/intellij/probe/`, `PLAN_6_TO_9.md` Phase 0) measured the rows that were listed here before. What stays unverified, and why:

- Popup paint on screen. The probe stops at the controller's own first draw (20 to 29 ms, Release best case); the window server's frame is not measured.
- Search Everywhere, recent files and recent locations. No scriptable entry point; the palette hooks are on the backlog and need a go-ahead.
- Back and forward are driven (`navigateBack` / `navigateForward`); the rest of Navigate is not.
- Debug tool window: Console, Memory and Overhead panes, Smart Step Into, Run to Cursor, watches and Set Value, debugging a test, attaching to a running JVM.
- Swift LLDB DAP and TypeScript js-debug. Java's JDI result does not transfer. The Swift parity numbers were not regenerated.
- A click on a stack-frame link in the Run console (the Gradle console's path links are driven).
- The refactoring undo from the menu and ⌘Z, and its conflict alert. The probe calls `IDEWorkspace.undoRefactoring`; two bugs it found are fixed (a background tab was left renamed; go to definition with the caret right after a name did nothing).
- Typing latency on this revision (F-02 is `audit/REPORT.md` on `0c1d19f2`).
- Move-class visibility warnings. The harness has no Gradle project model, so `sees` was not exercised.
- Java format-on-save against an `.editorconfig` `indent_size` on this fixture. F-05 stands for the editor engine.
- Shelve, as distinct from stash. See scenario 9 for Local History.
- IntelliJ itself on this machine. The "wins" section is absolute measurements only.
- A fully cold launch. The one run (after `sudo purge`) copied the binary and project afterwards, so those were warm.
- A second real project. The real-project figures are one Gradle project (balatro4j), Release probe, best case for the machine.

## Fixture

`audit/intellij/generate_fixture.py` writes `audit/intellij/fixture-project/`. This run: 184 Java files, 189 files total (`MANIFEST.txt`). `:api`, `:core` and `:app` are the green build (168 Java files, main and test). `:problems` and `probes/` are indexed and left out of `settings.gradle`. `NullableLibrary.maybe` and `CrossFileNull` are the cross-file nullness pair. `Pipeline.note` and `Pipeline.announce` are the Change Signature header. `WidgetCounterTest.countsWidgets` fails on purpose. `labelsStayStable` is the test the refactorings must keep passing.
