# IntelliJ parity

Java, compared with IntelliJ IDEA, on a 182-file multi-module Gradle fixture. This is the score for the Java engine. Swift is a second column, against AppCode and current Xcode, cited from `docs/SWIFT_PARITY.md` and `Umbra/Sources/Umbra/Swift/CLAUDE.md`. TypeScript is a third, short column. The previous editor audit (`audit/REPORT.md`, findings F-02 through F-06) is not repeated.

**Verdict.** Semantic IDE for Java, **6/10**. A rename of `WidgetProcessor.apply` updated the interface, the default method, all eight implementations and the call site, left `ApplyShadow.apply` alone, and `./gradlew test` of the passing test stayed green. That is the line between an LSP-shaped IDE and a semantic one. The same run still resolves usages when asked, from persistent name and role indexes, and does not keep a stored reference graph. Missing return and an unimplemented method used to be fixed only from diagnostics the harness invented; both are now native rules and all five quick fixes run from the inspector's own findings (see the update below). The Umbra window was not opened.

**Update, same day (run `2026-12-01T23:01:56Z`, working tree after `249be098`).** Two of the gaps below moved. `missing-return-statement` and `unimplemented-abstract-method` are native rules (`Sources/JavaIntelligence/Inspections/CLAUDE.md`, "Compiler-shaped rules"), so the batch inspector reports both and the two quick fixes run from those findings, with no synthetic `javac` diagnostic. With the JDK on the index the harness found both files' errors and **0 false positives over the 168 compiling fixture files**. Without a JDK on the index the unimplemented-method rule is silent by design (its hierarchy is not closed), so that row exists only in the JDK-backed pass (`INSPECT jdk-index` in the log). The unchanged scores, timings and scenario rows below are from the earlier run at `249be098`. Gap 3 is therefore partly closed, not closed: the rules cover two javac errors, not the compiler.

Swift is not this tier. Native type-error recall against `swiftc` is 0% on every key in `docs/SWIFT_PARITY.md`, and native completion is 37/54 against a sourcekit-lsp ceiling of 53/54. With SourceKit-LSP trusted, Swift is an LSP-level IDE. TypeScript is a syntactic index.

Machine: Apple M5 Max, 64 GB (`hw.memsize` = 68719476736), macOS 27.2.1 (`26B131`). Revision `249be098e4f2824d3074fa7c775ecbb2e63f3050`. Dirty, and not linked by the harness: `Sources/EditorIntelligenceLSP/LanguageServerClient.swift`, `Umbra/Sources/Umbra/Recovery/IDERecoveryHarness.swift`. JDK: Corretto 27.0.1 via `JAVA_HOME` (`/usr/libexec/java_home` finds nothing on this machine). Gradle 9.9.1. The harness falls back to `JAVA_HOME` for that reason (`audit/intellij/harness/Sources/AuditIntelliJ/Runner.swift`, `javaHomePath`).

Log: `audit/intellij/logs/harness.log`. Full run `2026-12-01T22:27:21Z`, persist reload `2026-12-01T22:29:39Z`. The harness drives the libraries. It does not open a window.

Re-run:

The compiler-shaped rows need the JDK on the index: the harness adds it for the quick-fix and `INSPECT jdk-index` passes only (`loadProject(includeJDK:)`), so the scored scenarios keep their earlier configuration.

```bash
python3 audit/intellij/generate_fixture.py
swift run -c release --package-path audit/intellij/harness AuditIntelliJ audit/intellij
audit/intellij/harness/.build/release/AuditIntelliJ audit/intellij --persist-only
```

The second command truncates `harness.log` (`Log.init` recreates the file). The full run is also in `audit/intellij/logs/harness-stdout.log`.

## Scores

| Area | Score | Status | Depth |
| --- | --- | --- | --- |
| Code model | 7 | Partial | Semantic, resolved on demand |
| Completion | 7 | Partial | Semantic |
| Inspections and quick fixes | 6 | Partial | Semantic inside one file |
| Refactoring | 7 | Partial | Semantic where the harness ran |
| Navigation | 7 | Partial | Semantic; structural search is syntactic |
| Debugger | 6 | Partial | JDI adapter; the window was not opened |
| Run, build, test | 6 | Partial | Gradle task; the gutter was not clicked |
| Version control | 6 | Partial | Hunk staging and Local History measured |
| Formatter | 5 | Partial | Wraps; a broken file is refused |
| Project model and extensibility | 4 | Partial | Gradle modules, IntelliJ keymap, no plugins |
| Responsiveness | 6 | Partial | Engine timed; the window was not |
| **Overall** | **6** | | |

An IntelliJ power user on Java feels a semantic IDE that is thinner than IDEA: the refactorings that were run are real, and the inspections, the data flow, the typed structural search, and the extensibility are not. A Swift user feels AppCode's absence and, with the language server on, something closer to Xcode's SourceKit.

