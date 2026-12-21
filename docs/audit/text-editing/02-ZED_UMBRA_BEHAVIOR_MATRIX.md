# Zed / Umbra behaviour matrix

Umbra at `0b04c77a`; Zed 1.35.0 source archive (no Git metadata) at `~/Downloads/zed-main`. Every Zed statement here is
**source-only**: read from code or its tests, not observed running. Umbra statements are from source until a test is named in
`07-FINAL_VERIFICATION.md`. Rows the December audit already covers and that did not change are in `PARITY_MATRIX.md`.

Zed paths are under `crates/editor/src/`; Umbra paths under `Sources/Penumbra/TextView/`.

| # | Interaction | Zed | Umbra at baseline | Class | Design |
|---|---|---|---|---|---|
| G1 | Active selection after a multi-caret edit | Selections keep ids; the newest stays active (`selections_collection.rs`) | Type, Enter, delete, line operations reapply with primary index 0 (`TextInputView.insertTextAtAllSelections` and others) | buggy | Pass the primary through every edit; resolve it by position after normalizing |
| G2 | Primary index after normalizing | Not index based | `setSelections` sorts and merges, then uses the index given for the unsorted input | buggy | Resolve the index against the input, then find the result holding it |
| G3 | Direction of each selection | `Selection.reversed` | `multiSelectionEnds` remembers ends after a multi-caret extend only; everything else reads as forward | partial | Direction stored beside each range |
| G4 | Touching, non-empty selections | Kept apart: `should_merge` needs an overlap, a shared start, or a caret on a boundary | Merged by `MultiSelectionController.normalize`; `aaa` select-all gives one range | buggy | Keep apart; merge a caret on a boundary, as Zed does |
| G5 | Add next occurrence at end of file | Continues from the start until every match is taken (`select_next_match_internal`) | Stops | missing | Wrap once; same for previous and skip |
| G6 | Active selection after adding an occurrence | The added one, and it is scrolled into view | The first (next); the added one (previous) | partial | Added one is primary |
| G7 | Which occurrence Skip replaces | The newest | The lowest in the file | partial | The primary (last added) |
| G8 | Modifier-click on an existing caret | Removes it unless it is the only one (`begin_selection`, `point_to_delete`) | Nothing happens | missing | Toggle |
| G9 | Drag after double / triple click | Extends by word / line and keeps the first word or line (`SelectMode`) | Extends by character | missing | Word and line granularity |
| G10 | Up / Down goal | x position (`SelectionGoal::HorizontalPosition`) | UTF-16 column in the line fragment | partial | x position |
| G11 | Column drag geometry | x range in pixels, one range per buffer line (`select_columns`) | x range, one range per line | equivalent | – |
| G12 | Column drag over folded rows | Works on display rows, so hidden lines are never in it | Carets of hidden rows are moved to the end of the fold's header line, so a column delete also removes the header's last character | buggy (edits text outside the column) | Skip hidden rows |
| G13 | Column drag on rows too short to reach it | If any row has width, empty rows are dropped | Leaves a caret at the end of each short row | intentional difference? | Follow Zed for mouse drags; see `04` |
| G14 | Column drag direction | `reversed` when the head is left of the tail | Lost | partial | From G3 |
| G15 | Drag autoscroll | Both axes (`scroll_delta`) | Vertical | partial | Add horizontal |
| G16 | Several selections on the clipboard | Length of each piece kept with the text (`ClipboardSelection`) | Clipboard split at line breaks and counted | buggy when a piece holds a line break | Piece lengths on the pasteboard |
| G17 | Typing past a short line's end in a column | No padding: columns clip to the line | Same | equivalent | No virtual space |
| G18 | 1,000 carets | One `buffer.edit` with all edits | Full `replaceText` per caret | partial | Batch |
| G19 | Page Up/Down, Smart Home, word stops, pairs, Enter, undo grouping | – | Implemented and tested in December | verified existing | – |
| G20 | IME with several carets | – | `MultiCaretMarkedTextTests`, simulated only | unverified | Manual check |

## Exact cases

`|` caret, `«…»` selection, `^` marks the active one.

- **G1** `a|\nb|^` type `x` → `ax|\nbx|^`. Baseline makes the first caret active. Undo restores `a|\nb|^`.
- **G4** `«a»aa`, Select All Occurrences → `«a»«a»«a»`; typing `b` → `b|b|b|`. Baseline: `«aaa»` → `b|`.
- **G5** `foo «foo» foo`, add next three times → third match, then the first, then no change.
- **G12** Rows 2–4 folded, column drag from row 1 to row 6 → ranges on rows 1, 5 and 6 only (row 1 is the fold header).
- **G16** Copy `«a\nb»` and `«c»`, paste at two carets → `a\nb` at the first, `c` at the second. Baseline pastes everything at both.
