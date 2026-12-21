# Baseline and architecture

## Snapshot
- Umbra `0b04c77a` on `perf-editing-pass`. Untracked at the time: `HTTPResponseHighlighter.swift`, `IDEHTTPBenchmarkForm.swift` and `HTTPResponseHighlighterTests.swift`. Committed code uses the first, so these results are of the working tree, not of a clean checkout.
- Zed 1.35.0, extracted archive without Git metadata, GPL-3.0-or-later. Read only; no code reused.
- macOS 27.3 (26C62), Swift 6.4.4, Apple M5 Max, 64 GB.

## Architecture
`EDITOR_AUDIT.md` section 1 has the pipeline and still matches. The parts this work touches:

| Concern | Entry | State | Applied by |
|---|---|---|---|
| Selection | `TextInputView.selection`, `selectedRanges` | `MultiSelectionController`, `selectionAnchor`, `multiSelectionEnds` | `applySelectedRanges` |
| Column selection | Option-drag, Control-Shift-arrows | `BlockSelectionController` (row and x corners) | `applyMaterializedBlockSelection` |
| Vertical movement | `position(from:in:offset:)` | `LineMovementController` goal columns | `moveAllSelections`, `updateSelection` |
| Multi-caret edits | `insertTextAtAllSelections` and siblings | `CoalescedUndoRecord` | `replaceText`, once per caret, bottom-up |

Zed's counterparts: `selections_collection.rs` (ids, direction, merging), `selection.rs` (mouse, columns, occurrences), `movement.rs` (x goals), `clipboard.rs`.

## Performance baseline
Release, Metal on, 20,068-line synthetic Java. Milliseconds, p50 of 15 (5 at 10,000 carets). Raw output: `evidence/baseline-0b04c77a/`.

| Carets | Type | Backspace | Enter | Undo |
|---:|---:|---:|---:|---:|
| 1 | 0.32 | 0.35 | 0.88 | 0.33 |
| 10 | 0.62 | 0.67 | 3.60 | 0.64 |
| 100 | 4.12 | 4.79 | 33.0 | 4.48 |
| 1,000 | 45.6 | 56.4 | 344 | 48.7 |
| 10,000 | 899 | 1,129 | 5,847 | 925 |

Single caret on 120,000 lines (n=100): typing in the middle 0.42 p50, 0.47 p99; page scroll 2.68 p50. `--samples 15` makes p95 and p99 the maximum in the table above, so only p50 is compared there.

These are lower than December's (71 ms typing, 618 ms Enter at 1,000 carets). The cause was not investigated; only today's numbers are used for before/after.

## Test baseline

Debug builds of the unmodified sources, both suites run from the built bundles in parallel lanes.

| Suite | Ran | Passed | Skipped | Failed |
|---|---|---|---|---|
| Library (`Tests/PenumbraTests`), XCTest | 6,774 | 6,741 | 33 | 0 |
| Umbra (`Umbra/Tests/UmbraTests`), XCTest | 4,675 | 4,547 | 128 | 0 |
| Swift Testing, library / Umbra | 20 / 109 | 20 / 109 | 0 | 0 |

There are no existing failures to carry forward.