## What the model is

`JavaIndexScheduler` wrote six source roots in 24 ms (181 classes). `JavaNameIndex.build` wrote the name shards in 5 ms. A second process with `force: false` skipped every root as up to date in 0 ms and found `refs.idx` on disk. Touching one bulk file and rebuilding the name index took 1 ms. The persist directory is 164 KB (18 `.idx` files, 123,673 bytes). The harness RSS after the indexed fixture was 32.0 MB.

The harness calls `index.setSources(sources, classpathComplete: false)` (`audit/intellij/harness/Sources/AuditIntelliJ/Engine.swift` line 62). No JDK was on the index classpath. Member completion of `Widget` still worked from the project's own sources.

Usages are resolved when asked. `JavaNameIndex` (`Sources/JavaIntelligence/References/JavaNameIndex.swift` lines 3–8) stores which files mention an identifier. A resolver parses those files. Nothing resolved is stored. Find usages of `WidgetProcessor.apply` returned 11 hits: 3 calls and 8 implementations, and not `ApplyShadow.apply`.

A file that does not parse still answers some questions. Completion inside `Broken.members` (`widget.` followed by `@@@`) returned `id`. The clean method `stillAnalysed` in the same file was inspected: `null-dereference` on `label.length()` after `label = null` (`harness.log` `INSPECT file Broken.java`). `JavaInspectionPipeline` (`Sources/JavaIntelligence/Inspections/JavaInspectionPipeline.swift` lines 21–43) keeps import and allowlisted rules, and runs flow on bodies the error does not touch.

## Scenario results

| # | Scenario | Result | Time | What happened |
| --- | --- | --- | --- | --- |
| 1 | Rename `apply` across the override family | Pass | 4105 ms, including Gradle | Interface, default method, eight implementations, and `ApplyClient` became `transform`. `ApplyShadow.apply` stayed. `javac` ok. `:app:test` of `labelsStayStable` succeeded. A second rename with text occurrences on added 16 comment and string hits and warned. |
| 2 | Extract the 15-line report | Pass | 3418 ms, including Gradle | `LongReport` gained `private void summarize` and the call `summarize(builder, widget)`. `javac` ok. Gradle succeeded. |
| 3 | Add a parameter at 30 call sites, then move it first | Pass | 3498 ms, including Gradle | `Pipeline.stage` gained `int attempt`. 30 of 30 callers passed `0`. A second change put that parameter first at all 30. `javac` ok. Gradle succeeded. |
| 4 | Implementations and callers | Pass | not timed separately | Go to implementation listed the eight processors. Call hierarchy listed `ApplyClient.run` and `WidgetProcessor.applyTwice`. Usages were 11 (`call=3,implementation=8`). Type hierarchy also listed `Incomplete`. |
| 5 | Five quick fixes | Pass | batch inspect 2 ms | Import, remove unused local, and optimize imports rewrote the buffer from inspector diagnostics. *Update:* Add `return 0` and implement `apply` now also come from inspector findings. `MissingReturn.java` reports `missing-return-statement`; `Incomplete.java` reports `unimplemented-abstract-method` when the JDK is on the index. The implement fix writes every missing method and imports `Widget`. Before the update the harness had to supply the `javac` diagnostics for these two. |
| 6 | Conditional breakpoint and evaluate | Pass | 536 ms | Stopped on `PauseHere.java:5` with `value == 21` and evaluated `value * 2` to 42. Field, method, and exception breakpoints, Smart Step Into, and attach also passed (`debug-surfaces`, 947 ms). |
| 7 | Failing test, fix, rerun | Partial | 5715 ms | `countsWidgets` failed, then passed after `count()` returned 2, via `:app:test --rerun --tests …`. The gutter click was not driven. |
| 8 | Stage two of five hunks | Pass | 136 ms | The index diff had `ALPHA` and `GAMMA` and not `BETA`. The unstaged diff still had `BETA`. |
| 9 | Restore a revision from ten minutes ago | Pass | 1 ms | Two revisions. The older text came back as `ten minutes ago`. |
| 10 | Cold index, then completion and go to definition | Partial | 62 ms in the harness | Members included `id`. Definition of `processor.apply` landed on `WidgetProcessor.java`. No `Umbra` window was launched, so time-to-editable-app is Unverified. |

Also run, and not in the ten: rename of parameter `item` updated only `Pipeline` (896 ms, `javac` ok). Rename of type `Movable` to `Relocated` renamed the file and the import (902 ms, `javac` ok). Safe delete removed the unused helper and refused the used one ("2 usages in MovableUser.java, WidgetCounterTest.java", 75 ms). Inline replaced the local with `(2 + 3)` and the call with `((n) * 2)` (`javac` ok). Move class landed only at `app/src/main/java/com/umbra/audit/app/Movable.java` and updated the import (`javac` ok, 909 ms). Extract interface created `Counting`, added `implements`, and retyped three declarations (`javac` ok, Gradle succeeded).

