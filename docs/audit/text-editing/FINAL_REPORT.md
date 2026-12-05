# Final report: core text editing

HEAD `280b46c7` on `development`, 26 commits over `eb4e4ce5`: 34 source files (+1,705/−122) and 31 test files (+2,038/−6).
Everything below is limited to what was run. IntelliJ and Zed were never run; I have never seen an IME, VoiceOver or the
running app drive any of the new behaviour.

## 1. What was wrong with Umbra's editing experience?
The engine under it was sound (piece tree, packed line index, incremental layout), so this was repair and completion, not a rewrite.
- **Undo was unreliable:** an inner `endUndoGrouping` split an outer step (D2); typing was cut into fixed ~1 s steps (D3); every caret of a multi-caret edit registered its own undo action, so undoing 1,000 carets took 6.2 s (D4); `setState` stored the whole document as undo payload (D7).
- **Multi-caret editing ran the full edit pipeline per caret** with an O(N²) caret remap, and "Add Carets to Line Ends" put the carets at line starts, with a test asserting the wrong behaviour (D10).
- **Tab with a selection replaced it** instead of indenting (D11).
- **A stale-result token (`contentGeneration`) restarted at 0 for every document** (D8).
- **The matching-bracket highlight never worked** on any document opened through `setState`, and its search was inverted (D17, D18). Found late, by writing a test.
- **Missing:** Page Up/Down, a goal column, select previous occurrence, split selection, whole-line copy and cut, select inside brackets, unwrap, Enter continuation of comments and Markdown, smart Backspace, paste re-indent, indentation guides, drag autoscroll, runtime validation of `keybindings.json`, any guard against programmatic edits during IME composition.
- Smaller: outdent ignored partial indents (D19), undo after word delete left the word selected (D20), a documentation page described a data structure that no longer existed.
Twenty defects are numbered in `EDITOR_AUDIT.md`, each with its status; D1 (undo byte accounting drift) is characterized, not fixed.

## 2. What was implemented or corrected?
All of the above except D1, plus the 115-command reference generated from the code. Commands added: Reverse Lines, Select Previous Occurrence, Split Selection into Lines, Select Inside Brackets or Quotes, Unwrap. Behaviour added or fixed is specified in `EDITING_BEHAVIOR_SPEC.md`; the parity status is in `PARITY_MATRIX.md`.

## 3. What architectural changes were justified?
Seven, each tied to a measurement or a failing test: coalesced multi-caret undo, `performUndoStep`, a restarting idle timer, per-`StringView` generations, diff-only `setState` undo, batched overlay/structure relayout, and one shared rectangle set for indentation guides in both paint backends. `ARCHITECTURE.md` has the table. The buffer, line index, tree-sitter and paint backends were not touched. The larger change, a single-pass batched forward path for N carets, was **not** done (see 7).

## 4. How much faster is Umbra?
Release build, 20,068-line Java file, same machine, p50 in ms (`PERFORMANCE_RESULTS.md`):

| Operation | Before | After |
| --- | --- | --- |
| 1 caret, type / enter | 0.75 / 1.87 | 0.75 / 1.85 (unchanged) |
| 100 carets, type | 14.5 | 6.8 |
| 100 carets, undo | 73 | 8.7 |
| 100 carets, enter | 106 | 60 |
| 1,000 carets, type | 337 | 71 |
| 1,000 carets, undo | 6,241 | 95 |
| 1,000 carets, enter | 1,109 | 618 |

Single-caret editing, scrolling and paste were not faster and did not get slower (Enter, scroll step, page scroll and a 5,000-line paste within about 5% on 20,000 and 120,000 lines, one run each). Enter latency stays flat from 20,000 to 120,000 lines. **Not met:** 1,000 carets at p95 16 ms (type is 71 ms); the single-caret p95 ≤ 1 ms target is not demonstrated, because with 9 samples p95 is the maximum and one sample was 8.3 ms. 10,000 carets and the cost of guides, bracket highlight and autoscroll were not measured.

