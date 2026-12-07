# Inlay hints final verification

## Release status

The implemented slice spans the editor, native Java, LSP, Code Vision, project JDK configuration and Settings. The production release gates in the plan remain open. The phase table records the unimplemented work and the evidence for the features that landed.

## Phase status

| Phase | Status | Implementation and remaining gates |
| --- | --- | --- |
| 0 · Repository and baseline | Verified with limitations | Read the plan and linked specifications. Audited the existing editor, language, index and JDK paths. Ran both baseline suites. Five synthetic sizes ran on a pre-existing Release harness whose exact source provenance was unavailable. |
| 1 · Rendering | Partially verified | Shared same-anchor spacing, caret geometry and chip hit testing across Core Graphics and Metal. Line-start chips, ghost text at column 0, chips next to right-to-left text and the ⌘-hover underline are covered by tests. Open: below-line hints (deferred, no provider emits them) and a manual Metal versus Core Graphics check at 1x and 2x. |
| 2 · Provider lifecycle | Verified by tests | Requests coalesce, validate the target buffer and generation, and bound accepted results. Editors on the same text now share inlay hint and Code Vision results (`SharedProviderResults`). Per-provider parallel publication was dropped: a document has exactly one hint provider. Not tried by hand in a split in the running app. |
| 3 · Native Java | Verified by javac tests | `null` arguments, target-typed generic arguments, varargs expansion, generic-record patterns and optional implicit-conversion chips are implemented and checked against javac. `knownGaps` is empty. |
| 4 · LSP | Partially verified | Inlay hints from real clangd, gopls, rust-analyzer and typescript-language-server (`LSPLiveServerTests`); pyright offers none. Label-part navigation and commands are tested against the scripted peer only. |
| 5 · Code Vision | Partially verified | gopls returned a real Code Lens and its command ran. The click path and the opt-in preference have tests. Open: rust-analyzer returned no lens for the probe project. |
| 6 · JDK configuration | Partially verified | Project-root version declarations and a Temurin installer, run once against Adoptium. Open: its confirmation sheet and lens entry by hand, module configuration, sibling-buffer conflicts and other build-file formats. |
| 7 · Settings and interaction | Partially verified | Added a searchable Editor subpage, preview, global and workspace visibility, provider controls, Java category controls, theme-derived appearance, exclusions, defaults, context actions and palette commands. Fine-grained appearance controls, configurable shortcut bindings, inline VoiceOver actions and hover activation remain open. |
| 8 · Performance | Partially verified | Native Java and Enter gates pass, with hints and Code Vision rows. A retain cycle that kept closed editors alive is fixed. Time to first hint is measured (below); it has no budget. Open: multi-module, Instruments, and the cost of the hover and rotor code. |
| 9 · Verification | Partially verified | Root suite passes. The Umbra suite has one failure outside this feature (see below). The manual checklist is unchecked. |

## Architecture and review

- The text buffer and editing engine remain the source of UTF-16 offsets. Virtual chips occupy Core Text advance space and use the existing line-fragment draw paths. Code Vision keeps the existing row-top inset and batched overlay. Same-anchor ghost text is immediately after the semantic chip. The caret continues to support the library's existing before/after visual affinity at that document position.
- The controller keeps a per-editor viewport request. It validates buffer identity as well as generation because a newly loaded buffer can reuse the previous numeric generation. It uses the workbench intelligence identity for split editor snapshots. The materialized buffer comes from the existing off-main shared cache.
- The LSP transport extension uses the existing message framing and forwards other methods to LanguageClient. It bounds in-flight inlay requests, removes cancelled continuations, rejects late responses and advertises the implemented tooltip resolve properties. Explicit text edits use the normal undo group and revalidate offsets and grapheme boundaries before applying.
- Version-manager values are bounded literal strings. They never supply a process, URL, or path. Sibling conflict reads skip symlinks and oversized files. The JDK folder action validates the selected installation against the declaration and uses the project selection only. There is no download or archive extraction path to assess.
- Workspace visibility overrides global visibility for that workspace. Provider and category switches still apply. A fresh profile enables Java parameter, variable and lambda hints. Java method chains and Code Vision stay opt-in.

## Server coverage

| Server or provider | Evidence |
| --- | --- |
| Scripted LSP peer | Runs in the root XCTest suite. Exercises the framed transport and server capabilities without an external process. |
| clangd · Apple clangd 21.0.0 | Direct stdio probe advertised `inlayHintProvider: true` with default UTF-16 and returned a type hint and two parameter hints. The probe exercised the server protocol rather than Umbra's UI. |
| Swift · SourceKit-LSP from Xcode 27.2 | Direct stdio probe initialized. The `initialize` result omitted a static inlay capability and the probe did not send an unsupported request. |
| TypeScript/JavaScript, Go, Kotlin, C# and catalog servers | Routed only when enabled by the language definition and supported by its server. No live inlay results established in this run. |
| Python | Existing Pyright definition omits the inlay feature. No compatible Python server was available on PATH for a probe. |
| Rust | `rust-analyzer` was a rustup proxy with no installed binary in the selected toolchain. |
| Java | Native provider owns Java hints. Platform index baseline fixtures exercised installed JDKs 21, 25, 26 and 27. JDK 24 was absent from that fixture's discovered set. |

