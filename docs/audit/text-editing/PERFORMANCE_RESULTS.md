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

## Regression check after Phases 2–4 (HEAD `5a989640` against `eb4e4ce5`)

Release builds, same machine, `PerfHarness enter-session synthetic --lines N`, baseline in a separate worktree, run one after
the other. One run per build and size: run-to-run noise was not measured, so differences under about 5% mean nothing.
p95 in ms.

| Row | 20,000 lines base / head | 120,000 lines base / head |
| --- | --- | --- |
| Enter at the top | 2.34 / 2.31 | 2.47 / 2.46 |
| Enter in the middle | 3.00 / 3.06 | 3.13 / 3.01 |
| Enter at the end | 3.06 / 2.91 | 2.97 / 3.15 |
| Enter with line markers, top | 5.33 / 4.11 | 2.73 / 2.63 |
| Enter with line markers, middle | 3.09 / 3.12 | 3.05 / 3.14 |
| Scroll step | 5.43 / 5.51 | 5.36 / 5.45 |
| Scroll a page with selections | 7.65 / 7.51 | 12.92 / 12.89 |
| Paste 5,000 lines | 15.2 / 15.0 | 18.4 / 18.3 |
| Select all occurrences (whole run) | 96.8 / 101.2 | 1,171 / 1,169 |

Enter latency is flat from 20,000 to 120,000 lines on both builds, which is the rule in `docs/PERFORMANCE_RULES.md`. The one visible
gap, "Enter with line markers, top" at 20,000 lines (5.33 against 4.11), is a first-row outlier that the 120,000-line run does not
show; it is within what one run can produce.

`multicaret synthetic --lines 20000 --samples 9` on HEAD, p50 ms, every row `restore=ok`:

| Carets | type | backspace | enter | undo |
| --- | --- | --- | --- | --- |
| 1 | 0.75 | 0.84 | 1.85 | 0.77 |
| 100 | 6.8 | 10.0 | 60.4 | 8.6 |
| 1,000 | 70.8 | 105.9 | 618 | 94.9 |

These equal the numbers above from before Phase 4. With 9 samples p95 is the maximum: the single-caret `type` row has one 8.3 ms
sample (p50 0.75), which is not a stable p95. The single-caret p95 target of 1 ms is therefore **not demonstrated**; it needs more
samples.

Not measured: the cost of indentation guides, the structural bracket highlight and drag autoscroll with `PerfHarness`. Their
work is bounded by visible rows (guides) or two syntax lookups per caret move (bracket highlight) by construction, which is a
design argument, not a measurement.
