# IntelliJ parity

Java, compared with IntelliJ IDEA, on a 180-file multi-module Gradle fixture. This is not a score for the IDE. Swift is a second column, cited from `docs/SWIFT_PARITY.md`. TypeScript stays syntactic. The previous editor audit (`audit/REPORT.md`, findings F-02 through F-06) is not repeated.

**Verdict.** Semantic IDE for Java, **6/10**. A rename of `WidgetProcessor.apply` updated the interface, the default method, all eight implementations, and the call site, left the unrelated `ApplyShadow.apply` and the copies in strings and comments alone, and `./gradlew test` of the passing test stayed green. That is the line between an LSP-shaped IDE and a semantic one. The same run could not change a method signature, move a class into another module's source root, or inspect a file whose tree does not parse. The program model is an on-demand resolver over persistent name and role indexes (`refs.idx`, `roles.idx`) plus class stubs, not a stored reference graph.

Swift is not this tier. `docs/SWIFT_PARITY.md` records native type-error recall at 0% and completion at 37/54 against a sourcekit-lsp ceiling of 53/54.

Machine: Apple M1 Pro, 32 GB, macOS 27.2.1. Harness built and run in Release. Log: `audit/intellij/logs/harness.log` (full run `2026-12-01T06:27:52Z`, persist reload appended). No JDK was on the index classpath, and `classpathComplete` was false.

Re-run:

```bash
python3 audit/intellij/generate_fixture.py
swift run -c release --package-path audit/intellij/harness AuditIntelliJ audit/intellij
swift run -c release --package-path audit/intellij/harness AuditIntelliJ audit/intellij --persist-only
```

## Scores

| Area | Score | Status | Depth |
| --- | --- | --- | --- |
| Code model | 7 | Partial | Semantic |
| Completion | 7 | Partial | Semantic |
| Inspections and quick fixes | 6 | Partial | Semantic, local |
| Refactoring | 6 | Partial | Semantic where it ran |
| Navigation | 7 | Partial | Semantic |
| Debugger | 6 | Partial | JDI, one scenario |
| Run, build, test | 6 | Partial | Gradle task, not the gutter |
| Version control | 6 | Partial | Hunk API and Local History |
| Formatter | 4 | Partial | Whitespace only |
| Project model and extensibility | 4 | Partial | Gradle modules, no plugins |
| Responsiveness | 6 | Partial | Engine timed, UI not |
| **Overall** | **6** | | |

## What the model is

`JavaIndexScheduler` wrote six source shards in 14 ms (180 classes). `JavaNameIndex.build` wrote the name shards in 8 ms. A second process with `force: false` skipped every root as up to date in 1 ms and found `refs.idx` on disk. Touching one bulk file and rebuilding the name index took 1 ms. The persist directory is 164 KB (122 KB of `.idx` files). The harness RSS after the indexed fixture was 29.7 MB. Those numbers do not include a JDK.

Usages are resolved when asked. Find usages of `WidgetProcessor.apply` returned the three real calls (`applyTwice` twice, `ApplyClient` once) and not `ApplyShadow.apply`. There is no stored project-wide reference graph to consult when the tree is broken.

## Scenarios