## Tests and benchmark evidence

The source and commands are documented in [Performance baseline](PERFORMANCE_BASELINE.md) and the skip reasons are recorded in [Test strategy](TEST_STRATEGY.md).

| Run | Exact command | Result |
| --- | --- | --- |
| Baseline root | `caffeinate -u -d -i -s swift test` | 5,727 XCTest cases, 26 skipped, 0 failures. Swift Testing reported 8 passes. |
| Baseline Umbra | `caffeinate -u -d -i -s swift test --package-path Umbra` | 3,585 XCTest cases, 100 skipped, 0 failures. Swift Testing reported 42 passes. |
| First focused root | `caffeinate -u -d -i -s swift test --filter "InlayHint\|CodeVision\|LSPFakeServer\|LSPPublishedDiagnostics\|JDKConfiguration"` | 86 XCTest cases, 1 failure in the existing flattened LSP hint equality assertion. Corrected display-value equality without changing the test. |
| Focused rerun | `caffeinate -u -d -i -s swift test --filter "InlayHint\|CodeVision\|LSPFakeServer\|LSPPublishedDiagnostics\|JavaVersionDeclaration"` | 86 XCTest cases, no skips or failures in that build. |
| Integrated root milestone | `caffeinate -u -d -i -s swift test` | 5,728 XCTest cases, 26 skipped, 0 failures. Swift Testing reported 8 passes. |
| Integrated Umbra milestone | `caffeinate -u -d -i -s swift test --package-path Umbra` | 3,585 XCTest cases, 100 skipped, 3 failures. Two ordering assertions in `IDELanguageModuleTests` and one adjacency assertion in `IDEMarkdownPreviewSettingsTests` caught the extra permanent sidebar item. Inlay Hints now opens as an Editor subpage and the test assertions are unchanged. |

## Release-gate run, 2026-12-07 (branch `development`, through `388b1d3f`)

### Tests

| Run | Command | Result |
| --- | --- | --- |
| Root, full | `JAVA_HOME=<JDK 24> caffeinate -u -d -i -s swift test` | 6,549 XCTest cases, 28 skipped, 0 failures. |
| Umbra, full | `swift build --package-path Umbra --build-tests`, then `caffeinate -u -d -i -s swift test --package-path Umbra --skip-build` | 3,817 cases, 106 skipped, 1 failure; Swift Testing 42 passed. |
| Live language servers | `PENUMBRA_LIVE_LSP=1 PENUMBRA_LIVE_LSP_TOOLS=<prefix> swift test --filter LSPLiveServerTests` | Passed with clangd, gopls, rust-analyzer, typescript-language-server (needs TypeScript 5, not 7) and pyright. |
| Live JDK install | `UMBRA_LIVE_JDK_INSTALL=1 swift test --package-path Umbra --filter IDEJDKInstallerLiveTests` | Temurin 21.0.13.1+2 downloaded, verified, installed into a temporary folder in 87 s. |

The Umbra failure is `IDESQLiteSourceTests.testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult` (line 377, no parameter prompt). It fails every time, also with the editor-release and split-view commits undone. This work touches no database code. Not investigated.

### Split views and memory

`PerfHarness inlay-cycles synthetic --lines 20000 --cycles 50` (Release) opens two Metal editors on one document with hints and Code Vision, scrolls both, and closes them.

| | Before the fix | After |
| --- | --- | --- |
| Heap after 50 cycles | 485 MB, growing 9.5 MB per cycle | 8.6 MB, flat (0.007 MB per cycle) |
| Second pane showed hints | | 50 of 50, without its own provider request |

The growth was a retain cycle: `SelectionOverlayController` held its `TextInputView` strongly, so no closed editor was ever freed. It predates the inlay work. `TextViewReleaseTests` covers it. `leaks` reported nothing for it, so a clean `leaks` run is not evidence of release.

Umbra also refreshed hints with invalidation whenever it loaded a document into a pane, which would have defeated the shared cache for a new split. It now passes `reusingSharedResults: true` there.

### Time to first hint in the app

`Scripts/measure-first-hint.py` against a Release Umbra, a plain-folder Java project, warm index caches. Median of four launches (the first left out):

| File | Open request to first hint | Launch to first hint |
| --- | ---: | ---: |
| 100 lines | 0.51 s | 1.14 s |
| 2,500 lines | 0.68 s | 1.31 s |
| 25,000 lines | 2.84 s | 3.48 s |

About 0.3 s of each passes before the request that answers is made: Umbra asks for hints several times while a window and its index settle, and each ask restarts the 80 ms pause. For the 25,000-line file the rest is one provider request of about 2.4 s; what it spends that on was not profiled. A launch with no Java index cache was not measured.

The measurement found a bug in the shared result cache, now fixed. When the JDK index finished publishing just after a request had started, the invalidated request could no longer be cancelled and ran beside its replacement: 6.0 s instead of 2.8 s on the large file.

### ThreadSanitizer and the intermittent failures