Renaming `ApplyShadow.apply` to `Overloads` produced no blocking error and no warning (`rename-conflict`, 74 ms). Nothing else declares a method of that name, so this was not a collision.

Structural search is recorded as `FAIL` in the log and the operation succeeded. The harness requires exactly one `$s$.trim()` match. The fixture has two, both real: `Pipeline.java` and `FlowFacts.java`. The replacement to `strip()` left `javac` and the Gradle test green. `$p$.apply($w$)` found 1 call. A `for (int …)` pattern found 0; the fixture contains no `for (int`. 182 files, a few milliseconds each query.

## Capability scorecard

Gap severity is how an IntelliJ power user feels the difference. "Model" means the gap needs a stored, error-tolerant, project-wide program. "UI" means the library behavior exists and this run did not open the window. "Product" means the library itself does not do it.

### 1. Code model and indexing

| Item | Status | Depth | Severity | Evidence |
| --- | --- | --- | --- | --- |
| Persistent name index and class stubs | Present | Semantic | — | Cold 24 ms + 5 ms. Reload 0 ms, `refs.idx` on disk. `JavaNameIndex.swift` lines 3–8. |
| Stored reference graph | Partial (update) | Semantic | High, Model | *Update:* resolved references are now stored per file (`xrefs.idx`, `JavaReferenceGraph`) and read by every usage search when the file's stored answer is trusted. Audit fixture: 736 symbols, 1,748 usages, **0 mismatches** against resolving on demand, 2.5× faster (753 ms against 1,906 ms). **Not built:** a file with a syntax error is not stored (answered on demand), override families are still built from the index, a lambda that implements a method is not a reference. |
| Incremental update | Present | Semantic | — | `INDEX incremental-names 1ms` after appending a comment to `Bulk001.java`. |
| Editor stays usable while indexing | Unverified | — | Medium, UI | `RESPONSIVENESS index-gap max 6ms` is a 5 ms sleep on a cooperative pool, 2 samples, because the index finished immediately. No AppKit run loop. |
| Works while the file is broken | Partial | Semantic | High, Model | Completion and one clean method's nullness survived `Broken.java`. Typed rules still need a clean tree (`JavaInspectionPipeline.swift` lines 21–25). |

IntelliJ keeps a project-wide PSI and answers inspections on a red file, including facts that cross methods. This run keeps declarations and a name posting list, and interprets each method body on its own.

### 2. Code completion

| Item | Status | Depth | Severity | Evidence |
| --- | --- | --- | --- | --- |
| Member completion | Present | Semantic | — | `id,tag,label,owner,region,weight,channel,revision`. Cold 0 ms, warm median 0 ms, p95 0 ms. The unit is whole milliseconds, so this is under 1 ms. |
| Expected-type ranking | Present | Semantic | — | At `return /*CARET:expected*/` the in-scope `Widget` parameter `widget` was rank 0. |
| Auto-import | Present | Semantic | — | `Box` rank 0, one additional edit, from another module. |
| Second-level chains on this fixture | Partial | Semantic | Medium | `widget.` at invocation 2 returned the same 8 members. `CompletionSite.second` is a member dot, which has no expected type. `JavaCompletionProviderTests.testSecondInvocationAddsChainsWhenAnExpectedTypeLocalAlreadyFits` (lines 397–408) shows a chain held back on invocation 1 and offered on invocation 2. That test was not re-run here. |
| Postfix and live templates | Present | Syntactic | Low | Postfix top `if`. Live templates `sout`, `soutm`, `soutv`. |
| Popup under 100 ms | Unverified | — | Low, UI | The provider is under 1 ms. The first painted row was not timed. |

### 3. Inspections and quick fixes

Batch inspect of the problems tree plus `DeadBranch.java`: 2 ms, 9 files with findings. Severity override of `unused-local-variable` to error succeeded.

