# Text editing audit

Date: 2026-12-04, revision `eb4e4ce5` (branch `development`, clean tree).
Method: source reading of the editing pipeline, plus targeted spot checks. A finding marked **confirmed** was
re-read in source by the author of this document. A finding marked **from survey** comes from a read-only
code survey and still needs a failing test before it is fixed (see `IMPLEMENTATION_PLAN.md`).
Nothing here is a measurement; measurements are in `PERFORMANCE_BASELINE.md`.

## 1. Pipeline as implemented

```
NSEvent keyDown / mouse            TextInputView+MouseKeyboard.swift  (keyDown ~:294, doCommand(by:) :383-480)
IME / NSTextInputClient            TextInputView+NSTextInputClient.swift, marking in TextInputView.swift:5300-5353
        |
Keymap / KeymapDispatcher          TextView/Keymap/ (EditorActionID -> performAction, MouseKeyboard.swift ~:540-580)
        |
Selection model                    MultiSelectionController (ranges, normalization only, ~127 lines),
                                   BlockSelectionController, SemanticSelectionController, LineMovementController
        |
Edit                               TextInputView.insertText :3338 / replace :3504 -> shouldChangeText ->
                                   replaceText(in:with:) :3633 -> undo registration :3648
        |
Buffer                             TextEditHelper.replaceText (Library/TextEditHelper.swift:32-79)
                                   StringView (NSMutableString | PieceTree) + LineManager (PackedLineIndex)
        |
Change propagation                 TextChange (editor + LSP positions) -> markers/semantic/diagnostic shift,
                                   languageMode.textDidChange (tree-sitter), didChangeContent, adapter
        |
Layout                             LayoutManager.redisplayLines(withIDs:) (invalidation keyed by line ID)
        |
Render                             LinePaintBackend: CGLinePaintBackend | MetalRenderer; overlay for carets/selection
```

## 2. Text buffer

- `StringView` holds an `NSMutableString` or a `PieceTree` (`StringView.swift:20-23`). Untitled text of 256K UTF-16
  units or more switches to a piece tree; opened files are always memory-mapped piece trees.
- `PieceTree` (`PieceTree.swift:250+`): original file UTF-8 + UTF-8 add buffer, pieces in a `RedBlackTree`
  carrying UTF-8 length, UTF-16 length, line-feed counts and checkpoints. Public API is UTF-16.
  `replaceText` is delete + insert (`:507-514`). `contentSnapshot()` gives a `Sendable` windowed reader.
- `LineManager` sits on `PackedLineIndex` (64-line leaves in a red-black tree). Edits spanning more than 2,048
  lines rebuild the index (`TextEditHelper.swift:47`).
- Verdict: no evidence that a rope, piece-table or gap buffer would beat this. No structural change is proposed
  unless Phase 5 benchmarks show otherwise.
- Doc drift (**confirmed**): `Sources/Penumbra/CLAUDE.md` ("Engine internals") names `DocumentLineChildrenUpdater`,
  which exists nowhere in `Sources` or `Tests`, and describes `LineManager` as a per-line tree; it is a
  `PackedLineIndex`. `LineChangeSet` still exists. To be corrected in Phase 1.6.

## 3. Coordinate systems

| System | Unit | Where |
| --- | --- | --- |
| View, `StringView`, `PieceTree`, `NSRange` | UTF-16 code units | everywhere in `Sources/Penumbra` |
| "Byte" offsets (`ByteCount`, `ByteRange`) | UTF-16 **bytes** (2 per unit), not UTF-8 | `Library/ByteCount.swift:3-20`; this is what tree-sitter is fed |
| LSP | line + UTF-16 column; only CR, LF, CRLF end a line | `LineManager.lspLinePosition(at:)` :213, `TextView.lspTextLocation(at:)` |
| Editor line position | row + column | `LineManager.linePosition(at:)` :450 |
| Grapheme | cluster boundary | selections snap to clusters (`GraphemeBoundary.snap`); edit ranges only avoid splitting a surrogate pair (`snapToScalars`) |
| Visual column | glyph x | not modelled for vertical movement (see M2) |
| EIP adapter | `TextPosition(line, column, utf16Offset)` | `PenumbraEditorAdapter.swift:192-199`; `TextEditApplicator.position` prefers LSP line/column |