| Run | Result |
| --- | --- |
| Library, TSan: shared cache, inlay hint, Code Vision, fake LSP, text view release and resolution audit tests | 171 tests, 1 skipped, 0 reports. 1 failure: `JavaResolutionAuditTests.testRapidEditsWhileSourcesChange`. |
| Umbra, TSan, three runs: host edit cost, structure refresh, heap object explorer, inlay preference tests | 20 tests each, 0 reports. Run 1 passed; run 2 failed `IDEStructureRefreshTests.testAnEditRebuildsTheTreeAfterThePause`; run 3 failed `IDEHostEditCostTests.testTypingWithTheStructureTabShowing`. |
| Same Umbra tests without TSan, three runs | 20 tests each, 0 failures. |
| `JavaResolutionAuditTests` with TSan after the fix, five runs | 16 tests each, 0 failures, 0 reports. |
| Library, full, after the fix | 6,554 tests, 28 skipped, 0 failures. |

`testRapidEditsWhileSourcesChange` had a real cause, now fixed: `JavaInspectionService.analyzeNow` returned at once when a pass for the same text was queued or running, so the caller had no result yet. In the app, a check asked for on save also sat out the 800 ms idle delay. A queued pass now runs at once and a running one is awaited; two tests failed before the change and pass after it.

The two Umbra failures each wait a fixed time for work the sanitizer slows down, and pass without it. That is the likely cause, not a proven one. `IDEHeapObjectExplorerTests` did not recur.

### Performance (Release, Metal)

- `java-inlay synthetic --samples 30` with the 16 MB parse-cache cap: warm p95 8.5 ms at 20k lines and 9.4 ms at 120k (budget 20 ms).
- Enter, added p95 over no hints and no rows, median of three runs, worst `enter_*` metric (budget 0.5 ms), before this work (`1a9b48ed`) and after:

| Lines | 180 line-start hints | Code Vision rows | Both |
| ---: | ---: | ---: | ---: |
| 20,000 | 0.37 / 0.34 | 0.30 / 0.33 | 0.52 / 0.63 |
| 120,000 | 0.35 / 0.33 | 0.75 / 0.83 | 0.99 / 1.17 |

Hints alone passed. Code Vision rows exceeded the budget at 120k lines, and did before this work.

**Fixed afterwards (`1ad97ae3`).** An edit that moved lenses refreshed the lens room of every cached line; it now looks up only the lines the edit wrote. The table above also used one lens above every method (14,211 at 120k lines), while Umbra's providers stop at 400, which the harness now does by default (`PENUMBRA_CODE_VISION_LIMIT` raises it). Worst `enter_*` added p95, median of three runs:

| Lines | 400 rows | 400 rows and 180 hints | A row above every method |
| ---: | ---: | ---: | ---: |
| 20,000 | 0.07 | 0.36 | 0.05 |
| 120,000 | 0.09 | 0.36 | 0.16 |

`CodeVisionLayoutTests` checks every loaded line's room through random edits. Root suite afterwards: 6,550 cases, 28 skipped, 0 failures. The Umbra suite was not rerun.

## Resume run, 2026-11-27 (tree at `42e05c45` plus uncommitted work, no commits)

See the [implementation plan](IMPLEMENTATION_PLAN.md) for the original scope.

Changes verified in this run: native Java reuses Umbra's existing document syntax cache (`DocumentParseCache`) for files over the memo cap, Java Code Vision batches candidate-file resolution, Metal reuses decoration geometry when lines move vertically, and LSP supports selector globs (`LSPDocumentGlob.swift`) and lazy edits on explicit acceptance.

### Test results

| Run | Command | Result |
| --- | --- | --- |
| Focused | `swift test --filter 'InlayHint\|CodeVision\|LSPFakeServer\|LSPPublishedDiagnostics\|JavaVersionDeclaration'` | 185 cases passed. |
| Root, full | `caffeinate -u -d -i -s swift test` | 5,743 XCTest cases, 25 skipped, 1 failure: `JavaResolutionAuditTests.testRapidEditsWhileSourcesChange` (line 436). Passed 3 of 3 in isolation (`--filter 'JavaResolutionAuditTests/testRapidEditsWhileSourcesChange'`). Intermittent under full-suite load; cause not established. The test and `JavaInspectionService` are not in the diff. Swift Testing: 8 passed. |
| Umbra, full | `caffeinate -u -d -i -s swift test --package-path Umbra` | 3,585 XCTest cases, 100 skipped, 1 failure: `IDEHeapObjectExplorerTests.testASecondTabFindsTheIndexAndDeleteForgetsIt` (10 s wait). Whole class passed in isolation (4 tests). Cause not established. Swift Testing: 42 passed. |
| Umbra, TSan | `swift test --package-path Umbra --sanitize=thread --build-path Umbra/.build-tsan --filter 'IDEHostEditCostTests\|IDEStructureRefreshTests'` | 10 cases, 1 failure: `IDEStructureRefreshTests.testAnEditRebuildsTheTreeAfterThePause` ("new member never showed up", 9.9 s). `IDEStructureRefreshTests` alone under TSan passed 6 of 6. No ThreadSanitizer reports in either run. Timing-sensitive under instrumentation. |
| ACP picker | isolated run (`acp.log`) | `testTodaysCursorAntigravityAndCopilotHandshakesFillThePicker` passed. |
| Whitespace | `git diff --check` | Clean. |

The three full-run failures are unexplained, not fixed. Each passed alone, and none of the three touched files is in the diff.

### Performance gates (Release, Metal, quiet machine)

