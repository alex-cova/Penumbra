# Code hygiene and simplification

- **Starting commit:** `deef0de`
- **Branch:** `claude/project-thread-ijh197`, local commits only, not pushed
- **State:** complete. A macOS build and test run is still needed before merging.

## Result

About 1,200 fewer lines overall (220 files, +600 −1,820, before this report), with no intended change in behaviour apart from the two listed under "Behaviour that changed". Line count was not a goal; it describes what deletion left.

| Area | Added | Removed |
|---|---:|---:|
| JavaIntelligence | about 385 | about 783 |
| Penumbra (editor engine) | 0 | 244 |
| Umbra (app) | 0 | 236 |
| SwiftIntelligence | 31 | 194 |
| AgentKit, AgentKitMLX | 59 | 182 |
| DatabaseKit | 20 | 56 |
| TypeScript, Spring, EditorIntelligence, others | about 58 | about 77 |
| Developer notes | 27 | 29 |
| Tests (renames and one import) | 20 | 19 |

**What is and is not verified**

| Code | Checked how |
|---|---|
| JavaIntelligence, SwiftIntelligence, SpringIntelligence, TypeScriptIntelligence, EditorIntelligence, GitIntelligence, AgentKit | Compiled and tested on Linux, with stand-ins for a few Apple modules |
| DatabaseKit | Compiled and tested on Linux, with stand-ins for `SQLite3` and `DispatchSerialQueue`. Tests that need a live server were skipped |
| Penumbra, Umbra, AgentKitMLX | **Not compiled.** Edited Penumbra and Umbra files pass `swiftc -parse`; the evidence for each deletion is a text search |
| Anything on screen | Not seen. No Mac was available |

## Scope

Isolated utilities, internal helpers, backend modules nobody else owned, documentation and obsolete code. Problems in files owned by other threads are listed below and were not edited.

The root package's products (`Penumbra`, `EditorIntelligence`, `JavaIntelligence` and so on) can be linked by other apps, so their unused **public** API was kept and reported. AgentKit, AgentKitMLX and DatabaseKit are linked only inside this repository, so unused public code there was removed.

## Findings and root causes

The codebase was already tidy: no TODO or FIXME markers, no commented-out code, and the leftover `print` calls in Penumbra are all inside `#if DEBUG`. What remained had four causes:

1. **Superseded code left behind.** Helpers survived after their last caller moved to something newer, such as the red-black tree iterator and the old line-fragment queries.
2. **Copy instead of share between language libraries.** Java and Swift each had their own minimal-edit diff, path glob and document helpers.
3. **Signatures that outlived their bodies.** Parameters and stored properties were still passed around but never read.
4. **Notes that drifted.** Developer notes named types that had moved, and audit files that were never committed.

## Changes

| Commit | What |
|---|---|
| `2f64582` | Remove library code nothing calls |
| `7059fad` | Correct type and file names in 11 `CLAUDE.md` files |
| `5da1e8b` | Share copied helpers: `MinimalTextEdits`, `PathGlob`, `Document.materialized`, syntax-node helpers, one stop-check behind both stop policies |
| `c0c5410` | Drop parameters and stored values nothing reads |
| `fb68360` | Remove app and editor-engine code nothing calls |
| `b66721d` | One lowercased-header helper instead of four; `JavaTestRunScope.taskPath` instead of two copies; remove links to missing audit files |
| `84059df` | Remove a stale iOS line from `Sources/Penumbra/CLAUDE.md` |

`84059df` matters beyond tidiness: that line made `Scripts/check-ios-carryover.sh` fail on the starting commit, and `editor-ci.yml` runs that script. It passes now.

`git diff --stat deef0de..HEAD` gives the full file list.

### Behaviour that changed

- A Java document that is materialized from an elided snapshot now keeps its formatting style. The old copy dropped it.
- Resolving a Java field context no longer builds a source stub that was then thrown away.

## Tests

| Run | Result |
|---|---|
| Libraries, starting commit | 3,737 tests, 98 failing, 4 classes crashed or timed out |
| Libraries, final code | 3,734 tests counted, 99 failing, 6 classes crashed or timed out |

The 98 starting failures come from running on Linux. The differences in the last run:

- **Three slow classes hit the time limit** (`JavaLambdaInferenceOracleTests`, `SwiftRefactoringRepositoryTests`, `SwiftInspectionRepositoryTests`), which is also why the total is 3 lower. Rerun with a longer limit, all three pass.
- **`JavaScopeTreeTests.testLargeFileBuildsQuickly`** allows 1.0 s. It took 0.49 s at the start and 0.63 s after commit 4, then 1.0 to 1.6 s in the last run. That file did not change in between, and the container had resumed on a slower machine (another unchanged test went from 118 s to 357 s). I read this as machine speed, but confirm it on a Mac.
- **`JavaGeneratedSourcesTests.testGeneratedRootStampMovesForEveryKindOfChange`** is intermittent. It also failed on the starting commit, and failed 1 of 5 repeats here.

Three classes crash on Linux before and after, so they give no coverage: `JavaInstrumentationRealJDKTests`, `JavaReceiverFidelityTests`, `SpringConfigTests`.