`PieceTree.bytes(in:)` converts stored UTF-8 into a freshly allocated UTF-16 buffer on every read
(`PieceTree.swift:545-558`). Whether that matters is a Phase 5 question.

## 4. Defects found

Legend: **C** confirmed by re-reading source; **S** from survey, test first.

| # | Status | Defect | Location |
| --- | --- | --- | --- |
| D1 | C (drift) / not reproduced as misbehaviour | The byte ledger `groupPayloadBytes` is not adjusted by undo, redo or a discarded redo step, so it drifts from the real stack in both directions (it can also hold entries for groups the real stack never dropped). Two designed scenarios were run; in both the mismatch happened to evict the right group, so no observable wrong eviction is established. The survey's "drops the wrong groups" is **not** confirmed. Characterization test: `UndoGroupingDefectTests.testByteCapStill…`. Low priority; the `EditTransaction` work replaces the ledger with per-group accounting. | `TimedUndoManager.swift:28-112` |
| D2 | **C, fixed by an explicit API** | The raw `beginUndoGrouping`/`endUndoGrouping` pair keeps its meaning ("ensure a group is open" / "close the open group"; about 80 call sites rely on it), so `testAnInnerGroupEndDoesNotCloseTheOuterStep` stays an expected failure that documents it. New `TimedUndoManager.performUndoStep { }` owns its group: inner begin/end calls, the idle timer and `undo()`/`redo()` cannot close it, and the two `end; begin` sites (multi-character `deleteBackward`, `registerBatchUndo`) join it instead of splitting it. `TextEditApplicator.apply(replacements:)` uses it. Tests: `testAnUndoStepSurvivesEditsThatIsolateTheirOwnStep`, `testTheIdleTimerDoesNotCloseAnExplicitStep`. Other multi-edit callers (format on save, rename, Replace All across files) can adopt it as they are touched; none was shown to split a step. | `TimedUndoManager.swift` |
| D3 | **C, fixed** | Coalescing timer started when a group opened and was never restarted: typing was cut at a fixed 1 s. Fixed in `TimedUndoManager.beginUndoGrouping` (each edit that joins an open group restarts the timer). Regression test `testTypingWithPausesShorterThanTheIntervalStaysOneStep` failed before ("ab" left after one undo) and passes now; 94 tests in the undo, multi-selection, batch-replace and line-operation suites pass. Behaviour change: continuous typing with no 1 s pause is now one undo step with no upper bound. | `TimedUndoManager.swift` |
| D4 | partly fixed | Undo is now one action per multi-caret edit and overlay/relayout/notifications run once per batch (see `PERFORMANCE_RESULTS.md`). The forward path still runs the pipeline per caret. Multi-caret edits run the full `replaceText` pipeline once per caret (parse, delegates, layout, one undo action each); N-caret undo replays N actions. | `TextInputView.swift:4020-4250` |
| D5 | **C, fixed** | `appendCaret` remapped every earlier caret per edit: O(N²). Replaced by `CaretShiftAccumulator` (linear). | `TextInputView.swift:4135-4140` |
| D6 | S | Batch overlap filter `replacedRanges.contains(where: overlaps)` is O(n²); `replaceText(in: BatchReplaceSet)` always ends in `startFullParse()`. | `TextEditHelper.swift:125`, `TextInputView.swift:3555` |
| D7 | **C, fixed** (latent) | `setState(_:addUndoAction: true)` materialized both documents, compared them and kept the whole old text as undo payload. It now finds the differing span with windowed lossless UTF-16 reads (`TextInputView.differingSpan`) and registers only that span, as one explicit undo step. Nothing in the repo calls it with `true`, so no user-visible path was affected. Tests: `SetStateUndoTests` (round trips, emoji and combining marks, retained bytes under 1 KB for a 260,000-character document, 300 random spans). | `TextInputView.swift` |
| D8 | **C, fixed** | `contentGeneration` restarted at 0 per `StringView`. Each `StringView` now starts at its own base (`counter << 32`), so tokens never collide across documents. `testTwoDocumentsNeverShareAGeneration`; `testContentGenerationIncrementsOnReplaceAndStringSetter` now asserts increments relative to the starting value (it asserted absolute 0..3). | `StringView.swift` |
| D9 | downgraded | The adapter `version` is a monotone per-adapter counter, so it is already safe against stale-result confusion. The main-thread text copy only happens for contiguous (NSMutableString) buffers, which are under 256K UTF-16 units; file-backed and large buffers use the piece-tree reader. Left unchanged. | `PenumbraEditorAdapter.swift` |
| D10 | **C, fixed** (`addCaretsToLineEnds`, new `addCaretsToLineStarts`; tests in `MultiCaretAndTabScenarioTests`) | "Add Carets to Line Ends" is bound to `addSelectionsOnEachLine`, which places carets at line **starts**; `MultiSelectionTests.testAddSelectionsOnEachLine` asserts the starts. The public doc comment says "beginning of each line". The command's title and its menu entry (`IDEEditMenu.swift:51`) promise line ends. | `TextInputView+MouseKeyboard.swift:558`, `TextInputView.swift:2990` |
| D11 | **C, fixed** (Tab indents / Shift-Tab outdents a multi-line selection) | Tab with a selection goes through `insertText` and replaces the selection instead of indenting. | `TextInputView+MouseKeyboard.swift:295, 454` |
| D12 | **C, fixed** (`TabPrecedenceTests`) | While a snippet session is active and inline ghost text is visible, ghost text takes Tab ahead of the placeholder jump. | `EditorIntelligenceController.swift:3506-3510` |
| D13 | S | Only inline completion and idle save check `isComposingText`; popup completion, formatting and other programmatic edits have no composition guard and nothing calls `discardMarkedText`. | `TextView.swift:2699`, `InlineCompletionController.swift:85` |
| D14 | **C, withdrawn** | `TextEditHelper.string(byApplying:)` has no callers in `Sources`, but `TextEditHelperTests` use it, so it is not dead; it could move to a test helper. No change. | `TextEditHelper.swift:81-84` |
| D15 | S | Selection/range shifting logic is duplicated in `appendCaret`, `TextEditApplicator.apply(replacements:)`, `InlayHintIndex`, `SemanticHighlightStore`, `DiagnosticEmphasisController` (the last three are intentional per-store, but caret shifting has two copies with different rules). | see locations |
| D16 | **C, fixed for the shuffle at `:109`** (seeded `FuzzRandom`); the BMP-only 24-31 character fuzz documents are unchanged. | `PieceTreeTests` line ~109 uses an unseeded RNG; the seeded fuzz uses 24-31 character BMP-only documents. | `PieceTreeTests.swift:109,156` |