| Check | Status | What the batch reported |
| --- | --- | --- |
| Unused local | Present | `UnusedLocal.java`, `DeadBranch.java`: `unused-local-variable`. |
| Unused import | Present | `UnusedImport.java`: `unused-import`. The quick fix removed it. |
| Always-true / constant condition | Present | `AlwaysTrue.java`: `condition-always-constant`. `DeadBranch.java`: `condition-always-constant` and `constant-condition`. |
| Redundant cast | Present | `RedundantCast.java`: `redundant-type-cast` (weak warning). |
| Null / force-style dereference | Partial | `FlowFacts.java`: `null-dereference` on the field written `null` in the same method, and `nullable-dereference` on `find("a")`, whose method returns null on one path. A call forgets field facts (`JavaDataFlowAnalyzer` via `JavaFlowFileFacts`, described in `Sources/JavaIntelligence/Inspections/CLAUDE.md`). `afterCall` did not produce a third finding. *Update:* a call to a closed method of the same file no longer forgets what it does not write and knows what it does: `afterCallChecked` (`refresh()` then `if (cached == null)`) now reports `redundant-null-check`. Annotations of the file's own declarations and the common null-check helpers are read. |
| Unreachable code | Partial | `DeadBranch.java` has `return 3` after a branch the constants make inevitable. The finding ids do not include `unreachable-code`. |
| Shadowing | Partial | `FieldShadow.java` is absent from the batch log. Its only clash is the setter parameter `name`. `parameter-hides-field` skips constructors and setters (`JavaInspectionRule.swift` line 483). |
| Suppression | Present | `Suppressed.java` silences `unused-local-variable` with `//noinspection` and still reports `local-can-be-final`. |
| Missing return, unimplemented method | Present (update) | `MissingReturn.java` now reports `missing-return-statement` (flow rule, closing brace, silent when a loop condition could be a constant expression). `Incomplete.java` reports `unimplemented-abstract-method` with every missing method listed, given a closed hierarchy (JDK indexed). Before the update neither was reported and the harness passed the `javac` codes in. |
| Whole-project run, severity, suppression | Present | `JavaBatchInspector` grouped by severity. One severity override was applied. Profiles and `//noinspection` are in `Sources/JavaIntelligence/Inspections/CLAUDE.md`. This run did not open Settings. |

IntelliJ's on-the-fly analysis is the compiler plus a large inspection profile, and Alt+Enter fixes the compiler errors without a second tool inventing the diagnostic. Update: two compiler errors are now native rules and their fixes no longer wait for a `javac` code; every other compiler-shaped fix still does. The warm analysis server exists (`Sources/JavaIntelligence/CLAUDE.md`, "Warm javac analysis server") and was not on this classpath.

### 4. Refactoring

| Operation | Status | Depth | Result |
| --- | --- | --- | --- |
| Rename method, type, parameter | Present | Semantic | Scenario 1 and the parameter and type runs. Strings and comments are opt-in and previewed (`JavaRenameTextOccurrences.swift` line 11). |
| Rename conflict | Unverified | — | The `Overloads` target was not an existing method. |
| Extract method, variable | Present | Semantic | Both `javac` ok. Extract method also kept the Gradle test green. |
| Inline variable and method | Present | Semantic | `javac` ok. The window's inline preview was not opened. |
| Change signature | Partial (update: header added) | Semantic | Insert and reorder at 30 sites, `javac` ok (earlier run). *Update:* return type, access level and `throws` are now request fields applied across the override family, with a delegate option and method references rewritten as lambdas for `this`, `super`, static and type receivers (a reference on a variable or field is left alone and explained). Covered by unit tests; the harness scenario that compiles the result with `javac` and Gradle is not written yet. A lambda that implements a changed method is still not edited. |
| Extract interface | Present | Semantic | `Counting` created, `implements` added, three declarations retyped. Gradle stayed green. |
| Move class | Partial | Semantic | The file moved to the `app` source root and the import updated. The harness passes `targetRoot` itself. It does not load a Gradle model, so the visibility warnings were not exercised. |
| Safe delete | Present | Semantic | Unused helper removed. Used helper blocked with the two files that reference it. |
| Preview before apply | Partial | — | The plan is a value the harness applies immediately. Umbra has prompts (`IDEJavaSignaturePrompt`, `IDEMoveClassPrompt`). They were not driven. |
| One undo for the whole operation | Partial | — | `TextEditApplicator` groups the edits inside one open buffer (`TextEditApplicator.swift` lines 19–32). `IDEWorkspaceEditApplier` writes closed files to disk (`IDEWorkspaceEditApplier.swift` lines 7–9, 37–38). A ten-file rename is one undo per open editor, and the closed files are not on that undo stack. Not executed. |

### 5. Navigation

| Item | Status | Depth | Evidence |
| --- | --- | --- | --- |
| CamelHumps | Present | Text on names | `WiCo` matches `WidgetController` at tier 2 (`camelHump`, `CompletionMatcher.swift` line 14) and does not match `ApplyShadow`. |
| Go to declaration, type, super | Present | Semantic | Definition `WidgetProcessor.java`. Type definition `Widget.java`. Super `WidgetProcessor.java`. |
| Implementations | Present | Semantic | Eight processors. |
| Find usages grouped | Partial | Semantic | Counts are `call=3,implementation=8` with a `kindLabel`. The list is flat. A type's derived classes are what the type hierarchy shows, not Find Usages of the type. |
| Call and type hierarchy, structure | Present | Semantic | Callers `ApplyClient.run` and `applyTwice`. Subtypes include `Incomplete`. Structure `WidgetController:handle(Widget)`. |
| Search Everywhere, recent files, back/forward | Unverified | — | `recentFiles` and `showRecentLocations` exist (`IDEWorkspace.swift` lines 72 and 1577). Not driven. |
| Structural search and replace | Partial | Syntactic | Tree match, not types. Replacement compiled. No type constraint. The harness count check failed because two real `trim()` calls exist. |