## 5. How much memory does it consume?
Only what the harness reports: malloc bytes in use. Growth over the whole multi-caret block (including undo stacks): 1 caret 0.7 MB, 100 carets 14.5 → 7.6 MB, 1,000 carets 144 → 76 MB. After scrolling a whole file the editor holds about 570–810 live line handles on both 20,000 and 120,000 lines, with 39 MB and 142 MB malloc in use. **Not measured:** resident size, 100 MB files, a 1M-line file, a long session, undo-stack growth over many edits (D1 means the byte cap can drift).

## 6. Which IntelliJ and Zed capabilities are now supported?
From their documentation, not a live comparison: multi-caret typing, delete and undo as one step; add/skip/select-previous occurrence; split selection into lines; carets at line ends; page movement; goal column (character-based); duplicate, delete, join, move, sort, reverse, select line; whole-line copy/cut with line paste; toggle case (a three-state cycle); select inside brackets/quotes; unwrap; Tab/⇧Tab on selections; smart Backspace to the indent stop; Enter continuing `//`/`#`/`--` comments and Markdown lists, checkboxes and quotes; paste re-indent; indentation guides; structural bracket highlight; drag autoscroll; keybinding validation. Each has at least one test; `PARITY_MATRIX.md` lists the test per row.

## 7. Which capabilities remain incomplete?
`KNOWN_LIMITATIONS.md` is the full list. Main items: the 1,000-caret target; x-based goal column; transpose words, shuffle and reflow lines; paste as plain text; rectangular paste; per-caret clipboard pieces; renumbering of Markdown lists; active-scope guide highlight; Core Graphics/Metal pixel-parity tests; a place in the UI to show `keybindings.json` problems (the guides, paste re-indent and continuation now have settings switches); a retry for edits refused during composition.

## 8. What regressions were discovered?
- Caused by this work and fixed: `WorkbenchSaveTests.testEditingBackgroundBufferDuringSaveLeavesNewEditUnsaved` hardcoded content generation 0 and failed once generations became per-document (test adapted to capture the starting generation); the same change touched `DocumentWriterTests` (assertions made relative to the start) and `PieceTreeTests` (seeded shuffle).
- Not caused by it: `IDESQLiteSourceTests.testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult` fails identically on `eb4e4ce5`. `JavaResolutionAuditTests.testRapidEditsWhileSourcesChange` failed once in one full run (suspected load-dependent timing, passed 6 of 6 alone, passed in the final run; I did not prove the cause).
- Early in the work I wrongly described 4 failures from a full run as expected; they were real. After that I judged runs by exit code and named failures only.

## 9. What was actually tested?
Final runs on `280b46c7`, display on:
- Library: **6,526 tests, 27 skipped, 0 failures, exit 0** (1,060 s).
- Umbra: **3,791 tests, 102 skipped, 1 failure** (the SQLite test above), exit 1 (746 s).
- Fuzz oracle: 1,000 seeds × 80 steps against a reference model, clean (89 s).
- About 136 scenario assertions, each with an undo/redo round trip where it edits; tests for every numbered defect; a probe of seven controllers after `setState`; a generated command reference with a freshness test.
- Benchmarks: `PerfHarness` release runs on the original commit and HEAD.
Not tested: any input method, dead keys, VoiceOver, 120 Hz, real mouse drags, pixel output, or the running app (`MANUAL_VERIFICATION.md`, 21 items, all Unverified). No existing test was deleted, skipped or loosened.

## 10. Is Umbra ready to provide a professional-grade text editing experience?
Not demonstrated. The evidence supports this: the core editing paths are correct against a randomized reference model, undo is sound and fast at realistic caret counts, single-caret latency is about 1–3 ms and flat with file size, and the common IntelliJ/Zed editing commands now exist and are tested. It does not support more. Nobody has used these changes in the running app, input methods and VoiceOver are unchecked, the 1,000-caret target is missed by 4×, several conveniences have no setting, and I have no live comparison against either editor. A fair statement is: the engine is now a solid base and the command set is broad; calling it professional-grade needs the 21 manual checks run by a person and a few days of real use.