Checked and **not** a defect: matching-bracket navigation. `goToMatchingBracket` passes an `isStructural` check
into `BracketNavigation.target` (`TextInputView.swift:3087-3105`), consistent with CE-05. The visual match
highlight (`BracketMatchingController`) remains text-only (CE-05 says so).

## 5. Missing capabilities (from survey; each needs a probe test to be recorded as Missing in the matrix)

Status as of this revision. **Done:** M1 Page Up/Down (caret moves one viewport and scrolls; wrapped lines land on the
first fragment). M2 goal column for up/down (kept per caret as a UTF-16 column in the line fragment, so tabs and wide
glyphs are not yet x-aligned; Shift and several carets work). M5 split selection into lines, carets at line starts and
ends, select previous occurrence. M6 copy/cut whole line with no selection, with a line-copy marker so paste inserts
above the caret's line. **Corrected from the survey:** sort lines ascending/descending and transpose characters already
existed (`LineSortService`, `TextInputView+KillAndTranspose`); Reverse Lines added. **Still missing:** M3 camel-hump
navigation exists but Umbra never enables it. M4 select inside quotes/brackets. M7 shuffle lines, transpose words,
unwrap, reflow paragraph. M8 `//` comment and Markdown list/quote continuation on Enter. M9 Indentation guides.
M10 Find bar: whole word, in selection, select all matches as carets, history (engine already has whole word).
M11 Drag-selection autoscroll. M12 Per-language overrides beyond Smart Keys. M13 Runtime shortcut-conflict
detection and command-ID validation in `keybindings.json` (conflict tests exist, but only in the test suite).

## 6. Concurrency and versioning