### 6. Debugger

| Item | Status | Depth | Evidence |
| --- | --- | --- | --- |
| Conditional line breakpoint and evaluate | Present | JDI | Scenario 6, 536 ms, result 42. |
| Field, method, exception breakpoints | Present | JDI | `debug-surfaces`: field, method, exception ok. |
| Smart Step Into | Present | JDI | `smartStepInto ok`. |
| Attach | Present | JDI | `attach ok` against a JDWP JVM. |
| Inline values, watches, the tool window | Unverified | — | `inlineValueHints` is called from `IDEWorkspace+Debugger.swift` line 823. This run did not stop inside the editor. |
| Swift / LLDB | Unverified | — | `DAPDebugSession` and `lldb-dap` are described in `Umbra/Sources/Umbra/Debug/CLAUDE.md`. Not run. |

The Java debugger is a JDI adapter (`Umbra/Sources/Umbra/Tools/JavaDebugAdapter/build/java-debug-adapter.jar`), not a thin view over the whole of LLDB. Evaluation of `value * 2` went through that adapter. Lambdas and method references in the evaluator are the compiling tier described in the same CLAUDE file; this scenario did not use them.

### 7. Run, build, and test

| Item | Status | Evidence |
| --- | --- | --- |
| Gradle test, rerun one test | Present | Scenario 7. `GradleTestRetryPlan.granular` logged `:app:test --rerun --tests com.umbra.audit.app.WidgetCounterTest.countsWidgets`. |
| Gutter run | Unverified | The log line says `gutter UNVERIFIED`. |
| Rerun Failed in the panel | Present in source, not driven | `IDETestResultsPanel.swift` line 301. |
| Run configurations | Present in source, not driven | `JavaRunConfiguration` / `JavaRunConfigurationStore`, described in `Sources/JavaIntelligence/CLAUDE.md`. |
| Clickable build errors | Unverified | `javac` failures in the harness are a status string, not a window jump. |

### 8. Version control

| Item | Status | Evidence |
| --- | --- | --- |
| Partial commit of hunks | Present | Scenario 8, 136 ms. |
| Local History | Present | Scenario 9, 1 ms. Store described in `Umbra/Sources/Umbra/LocalHistory/CLAUDE.md`. |
| Gutter change popover | Present in source, not driven | `showChangePopover` (`Umbra/Sources/Umbra/Git/IDEWorkspace+ChangeActions.swift` lines 6–15) opens the old text, rollback, stage, diff, copy, previous/next. |
| Blame, three-way merge, interactive rebase, stash | Present in the November git audit, not re-run | `docs/audit/git/06_FEATURE_GAPS.md`. That audit's date is 2026-11-22. Line-level staging is Missing there. Shelve, as distinct from stash, was not found; Local History is the equivalent this scenario used. |

### 9. Formatter

| Item | Status | Evidence |
| --- | --- | --- |
| Reformat and wrap | Present | `format-wrap`: 170 files, 0 refused, 0 unstable, 12 files wrapped, 27 extra lines, 166 ms of formatting, then `javac` ok and Gradle green. Right margin 60. |
| Broken file | Missing | `FORMAT broken nil true`. A file that does not parse is refused. |
| Optimize imports, format on save | Present in source | `reformatOnSave` (`IDEPreferences.swift` line 484, `IDEWorkspace+SaveActions.swift` line 24). Not driven on the fixture. |
| EditorConfig | Partial | The editor applies the standard keys (`audit/REPORT.md`, and F-05: `charset` is a save-time rule, `max_line_length` is ignored by the editor). This run did not format a file whose `indent_size` differs from the global tab width. |
| Per-construct style, rearrange, join lines | Missing | `JavaWrapOptions` exists. There is no rearrange, and the default `JavaFormatter.format` call on a long line kept 2 lines (`FORMAT long-line newlines 2`) because wrapping is off unless asked. |

### 10. Project model, settings, extensibility