Binaries: `.build/release/PerfHarness` (rebuilt, 343 s build) against `.build/release/PerfHarness-inlay-baseline`.

Native Java, `java-inlay synthetic --lines 120000 --samples 30`:

| Metric | Baseline | Rebuilt | Budget |
| --- | --- | --- | --- |
| Hints | 162 | 162 | |
| Cold | 1.441 s | 1.364 s | |
| Warm p95 | 1,432 ms | 29.2 ms | 20 ms. **Open**, 9 ms over. |
| Parses over 31 requests | 31 | 0 in memo, 1 in document cache (30 hits) | |
| Stub builds | 31 | 1 | |
| Resident delta | 400 MB | 404 MB | |
| Heap delta | 0.19 MB | 398 MB | Retained parse is now held by the document cache. Needs a decision on whether that is acceptable for a 9.25 MB file. |

Enter, `enter-session synthetic --lines N --samples 40`, 2 rounds alternating hint-off and `PENUMBRA_INLAY_HINTS=180`, all 40 logs report `metal=true`. Values are `enter_fresh_middle` p95 in ms, mean of two rounds:

| Lines | Baseline off / on / delta | Rebuilt off / on / delta | Decoration builds per Enter, on (baseline / rebuilt) |
| --- | --- | --- | --- |
| 1k | 2.623 / 3.971 / +1.349 | 2.753 / 2.942 / +0.189 | 20 / 2 |
| 5k | 2.643 / 3.902 / +1.260 | 2.576 / 2.796 / +0.220 | 20 / 2 |
| 20k | 2.707 / 3.694 / +0.987 | 2.691 / 2.980 / +0.289 | 16–20 / 2 |
| 25k | 2.583 / 3.987 / +1.404 | 2.627 / 2.841 / +0.214 | 20 / 2 |
| 120k | 2.710 / 3.762 / +1.052 | 2.676 / 2.952 / +0.276 | 16–20 / 2 |

The 0.5 ms added-p95 budget is met at every size on the rebuilt binary. Only `enter_fresh_middle` was tabulated. The logs also hold the top-of-file metric.

### Work after the first commit (`eb8e2f7b`)

- **Hint-specific javac differential test** (`Tests/PenumbraTests/JavaIntelligence/JavaInlayHintOracleTests.swift`). Eight samples (`var` from a list, size, split, entry set, optional, stream pipeline, and `for (var …)` over an array and a list). javac (JDK 24.0.2, ct.sym) prints each variable's type through a `zzProbe()` call, and the provider's type-hint label must name the same type. A sample whose type is `Object` must produce no hint. Command: `swift test --filter JavaInlayHintOracleTests`. Result: 1 test, 8 samples, 0 failures. Lambda-parameter hints, pattern variables and chain hints are not yet in the matrix.
- **LSP position encoding: decided not to negotiate.** The client sends `general: nil`, so servers must use UTF-16, and about 69 sites in `Sources/EditorIntelligenceLSP` assume UTF-16 columns. Offering UTF-8 or UTF-32 would touch all of them for a server-side speed gain only. UTF-16 stays the contract. Reopen if a server is found that refuses it.
- **Placement is not started.** A hint's room is added to the previous glyph's kerning (`LineController.swift:554`, `InlayHintLayout.swift` `localOffset >= 1`), so a hint at a line's first column and below-line hints need new typesetting room and parity work in both renderers. They remain open.

- **Native warm p95 closed.** A sample of the 120k-line run showed `_platform_memmove` as 1,353 of about 1,600 busy samples. `JavaNavigationSession.dotOffset(before:)` and `JavaExpressionTyper.receiverInfo` each copied the whole 9.25 MB source (`Array(source.utf8)`) once per call, so a viewport of calls cost O(file). Both now use the tree's own `sourceBytes` (`JavaGoToDefinition.swift`). Result: warm p95 **29.2 ms to 8.7 ms** against the 20 ms budget, 162 hints unchanged, document cache 1 parse and 30 hits. Retained heap is still about 398 MB (the cached tree and stubs), RSS delta about 395 MB. Command: `.build/release/PerfHarness java-inlay synthetic --lines 120000 --samples 30`. The change is shared with go-to-definition, so `swift test --filter Java` ran: 2,082 cases, 7 skipped, 0 failures.