- `contentGeneration` (per `StringView`) is the stale-result token for folding, inlay hints, navigation results,
  tree-sitter sync and most `EditorIntelligenceController` apply paths. Separate counters: `syntaxParseGeneration`,
  `CodeFoldingManager.generation`, `completionGeneration`. See D8, D9.
- Background parses read through `StringView.bytes(in:)` under the `StringView` lock (documented rule in
  `Sources/Penumbra/CLAUDE.md`); `StringViewTests.testConcurrentByteReadsDuringEditsAndComposedCharacterQueries`
  guards it.

## 7. Rendering and input (observations, unverified visually)

- Both backends implement `LinePaintBackend`; Metal is the default and is switched off under XCTest
  (`MetalActivation.swift:23-41`), so **automated tests exercise CoreGraphics only**, except the pixel tests that
  drive Metal explicitly (`MetalPresentedPixelTestHelpers`). Backend parity of caret/selection geometry is
  therefore not currently asserted.
- Caret blink is a Core Animation opacity animation (`CaretAnimation.swift:19-40`), independent of main-thread load.
- No indentation guides exist (CE-18).
- `NSTextInputClient` is implemented; marked text is written into the buffer (`imeMarkedRange`), with a
  multi-caret path (`MultiCaretMarkedTextTests`). No real IME has been exercised by tests; see
  `MANUAL_VERIFICATION.md` (to be written in Phase 4).

## 8. Existing test infrastructure worth reusing

`Tests/PenumbraTests/Helpers/TextViewTestHelpers.swift` (`makeFocusedTextView`, `keyEvent`, `send`), about 24
suites already synthesize `NSEvent`s, and six suites each carry their own `|` caret-marker parser
(`StartNewLineTests`, `SmartCharacterPairTests`, `JavaEnterHandlingTests`, `ClosingBraceOnEnterTests`,
`TagAutoCloserTests`, `JavaCompletionControllerTests`).

## Defects found during Phase 4

**D17 — matching-bracket highlight never worked on a document opened with `setState` (fixed).**
`BracketMatchingController` kept the `StringView` it was created with; `TextInputView` forwarded the new one to every
other controller on `setState` but not to this one (`TextInputView.swift`, the list that ends with
`occurrenceHighlightController.stringView`). Every document Umbra opens goes through `setState`, so the highlight read an
empty buffer and drew nothing. Found by writing the structural-highlight tests, whose plain-code case failed first.

**D18 — the partner search was inverted (fixed).** Forward, it returned the next *opening* bracket (caret after the `(`
in `f(a, (b))` marked column 5, not 8); in reverse it started on the caret's own bracket. Hidden by D17. Rewritten as
depth counting. The highlight is also structural now: a bracket inside a string or comment is not the partner of a code
bracket (plain scan first; a second scan skipping non-code brackets runs only when the plain partner is not code).
Regression tests: `StructuralBracketHighlightTests` (8).

Follow-up: `SetStateControllerProbeTests` exercises seven controllers that read the text on their own (occurrence highlight,
word selection, vertical movement, Enter indent, comment toggle, bracket highlight, find) on a view opened through
`setState`. All pass, so the bracket controller was the only miss among those; the list is not exhaustive.

Not verified in the running app.

## Defects found while writing the differential scenarios (Phase 6)

**D19 — Outdent ignored a line indented by less than one unit (fixed).** With a 4-space indent, ⇧Tab on `  a` (2 spaces) did
nothing; IntelliJ's Unindent removes what is there, up to one level. `IndentController.shiftLeft` now removes a full unit, a
single tab, or up to one unit of spaces. Test: `DifferentialScenarioTests.testOutdentAPartiallyIndentedLineRemovesWhatIsThere`.

**D20 — Undo after Option+Delete left the deleted word selected (fixed).** `deleteWord` selected the word and called
`deleteBackward`, so the "selection before the edit" that undo restores was the word, not the caret. Undo now puts the caret
back (`deleteUndoSelectionOverride`). Test: `testDeleteToPreviousWordStart`, `testDeleteToNextWordEnd`.

Other mismatches between my first expectations and Umbra turned out to be my mistakes, not defects: Delete Line keeps the caret
column on the line that moves up; Join Lines leaves the caret at the last join; Toggle Comment keeps the selection on the same
text; Toggle Case cycles lower → UPPER → Title by design.