| Item | Status | Evidence |
| --- | --- | --- |
| Multi-module Gradle | Present | `:api`, `:core`, `:app`. Move class crossed source roots. |
| Excluded folders | Partial | `problems/` and `probes/` are out of `settings.gradle` and still indexed. There is no user-facing scope editor in this run. |
| IntelliJ keymap preset | Present | `KeymapPreset.intelliJ` (`IDEPreferences.swift` lines 2177–2189). |
| Settings import/export | Missing | `rg` for `plugin API`, `PluginAPI`, `exportSettings`, `importSettings` over `*.swift` outside `audit/intellij` exited 1 (no hits). `IDEPreferencesSnapshot` shares a subset of preferences. It is not an IDEA settings jar. |
| Plugin API | Missing | Same search. |

### 11. Responsiveness

| Measurement | Value | Scope |
| --- | --- | --- |
| Cold source index | 24 ms | 181 classes, no JDK |
| Cold name index | 5 ms | same |
| Persist reload | 0 ms | six roots skipped |
| Completion provider | under 1 ms warm p95 | member completion, 19 warm samples |
| RSS | 32.0 MB | harness process, not Umbra.app |
| Index-loop gap | max 6 ms | not a UI freeze measurement |
| Typing | see F-02 | `audit/REPORT.md`: a 1 MB line types at p50 36.8 ms. Ordinary files in that audit were p95 5.6–7.4 ms. Not re-measured. |
| Startup to an editable window | Unverified | `Umbra/.build/release/Umbra` exists. It was not launched. |
| UI freeze over 200 ms | Unverified | No window. |

## Swift (AppCode and Xcode) and TypeScript (WebStorm)

No second fixture. These rows are from the cited documents and sources, not from this harness.

| | Java (this run) | Swift | TypeScript |
| --- | --- | --- | --- |
| Reference | IntelliJ IDEA | AppCode, and current Xcode | WebStorm |
| Model | Name index, stubs, on-demand resolve | Tree-sitter plus swift-syntax for paused work. `SwiftResolver` does not infer through generics. The SDK is a hand-written table (`Umbra/Sources/Umbra/Swift/CLAUDE.md`). SourceKit-LSP starts after the folder is trusted (`IDESourceKitServer.swift`). | `TypeScriptIndex` of exports. `node_modules` is not resolved (`TypeScriptIndex.swift` lines 4–6). |
| Diagnostics | Inspections plus a `javac` path that this harness did not configure | Native `SwiftDiagnosticProvider` is syntax warnings only (`SwiftDiagnosticProvider.swift` lines 15–37). Type-error recall 0% (`docs/SWIFT_PARITY.md`). Compiler errors come from the build. | Syntactic. Not measured here. |
| Completion | 419/419 on the Java corpus (`docs/JAVA_PARITY.md`). This fixture: members, expected type, auto-import. | 37/54 native, 53/54 through sourcekit-lsp (`docs/SWIFT_PARITY.md`). | Member completion when the site resolves; an unresolved member access returns nothing (`TypeScriptCompletionProvider.swift` lines 5–7). |
| Refactoring | The Java scenarios above. | Syntax rewrites (extract, inline, change signature, safe delete) that refuse a file with a syntax error. SourceKit-LSP covers the semantic ones. Not run on a fixture here. | Not scored. |
| Debugger | JDI scenario passed. | LLDB DAP, not run. | js-debug, not run (`Umbra/Sources/Umbra/Debug/CLAUDE.md`). |

AppCode's users would miss semantic rename across a protocol, type-aware completion of SDK members, and the compiler's errors while typing, unless SourceKit-LSP is on. With it on, the ceiling measured in `docs/SWIFT_PARITY.md` is the language server, and the native tier is still short of that ceiling by 16 completion cases and every type-error key.

## Gaps, by impact

1. **The program is an index plus an on-demand resolver. High, partly closed. Model.** *Update: a stored, per-file resolution graph now backs every usage search (see the scorecard row). It is not error tolerant, so a file that is broken is exactly the file that gets no benefit, and "works while the file is broken" is unchanged. Treat this gap as open for that half.* Original finding: IntelliJ stores a project-wide program and reuses it for every inspection, completion, and refactoring, including while a method is half-typed. Umbra stores identifier postings and class stubs (`JavaNameIndex.swift` lines 3–8) and parses candidate files when a feature asks. Prerequisite: a stored, error-tolerant reference graph. This blocks cross-file data flow and any inspection that has to be right on a red file without re-parsing the project.