| # | Scenario | Result | Time | First wrong result |
| --- | --- | --- | --- | --- |
| 1 | Rename `apply` across the override family | Pass | 6683 ms, including Gradle | None. Interface, default method, eight implementations, and `ApplyClient` became `transform`. `ApplyShadow.apply` and the string and comment in `ApplyText` stayed. `javac` ok, `:app:test` of `labelsStayStable` succeeded. |
| 2 | Extract the 15-line report | Pass | 5761 ms, including Gradle | None. `LongReport` gained `private void summarize` and a call `summarize(builder, widget)`. Tests passed. Records and annotation types are refused in source (`JavaExtractMethod.swift` lines 36–39) and were not in this fixture. |
| 3 | Add a parameter at 30 call sites | Pass (after the fix below) | 5368 ms, including Gradle | Before: refused with "Place the caret on a method declaration or call". Cause: arity counted the comments in `stage/*CARET*/(String item/*CARET*/)` as parameters, so the declaration matched no stub. After: `Pipeline.stage` gained `int attempt` and 30 of 30 callers passed `0`; a second change then moved the parameter first at all 30 (`stage(0, "item-NN")`). `javac` ok, Gradle build successful. |
| 4 | Implementations and callers | Pass | 17 ms to definition inside the cold open | Go to implementation listed the eight processors. Call hierarchy listed `ApplyClient.run` and `applyTwice`. Type hierarchy also listed `Incomplete` from the problems tree. |
| 5 | Five quick fixes | Pass | batch inspect 2 ms | Import, remove unused local, optimize imports, add `return 0`, and implement `apply` all rewrote the buffer. Missing-return and implement-methods were fed synthetic `javac` diagnostics, not a live compiler. |
| 6 | Conditional breakpoint and evaluate | Pass | 627 ms | Stopped on `PauseHere.java:5` with `value == 21` and evaluated `value * 2` to 42. |
| 7 | Failing test, fix, rerun | Pass | 8233 ms | `countsWidgets` failed (`AssertionFailedError`), then passed after `count()` returned 2, via `:app:test --rerun --tests …`. The gutter click was not driven. |
| 8 | Stage two of five hunks | Pass | 262 ms | `git diff --cached` had `ALPHA` and `GAMMA` and not `BETA`. The unstaged diff still had `BETA`. |
| 9 | Restore a revision from ten minutes ago | Pass | 2 ms | Two revisions. The older text came back as `ten minutes ago`. |
| 10 | Cold index, then completion and go to definition | Pass | 70 ms after the 14+8 ms index | Member completion included `id`. Definition of `processor.apply` landed on `WidgetProcessor.java`. |

Rename of the parameter `item` to `token` updated only `Pipeline` and left `Caller01`'s string argument alone (`javac` ok). Rename of the type `Movable` to `Relocated` renamed the file and the import in `MovableUser`. Safe delete removed the unused helper and refused the used one ("2 usages in MovableUser.java, WidgetCounterTest.java"). Inline replaced the local with `(2 + 3)` and the call with `((n) * 2)`; `javac` accepted the file. Move class rewrote the package and the import to `com.umbra.audit.app.Movable` and left the file at `core/src/main/java/com/umbra/audit/app/Movable.java`.

Renaming `ApplyShadow.apply` to `Overloads` produced no warning. Nothing else declares a method of that name, so this was not a collision.

## Gaps

Ordered by how an IntelliJ power user hits them. "Model" means the gap needs a stored, error-tolerant, project-wide program. "UI" means the engine behavior already exists and the window does not show it.

1. **Change signature (fixed in this pass, see scenario 3).** The refusal came from comments being counted as parameters in every arity check (`JavaSyntaxLists` now filters them). The operation edits the whole list: insert, reorder, retype, rename and remove, across the override family, constructors (`new`, `this(...)`, `super(...)`), `@param` tags and the body uses of a renamed parameter, with a form in the window (`IDEJavaSignaturePrompt`). Remaining against IntelliJ: return type, visibility and `throws` cannot change, no delegating overload is kept, method references and lambdas that implement the method are warned about rather than edited, and the program model gap (gap 2) still applies to a file that does not parse.

2. **PARTLY CLOSED: flow now survives a broken file (bodies the error does not touch are analysed) and tracks fields and same-file return nullness; still open: contracts and annotations, flow across files, typed/unresolved rules on a broken tree, and a stored project-wide model.** Original finding: **The index does not survive a broken tree, and flow does not leave the method. High. Model.** `Broken.java` (`widget.` followed by `@@@`) was in the batch and produced no findings. Data flow keeps facts about locals inside one method body. A field access and a call both evaluate to an empty value (`JavaDataFlowAnalyzer.swift` lines 779–783 and 877–894). Loops, `try`, lambdas, and switch expressions drop the affected locals to unknown rather than guess (lines 12–16). IntelliJ's inspections keep running on a red file and track fields and returns. The prerequisite is an error-tolerant program that still names declarations and a flow state that is not wiped by a call.