After the full run, one more unused private function was removed from `JavaDataFlowAnalyzer`. The build and the 22 related tests I selected pass.

**DatabaseKit:** 285 tests ran (server tests skip themselves), 284 pass. `aWALDatabaseInAReadOnlyFolderOpensImmutableAndSaysSo` fails as root, because root ignores read-only folders, and passes as a normal user. `closingWhileAnInterruptIsInFlightNeverTouchesAFreedHandle`, which CI already skips, was left out: its suite hung in 5 of 8 runs on the starting commit and 6 of 8 on this branch. `LiveBaselineTests.swift` needs macOS calls and was left out.

Three test files changed, only for renamed helpers and one import. No test was removed or weakened.

`check-process-spawning`, `check-design-tokens`, `check-modal-alerts` and `check-ios-carryover` pass. `check-lint` could not run here.

No speed measurements were made; nothing here was meant to change speed.

## Integration risks

- **Build Umbra and Penumbra first.** A deletion the text search got wrong would show up as a compile error.
- **Merging:** a trial merge with each of the eight other branches available on 24 December had no conflicts, and none of their added Swift lines use a name removed here. The performance-memory branch was not available, so check it. It is the most likely to overlap, in `JavaIntelligence`.
- Overlapping files so far are four notes: `Umbra/CLAUDE.md` and the `CLAUDE.md` files in `Agent`, `Agent/AIMode` and `Git`.
- `SwiftPathGlob` is gone; use `PathGlob`. `JavaPathGlob` still works as an alias.

## Remaining issues, for the owners

### Possible bugs

- **Reliability:** `IDELocalHistoryRecorder.recordDeleted` is never called, although a comment says it records deletions. Deleted files may be missing from local history. Kept in place.
- **Text editing / product:** `MarkdownPreviewController.languageDidChange` was never called and has been removed. An open preview may therefore not refresh when the buffer's language changes, as before. Check on a Mac.
- **Java:** three arguments are accepted and ignored: `includeTests` in `JavaCoverageScope.scope`, and `indexPaths` in `setSourceSetClasspath` for call hierarchy and for find usages. Callers may expect them to work.

### Unused code in files others own

- **Performance:** `isEmpty`/`count` in the inheritor and member indexes, `ZipArchiveCache.removeAll`, `JavaParseMemo.hitRate`, `JavaIndex.allSourceCount`, `MetalColor.premultipliedSRGB`, `GlyphRunExtractor.perFrameRasterLimit`, `FileMapping.discardPages`, `PackedLineIndex.registeredHandleCount`, `LineChangeSet.markSyntaxChanged`, `LineController.markColorsStale`. Benchmark code ships in the libraries (`JavaStubReuseBenchmark`, `JavaParseMemoBenchmark`, `IndexingParseBenchmark`).
- **Text editing:** `viewHierarchyContainsCaret`, `moveAllSelectionsByCharacter`, `editMenuControllerShouldReplaceText`, `isMultiCaretMode`, `isMultiRangeSelectionMode`, `findPanelModeDidChange`.
- **Reliability:** `IDERecoveryJournal.forgetWritten`, `IDEMCPServerController.stopNow`, `IDEProjectModel.restoreRoot`.
- **In files other branches changed:** `KeymapDispatcher.hasPendingChord`, `IDEHTTPSupport.jsonHit`, `hideHexViewer`, `IDESwiftRunProvider.launchSettingsKey`, `IDEProblemsStore.setCompilerDiagnostics`, `IDETerminalPanel.loginExecName`, `IDEProfilerController.deleteRecentProfile`, `IDEPreferences.effectiveTerminalFont`, `IDEWorkspace.cancelGradleSync`.

### Duplicates left alone

- `TextInputView.boundPairs`, four copies (text editing).
- `JavaRoleIndex` and `JavaNameIndex` are close to identical in several methods (performance).
- App views: `isScrolledToBottom` ×4, clipboard copy ×8, dialog `dismiss` ×6, and `compose` in the two agent command tools. Worth sharing once the app can be compiled.
- `scope(for:)` in the Java providers is three lines each. Sharing it would need a new type, so it stays.

### Large files

`TextInputView.swift` (6,595 lines), `IDEAgentConversation.swift` (4,624), `EditorIntelligenceController.swift` (4,445) and `IDEAuditProbe.swift` (4,103). Splitting them is an architecture decision and was out of scope. `IDEAuditProbe` is audit tooling inside the app target and is the easiest to move.

### Public API with no caller in this repository

Kept because other apps may use it: `LSPRenameProvider`, `PollingFileSystemWatcher`, `SemanticTokenHighlightProvider`, `TextContent`, `UniformByteSource`, `setIndentUnit`, `setReadOnlyRoots`, `removeAllOverlays`, `gcPhasePause`, several iOS-era EditorKit types, and a few smaller members. Decide before the next major version.

## Checks to do on a Mac

1. Build both packages and run both test suites.
2. Open a file with syntax highlighting, folding and a Markdown preview.
3. Open the Git workspace, the photo editor, a database table edit and a profile.