2. **Data flow stops at a call, and it does not cross files. High, mostly closed for nullness annotations. Model.** *Fifth update: a package-private method whose body shows a null is used when no class of its package overrides it (the one family the language lets the index prove closed). Fourth update: a method of another source file that nothing can override and whose own `return` statements show a null is treated as `@Nullable` (null-in, null-out returns excluded), the open-buffer version counter now follows nullness, and `a ? null : b` is maybe-null. Third update: fields of other classes (`other.name`, an inherited bare `name`) contribute their `@Nullable` annotation, and a call is checked against the callee's `@NonNull` parameters (`null-argument`, `nullable-argument`), for this file's own methods, other files and compiled dependencies. Second update: a method in another file or a dependency contributes what its `@Nullable` annotation promises (source and class files, including JSpecify type annotations); on Spring Core's own sources, indexed against themselves, that is 249 and 232 cross-file verdicts and no new warning, and the `java.base` sweep is unchanged. Still open: summaries that cross files, package-level defaults (`@NullMarked`, `@NonNullApi`), `@Contract` and inferred helper contracts.* First update: within one file it no longer stops at a call to a closed method (effect summaries), and the file's own `@Nullable`/`@NonNull` annotations plus `Objects.requireNonNull` and the assertion helpers are read. Still open: annotations and returns of methods in other files and libraries, summaries across files, and contracts such as `@Contract` or an inferred `hasLength(null) == false`. On Spring Core's annotated sources the first version of the annotation support produced 29 and 43 false warnings until the guard patterns above were modelled; that is the cost of reading annotations without cross-file contracts.* Original finding: `FlowFacts.java` reported a null field write and a nullable return in the same file. A call drops field facts, so `refresh()` assigning `cached = "x"` is not a fact in the caller. IntelliJ tracks fields, returns, and contracts across the project. Prerequisite: the same program, plus a flow state that survives a call. Until then, the nullness inspections stay local.

3. **The inspector is not the compiler. High, partly closed. Product, shortened by the analysis server.** *Update: missing return and an unimplemented interface method are now native findings (and are what the harness fixes), 0 false positives on the 168 compiling fixture files and the 3,368 files of JDK `java.base`. Every other compiler error is still javac's.* Before the update they were not findings, and the quick fixes for those `javac` codes worked only when something else supplied the diagnostic. IntelliJ's Alt+Enter runs on the compiler's own errors as you type. The warm `JavacTask` server already exists and was not in this run. Prerequisite for the fixes: feed that server's codes into `JavaCodeActionProvider`. Prerequisite for IntelliJ-shaped inspections of library code: the server, or the stored program, on the real classpath. This harness set `classpathComplete` false.

4. **A multi-file refactor is not one undo. High, implemented and unit tested, not driven in the window. UI.** *Update: each refactoring is now recorded as a transaction (text before and after for open and closed files, renames, creations, deletions) and Edit ▸ Undo/Redo <refactoring> takes it back whole, after checking that no file changed since; ⌘Z does the same when the refactoring is the buffer's newest undo step. Tested with a real workspace on open and closed files (`IDERefactoringTransactionTests`); the menu and the conflict alert were not clicked.* Original finding: IntelliJ puts the whole rename, including closed files, on one undo. `TextEditApplicator` groups one buffer (`TextEditApplicator.swift` lines 19–32). Closed files are atomic disk writes (`IDEWorkspaceEditApplier.swift` lines 37–38). Prerequisite: none of the model. The applier has to record the inverse of the disk writes in the same undo group as the open buffers.

5. **Change signature does not change the method's type, and it does not edit method references. Medium, mostly closed in code, not yet in the harness. Product.** *Update: return type, visibility, `throws`, a delegate and the safe method references are implemented and unit tested (`JavaChangeSignatureHeaderTests`); references on a variable or field and lambdas implementing the method are still warnings, and no `javac`/Gradle scenario has run on it.* Adding and reordering parameters at 30 sites worked. `JavaChangeSignature.Request` is a name and a parameter list (lines 10–15). Method references become a warning (lines 388–389). IntelliJ also changes the return type, visibility, and `throws`, and can leave a delegating overload. Prerequisite: the current resolver is enough for the call sites. Lambdas and method references need the same family walk the calls already get.

6. **Structural search matches shape, not types. Medium. Model for the type half.** `$p$.apply($w$)` found the qualified call and the replacement compiled. IntelliJ can require `$w$` to be a `Widget`. Prerequisite for type filters: the resolver, per match. The stored graph would make that cheap. It is not required to start.

7. **No plugin API and no settings import. Medium. Product.** `rg` found no `PluginAPI`, `exportSettings`, or `importSettings`. An IntelliJ keymap preset exists. IntelliJ's power users live in plugins and a shared settings repository. Prerequisite: none of the Java model. This is an app boundary.

8. **The gutter test control was not the thing that ran the test. Medium. UI.** Scenario 7 reran one Gradle test from the task. The panel has Rerun Failed (`IDETestResultsPanel.swift` line 301). The icon in the gutter was not clicked. Prerequisite: a window probe.

9. **The formatter refuses a broken file and does not rearrange. Medium. Product.** Wrapping at margin 60 was stable and compiled. `void run( {` formats to nil. IntelliJ formats the regions it can still parse, joins lines, and rearranges members. Prerequisite: an error-tolerant format range, independent of the reference graph.

