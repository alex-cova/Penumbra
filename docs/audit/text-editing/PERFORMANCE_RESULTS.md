# Performance results

Release build, `PerfHarness multicaret synthetic --lines 20000 --samples 9`, same machine and method as
`PERFORMANCE_BASELINE.md`. Baseline = revision `eb4e4ce5`. All values are p50 in ms. Every row restored the text (`restore=ok`).
The 10,000-caret case has not been measured.

| Carets | Op | Baseline | Now | Change |
| --- | --- | --- | --- | --- |
| 1 | type | 0.75 | 0.77 | none |
| 100 | type | 14.45 | 6.8 | one overlay layout per batch, linear caret remap |
| 100 | enter | not recorded | 59.8 (was 105 after the undo change alone) | one structure relayout per batch |
| 100 | undo | 73 | 8.7 | one coalesced undo action |
| 1,000 | type | 337 | 70 | |
| 1,000 | backspace | 341 | 106 | |
| 1,000 | enter | 1,109 | 622 | still above the 16 ms target |
| 1,000 | undo | 6,241 | 94 | about 66x |

Not met: the 1,000-caret p95 target of 16 ms. What remains is the per-caret `replaceText` pipeline (line index,
`LayoutManager.redisplayLines`, per-edit indent computation for Enter). Fixing that needs the single-pass batched forward path
(IMPLEMENTATION_PLAN 1.3), which is not done.

Changes behind the numbers: one undo action per multi-caret edit (`TextInputView+CoalescedUndo.swift`); caret/selection overlay
layout and structure relayout held until the batch ends; `CaretShiftAccumulator` replaces the O(N²) remap; one `didChange`
notification per batch.

## Next bottleneck (profiled, not fixed)

Enter at 1,000 carets: about 60% of main-thread time is `EnterController.makeContext` → `CStyleLineIndentProvider.indent`, which
copies and lexes up to 8 KB before every caret (`EnterController.maximumScanLength`), so roughly 2 ms per caret. The remaining
share is per-caret `replaceText` and the undo replay. Reducing the scan (an incremental scan shared between nearby carets, or a
cheaper lexer) is Phase 5 work and must keep `JavaEnterHandlingTests` identical.