3. **Move class across a module (fixed in this pass).** `Movable` moved from `:core` to the `app` source root and landed only at `app/src/main/java/com/umbra/audit/app/Movable.java`, with `MovableUser`'s import updated and `javac` green. The planner takes a `targetRoot`; for a Gradle project with more than one source root the descriptor offers the roots and Umbra shows a package and module form (`IDEMoveClassPrompt`). A move into another module warns about each user and each import of the moved file that the other side cannot see (project dependencies decide), and moving only the root keeps the package and rewrites nothing. The harness has no Gradle model, so that run exercised the move and not the visibility warnings (unit tests cover those). Maven and plain-folder projects still get the package-only prompt.

4. **Find usages of an interface method (fixed in this pass).** `WidgetProcessor.apply` now returns the three calls and the eight implementing methods in one list (`NAV usages 11 call=3,implementation=8`), the implementations labelled `implementation` and sorted among the calls by file. `ApplyShadow.apply` and the searched declaration itself stay out. It works from the declaration or from a call, and from an override it lists only the methods below it. The plain `findUsages` API that Code Vision and the project inspections count is unchanged (calls and references only). Still missing against IntelliJ: a type's derived classes are not listed by Find Usages of the type, and the list is flat, with no "implementing methods" group heading.

5. **Extract interface, rename in strings and comments, and structural search (all fixed in this pass). Medium. Mixed.**
   - **Rename in comments and strings.** Rename takes `RenameOptions(includesTextOccurrences:)`: every whole-word occurrence of the old name in a comment or a string literal (text blocks included) of the project's `.java` files is added to the plan unless an edit already covers it (a `{@link}` is a reference edit, not text). Each is a plan entry flagged `isTextOccurrence`, labelled "text in comment" or "text in string", ticked by default, and a plan with any always opens the preview, even in in-place mode. The prompt shows "Search in comments and strings" for types, methods and fields (not locals) and remembers the choice. On the fixture, renaming `WidgetProcessor.apply` added 16 text occurrences, the comment and string in `ApplyText` among them (and the harness's own `/*CARET:...*/` markers), and `javac` and the Gradle test stayed green; `ApplyShadow`'s prose matches as text too, which is what the preview is for.
   - **Extract interface.** From the name of a top-level class, enum or record: the public instance methods go into a new interface (`I` plus the class name by default) in a package of the user's choice, in the same source root. The class gets `implements` (added to an existing list, or after `extends`, type parameters or record components) and `@Override` on each method it handed over. The interface carries the class's type parameters, the imports its signatures need (including types of the class's own package when the interface moves out of it), annotations other than `@Override`, and optionally the methods' Javadoc. Object's methods are listed unticked; static, private and package-private methods are not offered. **Use interface where possible** then retypes locals, parameters, enhanced-for variables and private fields declared with the class when every use of the variable is a call to an extracted (or `Object`) method, `==`/`!=`, `instanceof` or an assignment; passing it on, returning it, a cast, a `.field` access or a method left out of the interface keeps the declaration. Return types and fields other classes can see are never changed, a parameter of an overridden or overriding method stays, and so does a parameter of a method handed to the interface. On the fixture, extracting from `WidgetCounter` created the interface, retyped three declarations in a new user class, and `javac` and the Gradle test stayed green. The plan creates the file (`WorkspaceEditPlan.fileCreations`), and the preview shows it. Not covered: constants and static members, nested classes, and replacing the class in return types and other classes' fields.
   - **Structural search and replace (fixed in this pass).** Edit ▸ Search Structurally… and Replace Structurally… (and the palette) open a dialog with a pattern written as Java with `$name$` placeholders, an optional replacement, a table of the pattern's variables, and a scope (project, current file, open files). A pattern is read as an expression, a run of statements, class members, a type declaration or a type, and matched against syntax trees, so formatting and comments do not matter. A variable matches any one expression, name or type; give it a count (`0` to no limit) and it matches several arguments, statements or parameters; a text regex limits what it may match (with a Not box); a variable used twice must bind the same code both times. A pattern with no modifiers, type parameters, `throws`, `extends` or `implements` matches a declaration that has them; modifiers in the pattern need only be among the source's; a class body in the pattern needs each of its members somewhere in the source's. Matches list in the Usages tab as `match`; a replacement writes the bound code into the template and shows a preview (matches inside a match are left to the outer one, and a file changed since the search is skipped). Unsaved buffers are searched as the editor has them, and git-ignored folders are skipped. On the fixture: 180 files searched in about 27 ms cold, and a `trim()` to `strip()` replace left `javac` and the Gradle test green. Not covered: **type constraints** (limiting a variable to expressions of a type, which needs the resolver), a count on a variable that is not in a list (an optional initializer, say), imports and parentheses in a replacement, and replacing several declarations at once. A pattern matches shape, not symbols, so `$p$.apply($w$)` finds `processor.apply(w)` but not the unqualified `apply(w)` that Find Usages also lists.

6. **The formatter only fixed whitespace (wrapping, EditorConfig and imports fixed in this pass). Medium.**
   - **Wrapping.** With a right margin set, `JavaFormatter` breaks the lines that run past it, and only those: a second pass over the laid-out text (`JavaLineWrapper`). It breaks, outermost first, before `extends`/`implements`/`permits`/`throws`; before a `.` in a chain (the first call stays with its receiver); before `?` and `:`; before a binary operator (lowest precedence first); between arguments, parameters and array elements; and after `=`. A deeper bracket comes after a shallower one, and among equals the rightmost break that still fits wins. Styles are per construct: break only as needed (fill each line) or chop down (every element on its own line, the first too). A continuation is indented as the layout pass indents one, and the layout is run again after each round (a line that moves takes the code under it along), so formatting the result again changes nothing. Strings, text blocks and comments are never split, and a trailing `//` comment does not count towards the width. On the fixture, formatting 169 files at a margin of 60 broke 11 of them (26 more lines), none unstable, with `javac` and the Gradle test green, in 162 ms; and all 241 parseable Java files in the test fixtures, at four margin and style combinations, kept their code, still parsed and formatted stably.
   - **EditorConfig (a bug).** The formatter took its indent from the global tab-width preference, so a project with `indent_size = 2` was reformatted to four spaces, on save too. It now asks for a style per file (`FormattingStyle`): `indent_style` and `indent_size` first, as the editor itself resolves them, and `max_line_length` as the wrap column. The check from the unverified list is closed and covered by a test that fails without the fix.
   - **Settings and selections.** Settings ▸ Java ▸ Reformat has Wrap Long Lines (off by default, so existing line breaks stay), Chop Down Arguments and Parameters, and Optimize Imports (Reformat Code also removes unused imports and sorts the rest). Reformatting a selection, and reformat on save of changed lines, wraps only the selected lines.
   - **Still open.** A file that does not parse (`void run( {`) is still refused rather than formatted around the error. Lines are never joined: IntelliJ keeps line breaks by default too, but there is no "re-flow" option. There is no "rearrange entries", no per-construct settings page (the library has them: `JavaWrapOptions`), no alignment of wrapped arguments with the opening parenthesis, no brace-style or blank-line options, and no wrapping of annotations, lambda bodies or string concatenation inside a lambda that is itself too long to break.

7. **CLOSED: the change stripe opens a popover (old text, roll back, stage, show diff, copy, previous/next).** Original finding: **The change stripe does not open a diff. Medium. UI.** `Umbra/CLAUDE.md` states that a click on the gutter change marker does nothing. The hunk API underneath can stage a single hunk; scenario 8 did. The everyday gap called out in `docs/audit/git/06_FEATURE_GAPS.md` is the same one. This pass did not re-audit blame, branches, stash, or interactive rebase. Those entry points are present (`conflictStages`, `interactiveRebase`).

8. **CLOSED: the debugger surfaces are now driven (harness scenario `debug-surfaces`: field, method and exception breakpoints, Smart Step Into, attach; plus adapter tests for caught/uncaught, access/modification and attach). Not driven: the app UI that creates them, and Swift (LLDB DAP).** Original finding: **Most of the Java debugger was not driven. Medium. Mostly UI on the adapter that stopped.** The bundled adapter hit a conditional line breakpoint and evaluated an expression. `smartStepInto` and `inlineValueHints` exist in the app and were not executed here. Exception, method, and field breakpoints, log-only breakpoints, and attach were not sent. Swift debugging is LLDB DAP and does not inherit this result.

9. **CLOSED, no change needed: measured with `JavaCompletionProviderTests.testSecondInvocationAddsChainsWhenAnExpectedTypeLocalAlreadyFits` (a chain such as `person.getName` is held back on invocation 1 while a plain value fits, and offered on invocation 2) and `testSecondInvocationAfterAMemberDotAddsNothingBecauseThereIsNoExpectedType` (after `widget.` there is no expected type, so the same members are the right answer).** Original finding: **Second completion did not grow, on a site with nothing to add. Low.** `widget.` at invocation 2 returned the same eight members as invocation 1. Chain suggestions return nothing when the expected type is empty (`JavaCompletionSuggestions.chains`). The expected-type site ranked the in-scope `Widget` parameter `widget` first, in 1 ms. That combination, a second invocation where a chain would match, was not measured.

## Where this already wins

Measured here, Release, 180 Java files, no JDK:

- Cold source index 14 ms, name index 8 ms, 180 classes. Reload of the same shards 1 ms. On-disk indexes 122 KB. Harness RSS 29.7 MB.
- Completion provider plus ranker: cold 0 ms, warm median 0 ms, p95 0 ms. The 100 ms bar is that number. Auto-import of `Box` from another module was rank 0 and carried one additional edit. Postfix offered `if`. Live templates offered `sout`, `soutm`, `soutv`.
- Semantic rename of an override family, then a green Gradle test, in 6.7 s, most of it the test run.
- Conditional breakpoint and evaluate, 627 ms.
- Local History restore, 2 ms.

From the editor audit, not from this Java run: typing in a 1 MB line is a steady 37 ms (F-02, p50 36.8 ms, p95 37.3 ms). That is the editor, not evidence that completion is fast.

## Roadmap

**Foundation.** An error-tolerant program so a broken method still has declarations, types, and a flow state, and so change signature can resolve `Pipeline.stage` and edit a parameter list (insert, reorder, remove, default) across the override family. Data flow has to keep a fact across a field and a call, or the inspections that IntelliJ users trust stay local. This phase blocks the next one. Roughly a quarter to a half of the remaining Java-intelligence work.

**High leverage.** The refactorings and fixes this run missed or only approximated: the 30-site signature change, move across modules, extract interface, find-usages groups for overrides, and quick fixes driven by a real `javac` diagnostic instead of a synthetic one. Each one is a client of the foundation. Smaller than the foundation once the model holds the facts.

**Polish.** Formatter wrapping, the gutter diff, a rename option for strings and comments, debugger surfaces that the adapter already speaks (exception and method breakpoints, smart step into, inline values, attach), and settings import. Several of these are window work on behavior the libraries already implement. They do not unblock the foundation.

## Unverified

- Popup paint on top of the completion time. A window probe, or the running app with the fixture open, would time the first painted row.
- A main-thread stall while an index build is in flight. The harness slept 5 ms on a cooperative pool (max gap 7 ms) and has no AppKit run loop.
- Startup to an editable window. No `Umbra.app` was launched. `Scripts/build-app.sh`, then the binary with `--session-dir` and `--open-folder` on `audit/intellij/fixture-project`, would close it. `audit/REPORT.md` open and first-frame numbers are the editor only.
- The gutter Run test control, and Rerun Failed from that icon. The Gradle task and `GradleTestRetryPlan.granular` were run.
- Exception, method, and field breakpoints, log-only breakpoints, smart step into, inline values in the editor, and attach. The adapter command set is what the conditional-breakpoint run already speaks.
- Java format-on-save against an `.editorconfig` indent. F-05 stands for the editor engine.
- Recent files and back/forward. Not driven. The editor audit is the citation until they are.
- A rename onto a name that already denotes the same kind of symbol. The `Overloads` attempt was not a collision.
- Shelve, as distinct from stash. See `docs/audit/git/06_FEATURE_GAPS.md` rather than a second Git audit.

## Fixture

`audit/intellij/generate_fixture.py` writes `audit/intellij/fixture-project/`. `:api`, `:core`, and `:app` are the green build (180 Java files including tests, problems, and probes). `:problems` and `probes/` are indexed and left out of `settings.gradle`. `probes/` holds the completion snippets that do not parse. `MANIFEST.txt` lists the shadowed names and the call-site range. `WidgetCounterTest.countsWidgets` fails on purpose. `labelsStayStable` is the test the refactorings must keep passing.