10. **Line-level staging and shelve were not shown. Low. Product.** Hunk staging worked. The November git audit (`docs/audit/git/06_FEATURE_GAPS.md`) records line staging as missing and the gutter of that date as having no hit target. The current popover is `showChangePopover` and was not clicked, so the old gutter finding is not re-asserted. Shelve was not found. Local History covered scenario 9.

## Where this already wins

Measured here, Release, 182 Java files, no JDK on the index. IntelliJ was not timed on this machine, so these are absolute figures, not a side-by-side.

- Cold source index 24 ms, name index 5 ms, 181 classes. Reload 0 ms. On-disk indexes 124 KB. Harness RSS 32.0 MB.
- Completion provider: cold 0 ms, warm median 0 ms, p95 0 ms, under the 100 ms bar for the provider. Auto-import of `Box` was rank 0 with one edit.
- Semantic rename of an override family, then a green Gradle test, in 4.1 s, most of it the test run. Change signature at 30 sites, then the same test, in 3.5 s.
- Conditional breakpoint and evaluate, 536 ms. Field, method, exception, Smart Step Into, and attach in one further 947 ms.
- Local History restore, 1 ms.

From `audit/REPORT.md` section C, not from this Java run: ordinary-file typing p95 is 5.6 ms (10 MB), 7.4 ms (100k lines), 5.2 ms (emoji). F-02 stands: a 1 MB line types at p50 36.8 ms. Startup of `Umbra.app` was not measured, so it is not claimed as a win.

## Roadmap

**Foundation.** A stored, error-tolerant program so a broken method still has declarations and types, and so data flow can keep a fact across a call and across files. This is the prerequisite for gaps 1 and 2, and it makes gap 6 cheap. The warm `javac` server is a separate, shorter path for gap 3: the quick fixes already key off `javac` codes, and the inspector did not produce those codes. Roughly a quarter to a half of the remaining Java-intelligence work for the stored program. Wiring the existing analysis server to the open buffer is weeks, and it does not wait for the graph.

**High leverage.** Depends on the foundation where noted. Change signature's return type, visibility, `throws`, and method references (gap 5) can start on the current resolver. Type filters on structural search (gap 6) need a type per match; the resolver can do that one file at a time before a stored graph exists. One undo for a multi-file edit (gap 4) and the gutter test click (gap 8) are window work. Each is smaller than the foundation once the facts it needs are already in the plan.

**Polish.** Formatter ranges on a broken file, rearrange, settings import, a plugin API, line staging, shelve. The plugin API does not depend on the Java model and is the largest of these. Swift's native type checker is a separate program of work; until it exists, SourceKit-LSP is the Swift ceiling measured in `docs/SWIFT_PARITY.md`, and the native type-error score stays 0%.

## Unverified

- Popup paint on top of the completion time. A window probe, or the running app with the fixture open, would time the first painted row.
- A main-thread stall while an index build is in flight. The harness slept 5 ms on a cooperative pool (max gap 6 ms, 2 samples) and has no AppKit run loop.
- Startup to an editable window. `Umbra/.build/release/Umbra --session-dir <dir> --open-folder audit/intellij/fixture-project` was not launched. The binary is dated Nov 25 (`ls -la`), so it is not the audited revision `249be098`. Verifying needs a fresh `swift build -c release --package-path Umbra` and a launch-to-first-edit probe inside the app, and the ground rules forbid adding one here. `audit/REPORT.md` open and first-frame numbers are the editor only.
- The gutter Run test control. The Gradle task and `GradleTestRetryPlan.granular` were run.
- Inline values in the editor, watches, and the debug tool window. The adapter commands for the breakpoints that were set did run.
- Swift LLDB DAP and TypeScript js-debug. Java's JDI result does not transfer.
- Recent files, recent locations, and back/forward. The methods exist (`IDEWorkspace.swift` lines 72 and 1577) and were not driven.
- A rename onto a name that already denotes the same kind of symbol. The `Overloads` attempt was not a collision.
- Move-class visibility warnings. The planner ran. The harness has no Gradle project model, so `sees` was not exercised.
- Java format-on-save against an `.editorconfig` `indent_size`. F-05 stands for the editor engine's `charset` and `max_line_length`.
- Shelve, as distinct from stash. See `docs/audit/git/06_FEATURE_GAPS.md`. That audit was not repeated.
- IntelliJ itself on this machine. The "wins" section is absolute measurements only.

## Fixture

`audit/intellij/generate_fixture.py` writes `audit/intellij/fixture-project/`. This run: 182 Java files, 187 files total (`MANIFEST.txt`). `:api`, `:core`, and `:app` are the green build. `:problems` and `probes/` are indexed and left out of `settings.gradle`. `WidgetCounterTest.countsWidgets` fails on purpose. `labelsStayStable` is the test the refactorings must keep passing.