- **Line-start placement implemented** (phase 1). Previously a hint at a line's first column was dropped, because a hint's room is added to the previous glyph's kerning. Now it is local offset 0. The line's first `LineFragment` carries a `leadingInset` (the chip's width), which the typesetter adds to that fragment's width, so wrapping and the content width account for it. The paint frame (`LineFragmentPaintSpec.frame`) is the text frame, shifted right by the inset, and the chip is drawn left of it (`LineInlayHint.leadingX` is `-width` at offset 0). Metal uses the frame directly. The Core Graphics view grows left by the inset and the renderer translates by it. `LineController` adds the inset in `caretX` and removes it in `closestIndex`, and a click on the chip lands at the line start (`inlayHintAnchor`). Ghost text at column 0 is unchanged. Tests: `InlayHintTests` (offset-0 local hint, caret shifts, click on the chip, wrapped line), `MetalDecorationTests.testLineStartChipSitsLeftOfTheTextFrameInBothRenderers` (Metal pill x equals the CG view's left edge). Enter benchmark on Metal, 2 rounds: +0.169 ms at 1k lines and +0.127 ms at 20k (budget 0.5 ms), 2 decoration builds, `metal=true` in all runs. The benchmark has no line-start hints, so it measures the cost of the change on lines without one. Full root suite: 5,748 cases, 25 skipped, 0 failures, including the three tests that failed intermittently in the earlier run.
  Still open for placement: below-line placement (no provider emits it; deferred by decision), no extra caret stop at the chip for arrow keys, ghost text at column 0, and a manual Metal-versus-Core-Graphics check at 1x and 2x.

- **Java hint categories, second pass.** The javac differential test (`JavaInlayHintOracleTests`) now has 16 samples and passes against JDK 24.0.2. New: implicit lambda parameters (`forEach`, `map`, two-parameter `Map.forEach`, `Comparator`), `try (var …)` resources, and `var` components of record patterns (`instanceof` and `switch`, with a primitive component). Lambda parameters already agreed with javac. Two categories were missing and are now implemented in `JavaInlayHintProvider`: `try (var lines = Files.lines(path))` (the scope model already typed it, only the collector was missing) and `Box(var items, var count)`, typed from the record's instance fields in declaration order (nested patterns resolve each record on its own). Record-pattern hints cover non-generic records only: a generic record needs the scrutinee's type arguments, so it gets no hint rather than a wrong one. Provider tests cover the nested, generic, unknown-record, written-type and option-off cases. The harness fixture now puts the file's own types in the index overlay, as the app does. Result: `swift test --filter 'Java|Inlay'` passed 2,120 cases, 7 skipped, 0 failures.
  Not in the javac matrix: generic-record patterns, generic and target-typed calls (see below).

- **Code Vision subclass and override categories.** `JavaCodeVision.Declaration` now carries an `Inheritance` (none, abstract, subclassable, overridable) in place of `isAbstract`. A class that can be extended (not `final`, `abstract`, an enum, a record or an annotation) gets `N subclasses`, and a method that subclasses can override (not `static`, `private`, `final` or a constructor, in a non-final class, or an interface `default` method) gets `N overrides`. Both appear only when the count is above zero, since most classes have none and a label on each would be noise. The existing `no implementations` label on abstract declarations is unchanged. They share the "Implementation Counts" setting rather than adding a new one. Counting uses the existing `JavaNavigationSession.implementationHits`, which also counts anonymous classes and enum constant bodies, and `JavaGoToImplementation.resolve` now accepts the already-parsed tree so a request no longer reparses the file once per declaration. Tests (`JavaCodeVisionProviderTests`, 4 new): subclasses and overrides counted, no label for leaf methods, `final`, `static` and `private` members, a class without subclasses, final classes, enums and records, an overridden interface default method, and the option switching the labels off. Cost, measured in Debug with 40 searches in one request: 44 ms without the new labels, 130 ms with them. The work is bounded by `maxSearches`, cached per declaration and index generation, and off the typing path. A Release timing was not taken, because the test target does not build in Release. `swift test --filter 'Java|CodeVision|Inlay'`: 2,139 cases, 7 skipped, 0 failures.
  A click on `subclasses` or `overrides` runs Go to Implementation at the declaration, like `implementations` (`CodeVisionRefreshController.handleClick`). `CodeVisionControllerTests` checks that these ids are handled by the editor and not forwarded to the host; it does not observe the navigation itself. LSP Code Lens is covered separately below.

- **LSP Code Lens implemented** (phase 4/5). `codeLensProvider` now maps to the `codeVision` feature, so a server's lenses reach the same above-line renderer as the Java ones. New: `LanguageServerClient.requestCodeLenses`, `resolveCodeLens` (only when the server declared `resolveProvider`, and only if it answers for the same range) and `executeCodeLensCommand`, and `LSPReadyCodeVision` (`Sources/EditorIntelligenceLSP/LSPCodeVision.swift`). Lenses are grouped by the line their range starts on, so two lenses on a line become two labels in one lens. A lens that came without its command is resolved when it is shown, at most 16 per request. A label is the first line of the command's title, trimmed to 120 characters, and an empty title makes no label. The client now advertises `textDocument.codeLens`.
  **Clicks.** `CodeVisionProviding` gained `activateCodeVisionEntry(_:atAnchor:in:)` (default: unhandled), which `RoutedCodeVision` forwards to the owning provider, and `CodeVisionRefreshController` sends `lsp:` entries through it (other ids keep their synchronous path). A `...showReferences` command opens the editor's own references at the symbol position the command carries (not at the lens line), and `...showImplementations` or `...gotoImplementation` opens Go to Implementation. Positions from before an edit are not trusted: after an edit it falls back to the lens anchor. Any other command runs on the server only if the server listed it in `executeCommandProvider`, and only when the user clicks. A command only the server's own editor extension defines is never sent, and a `workspace/applyEdit` that a command asks for is not applied.
  **App wiring.** New setting "Language Server Code Lenses" (Inlay Hints settings, `lspCodeLensEnabled`), **off by default** because each lens reserves a row. `.codeVision` was added to the TypeScript server's and the catalog's standard feature lists (a server still has to advertise `codeLensProvider`), and a server that becomes ready with lens support refreshes the open editors. Java keeps its native labels.
  Tests: `LSPFakeServerTests` (4 new, 27 total, 0 failures): lenses become code vision with one anchor per line and an unresolved lens resolved on demand, `showReferences` activation (and the stale-position fallback after an edit), a server-declared command runs on a click and an extension-defined one does not, and a server without `codeLensProvider` makes no request. Umbra: 83 related tests (`LanguageServer|Preferences|InlayHint|CodeVision|LanguageModule`) passed, 1 skipped. Full root suite (`caffeinate -u -d -i -s swift test`): 5,760 cases, 25 skipped, 0 failures. The full Umbra suite was run once at the end (see below). Not verified: the new preference has no unit test; the click path from a real lens through `navigate(.references)` was not exercised end to end; no live server was run. In particular I did not check what gopls, rust-analyzer or typescript-language-server return, and their code lenses depend on server settings (gopls ships most off).

- **javac matrix for call-site hints** (`JavaInlayHintCallOracleTests`, JDK 24.0.2). *Parameter names:* 26 call lines against one callee class with overloads. javac picks the overload, `javap -c` shows the bound `name:descriptor`, and `javap -s` pairs the descriptors with the names the sample declares in declaration order. The provider must show exactly those names, or nothing for a call listed in `knownGaps` (never other names). Samples: arity and primitive overloads (`int`, `long`, `double`, `float` widening), `String` against numeric, `Object` against `String` in either order, varargs (fixed parameters only), boxing (`Integer`, `Number`, `Object`), `byte` and `short` and `char`, instance overloads, and overloaded constructors. *Chains:* 6 chains (`Stream`, `Optional`, `StringBuilder`, `collect(Collectors.toList())`, `String.chars()`, `Map.entrySet()`), javac gives the type of every prefix, and a hint must appear exactly where the type changes and name that type. Result: both tests pass. Full root suite afterwards (`caffeinate -u -d -i -s swift test`): 5,764 cases, 25 skipped, 0 failures. The Umbra suite was not rerun.
  **What it found, and what changed.** The first run showed the provider labeled nothing on any overloaded call (it bound only a call with exactly one candidate of that name and arity), so `over(1, 2)` and `over("s", 3)` got no hints although javac resolves them. Overloads are now chosen by `JavaExpressionTyper.applicableOverloads`, the first three phases of JLS 15.12.2 that `resolveOverloads` already ran, but returning nil instead of a best guess when nothing is applicable. A call is labeled only if every argument types, none is a lambda or method reference, and exactly one overload is left; it also applies to constructors. The harder samples then found a real bug: `shape(2.5)` was labeled with the `Object` overload's name while javac binds `shape(Number)`. `JavaAssignability` accepted a primitive only for its exact box type or `Object`. It now follows JLS 5.3 (boxing then widening reference conversion, unboxing then widening primitive conversion), tested directly in `JavaTypeSystemTests`. The same function ranks completions, so that change is wider than the hints.
  **Test changed.** `testAmbiguousOverloadsGetNoHints` asserted that `Lib.over(1, 2)` and `Lib.over("s", 2)` get no hints "by a guess". Those are exactly the calls javac resolves, so it is now `testOverloadsOfOneArityAreChosenByTheArgumentTypes`, and a new test keeps the cases that cannot be chosen (an untyped argument, `null`, a lambda) unlabeled.
  **Known gap.** `null` has no type of its own, so `nullable(null)` (javac: the `String` overload) gets no hint. Cost, measured in Debug: 80 overloaded calls in one request took 19.1 ms against 14.7 ms for 80 plain calls. Still untested against javac: generic methods whose parameters involve type variables, target typing, and varargs expansion with several candidates.

- **Full Umbra suite, final state (`822d3818`).** `swift build --package-path Umbra --build-tests`, then `caffeinate -u -d -i -s swift test --package-path Umbra --skip-build`: 3,585 XCTest cases, 100 skipped, 0 failures; Swift Testing 42 passed. The counts equal the baseline, because the Umbra changes (the code-lens preference and feature lists) added no Umbra tests. `swift test --package-path Umbra` without `--skip-build` failed twice before any test ran: the build of the `mlx-swift` dependency invoked the Metal compiler at a cryptex mount path that no longer exists (`...MetalToolchain-v27.2.47.0.Crffkl`; the installed toolchain is now mounted at `...7c63vY`), and `swift build --build-tests` skipped that step and succeeded. That is a stale path cached under `Umbra/.build`, not a code failure. Touching `Umbra/Package.swift` did not clear it; deleting the stale `mlx` build state would, and was not done.

- **Second batch of features (uncommitted at the time of writing).**
  *Line start:* ghost text at column 0 now sits in the leading inset after any chip, so the text moves right like it does mid-line; `LineInlayHint.leadingX` at offset 0 is `-(width + followingWidth)` and `leadingInset` sums every offset-0 item. A chip at a line start has the same two caret stops as a mid-line one (`LayoutManager.inlayHintWidth(atLocation:)` no longer excludes the first character), and a click on the chip lands at the line start. A suggestion's first line on an **empty** line has no text fragment to draw in, so the host draws it in a second `InlineCompletionLinesView` (`inlineFirstLineView`), found with a tree lookup (`TextView.isEmptyLine(atLocation:)`) instead of reading the text. Tests: `InlayHintCaretTests` (3 caret and click), `InlayHintTests` (ghost at the start, empty-line query).
  *Linked label parts:* `InlayHintLabelPart` (a UTF-16 range of the label with a `.location(uri, range)` or an opaque `.token`), `InlayHint.parts`, `InlayHintActivation` and `InlayHintProviding.activateInlayHintPart`. LSP: `LSPRenderedInlayHint.linkedParts()` keeps a part's `location` or `command` (as a token), and a ⌘-click on a command runs it only if the server declared it (`LanguageServerClient.executeCommand(token:)`). Java: a type hint's class name is linked with a token, and the click resolves the class's source declaration (project classes only; a JDK or library class does nothing). The chip's label offset under the pointer is found with a binary search over prefix widths (`LineInlayHint.labelOffset(atTextX:)`); ⌘-click is handled at the top of `mouseDown`, before caret placement. Tests: `InlayHintCaretTests` (hit test, ⌘-click through `mouseDown`, a plain click still places the caret), `LSPFakeServerTests` (parts, commands), `JavaInlayHintProviderTests` (the Java link and its resolution).
  *Hover, VoiceOver, appearance, actions:* a chip with a tooltip, or one the provider can resolve, shows it after the tooltip delay (`EditorIntelligenceController.updateInlayHover`; not exercised end to end, only the chip lookup is tested). VoiceOver gets an "Inlay Hints" rotor (next and previous, with the search field filtering by description) and an announcement when the caret stops in front of a chip (the rotor is tested; the announcement is posted but not observed). Settings ▸ Inlay Hints ▸ Appearance gained Size (-2 to +3 points) and Background (none, faint, default, strong). New keymap actions `applyInlayHint`, `followInlayHintLink` and `toggleInlayHints` have titles, are listed in Find Action, and have no default keys (a user binds them).
  *JDK installer:* "Install Temurin N…" appears next to "Choose JDK…" when no matching JDK is installed and the declaration names no other vendor. It asks first, then downloads from `api.adoptium.net` (archive host must be `github.com`, `githubusercontent.com` or `adoptium.net`, https only, redirects included), checks the SHA-256 Adoptium publishes, unpacks into a staging folder under `~/Library/Caches/Umbra/JDKStaging`, checks that it holds `Contents/Home/bin/java` and a `release` file for the right feature version, and moves the folder into `~/Library/Java/JavaVirtualMachines` in one rename, so nothing partial is ever visible. Tests (`IDEJDKInstallerTests`, 9, offline with a fake network and a real `tar`): the happy path, a wrong checksum, an untrusted source, an untrusted redirect, three kinds of bad archive, an already installed release, a hostile version string, and the parsing of Adoptium's real response shape. **Not run against the real network** (no 200 MB download was made), and the confirmation sheet and the lens entry were not driven.
  *Javac matrix, generic cases:* 6 more overload samples (a generic `T` against a strict-phase match, a varargs overload against a fixed-arity one, `List` against `Set` parameters). All agree with javac except `Api.listy(java.util.Collections.emptyList())`, a target-typed generic call argument, which gets no hint and is listed as a known gap.
  *Deliberately not done:* below-line placement (your choice: nothing emits it); other build-file formats, module configuration and open-buffer sibling conflicts for JDK declarations (a Maven `release` is a minimum language level, not the JDK to run, so comparing it with `.sdkmanrc` would raise false conflicts, and the app-side lens has no test seam); right-to-left chip geometry (not checked); per-provider parallel publication and a shared split-view result cache (optimizations with stale-result risk, left to the performance phase).
  *Test results.* `swift test` (root): 5,783 cases, 25 skipped, 1 failure, which was mine and is fixed: `CommandPaletteControllerTests.testFindActionIDsCoversEveryBuiltInTitledAction` requires every titled action in `CommandRegistry.findActionIDs`, and the three new ones were missing. After the fix the full root suite passed: 5,783 cases, 25 skipped, 0 failures. Umbra, `swift build --package-path Umbra --build-tests` then `swift test --package-path Umbra --skip-build` (plain `swift test` still fails on the stale Metal path): 3,594 cases, 100 skipped, 0 failures; Swift Testing 42 passed.

### Performance investigation (Release, Metal, quiet machine)

- **Gates on the final code.** Native Java, 120,000 lines, 9.25 MB: warm p95 **8.9 ms** (budget 20), 162 hints, document cache 1 parse and 30 hits. Enter p95 added by 180 hints, mean of two rounds, `enter_fresh_middle` (budget 0.5 ms): 1k lines +0.170, 20k +0.265, 120k +0.199; decoration builds 2 per Enter; `metal=true` in every log.
- **Line-start hints.** `PerfHarness` now takes `PENUMBRA_INLAY_COLUMN` (default 8). Enter p95 added at column 0 against none: 1k +0.297, 20k +0.244, 120k +0.188 ms (`enter_fresh_middle`); `enter_fresh_top` +0.206, +0.172, +0.245. Mid-line hints in the same run: +0.108 to +0.176. Both stay under 0.5 ms with 2 decoration builds, so the leading inset costs about 0.03 to 0.13 ms more than a mid-line chip.
- **Where the 398 MB goes.** Measured with `malloc_zone_statistics` on the 8.8 MB file: the **syntax tree is 360 MB**, the file stubs 15.7 MB. On 40 real Java files (4.5 MB of source) a tree costs 26x its source overall (19x to 30x; the synthetic file is denser at 41x). The tree is the existing `JavaDocumentParseCache` entry the app keeps for an open document anyway; before this work every hint request built its own transient 360 MB tree, so what changed is that it is now shared and persistent, not that more is held. The hint path adds the stubs (15.7 MB, built once per tree) and a weak reference to the tree.
- **A finding that predates this work.** `DocumentParseCache` bounds itself by source bytes (32 MB) and 256 entries, but a tree costs about 26x its source, so the cap permits roughly 850 MB of trees before eviction (one document over the cap always stays). Normal use is far below that. Lowering `maxSourceBytes` to 16 MB would bound it near 420 MB at the price of re-parsing more when many large files are open; I have not changed it.
- **Cold first request, 120k lines (1.35 s unloaded).** A 3 s sample shows two one-time costs: the tree-sitter parse (the larger share) and the stub build for 120,000 methods (about a third of the busy time). Neither repeats while the text is unchanged. After an edit the cache hands back a new tree object, so the stubs of a file over the memo cap (8 MiB) are rebuilt on the next request (about 0.28 s at 120k lines); files under the cap go through `JavaParseMemo`, one parse per distinct text. Both run off the typing path.
- **Not measured:** Instruments memory cycles (open, split, switch, close), split-view and multi-module performance, time to first hint in the real app, Enter with Code Lens rows present, and the cost of the hover and rotor code.

### Gates still open

**Verification not done**
- The manual smoke checklist below: every item is unchecked. Computer-use tools were not available in the session.
- By eye, in Metal and Core Graphics at 1x and 2x: line-start chips and ghost text, the empty-line ghost overlay, linked parts and their underline, right-to-left lines, hover tooltips, Code Vision and Code Lens rows, the appearance settings. The VoiceOver announcement has not been heard.
- The JDK installer's confirmation sheet and lens entry.
- Multi-module performance, time to first hint without an index cache, Instruments traces, the cost of the hover and rotor code, and a Release timing for the Code Vision labels.
- Two Umbra tests with fixed waits can fail under ThreadSanitizer (above). The full suites were not run under it.

**Failing**
- `IDESQLiteSourceTests.testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult` (outside this feature).
- rust-analyzer returns no Code Lens for the live probe project; the cause is unknown and the test does not require one.

**Features not done**
- Below-line hint placement (a decision: nothing emits it).
- Other build-file formats, module configuration and open-buffer sibling conflicts for JDK declarations.

**Environment**
- `swift test --package-path Umbra` without `--skip-build` failed on a stale Metal toolchain path cached under `Umbra/.build`. Not rechecked.

## Files changed

- `Sources/EditorIntelligence/Inlay` and `Languages` define hint metadata, routing and strict position conversion. `Sources/EditorIntelligenceLSP` owns the protocol translation and transport extension.
- `Sources/JavaIntelligence/Inlay`, `Sources/JavaIntelligence/Discovery/JavaVersionDeclaration.swift` and `Sources/LanguageSyntax/SyntaxTree.swift` implement Java hints, readiness and version-manager parsing.
- `Sources/Penumbra/EditorIntelligenceAdapter`, `TextView/Core`, `TextView/Inlay`, `TextView/LineController`, `TextView/Metal`, `TextView/Gutter` and `Workbench/PenumbraWorkbenchEditorAdapter.swift` cover publication, drawing, interaction and split editor identity.
- `Umbra/Sources/Umbra/Intelligence`, `LanguageServers/IDELanguageServerHost.swift`, `Settings` and `Workspace/IDEWorkspace.swift` wire the providers and controls into the application.
- Deterministic tests live in `Tests/PenumbraTests`. Harness changes are in `Tools/PerfHarness/Sources`. The inlay documentation lives in this directory. The ignore-rule exception makes the requested implementation plan visible in Git status.

## Manual smoke checklist

- [ ] Open a Java file with literal arguments, an inferred local and an implicit lambda parameter. Confirm labels against compiler diagnostics in modules targeting 21, 24, 25 and 26.
- [ ] Compare Metal and Core Graphics at 1× and 2× with tabs, emoji, combining marks, mixed direction, ligatures, wrapping and collapsed folds.
- [ ] Place a chip and ghost completion at one anchor. Check hit testing, caret affinity, selections, multi-cursor, rectangular selection, clipboard and undo.
- [ ] Open two files in split editors. Scroll both panes, switch tabs during a slow request, then verify that each hint belongs to the displayed revision and workspace.
- [ ] Enable clangd in a trusted C++ project. Check hints, tooltip details, a server refresh and cancellation after a quick edit.
- [ ] Inspect Code Vision during indexing and after publication. Open Find Usages and Implementations from the visible labels.
- [ ] Open `.sdkmanrc` and `.tool-versions` with installed, missing, invalid and conflicting declarations. Choose an existing match and verify the project SDK and refreshed indexing.
- [ ] Search Settings for Inlay Hints and check the preview, an exclusion, override precedence, restore defaults, palette commands, right-click actions and VoiceOver.
- [ ] Track editor memory through repeated open, split, switch and close cycles in Instruments. Compare typing and scrolling with a slow LSP server and a large multi-module Java project.

Git history was left unchanged.
