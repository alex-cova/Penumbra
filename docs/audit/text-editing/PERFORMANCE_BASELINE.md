# Performance baseline

Taken **before any change** in this initiative, at `eb4e4ce5` plus the new `multicaret` harness command
(`Tools/PerfHarness/Sources/MultiCaretProfile.swift`, harness code only; no library code changed).
Raw outputs: `evidence/baseline-eb4e4ce5/`.

## Environment

| | |
| --- | --- |
| Hardware | Apple M1 Pro, 32 GB |
| OS | macOS 27.2.1 (Darwin 27.2.0) |
| Build | `swift build -c release --product PerfHarness`, Swift 6 mode, Xcode toolchain |
| Run | `caffeinate -u -d -i -s .build/out/Products/Release/PerfHarness …`, display on, Metal rendering enabled in the harness's `TextView` (`metal=true`), window ordered front, no other benchmark running |
| Fixture | `EnterSessionProfile.syntheticJava(lines:)`: generated Java, 20,068 lines / 552,477 bytes (and 120,008 lines / 3,305,351 bytes) |

## Method and limits

- Each measurement is the edit call plus `layoutIfNeeded()`: the main-thread work needed before the next frame.
  It is **edit latency, not input-to-visible-frame latency**, which has not been measured (it needs Metal
  presentation timing; `scroll-frames` and `metal-waits` cover part of that and were not rerun here).
- `multicaret`: one caret per line at column 0, evenly spread over the file, `--samples 9` repetitions per
  operation. **With 9 samples, p95, p99 and max are all the slowest sample**, so treat them as "worst of 9", not
  as a stable percentile. Raise `--samples` before drawing conclusions about tails.
- `malloc_growth_bytes` is the growth of `malloc_zone_statistics` size-in-use over the whole caret-count block,
  which includes undo and redo stacks and caches kept alive by the document. It is an indicator, not a leak
  measurement, and the counts are not independent because the same process runs the blocks in order.
- **10,000 carets was not measured.** At 1,000 carets one undo already takes 6.2 s and the growth looks
  superlinear, so a 10,000-caret run with undo would take hours. The harness needs an `--ops` filter so type,
  backspace and enter can be measured without undo (to be added with Phase 5); until then there is no 10,000
  number and none is extrapolated here.
- Not yet measured: 100,000- and 1,000,000-line documents, 100 MB files, a single very long line, mixed
  Unicode, typing with parsing/indexing active, memory over long sessions, `typing-session`. Existing numbers
  for large files are in `docs/PERFORMANCE_AUDIT.md` and `docs/EDITOR_PERFORMANCE_REPORT.md` and have **not**
  been reproduced in this baseline.

## Results: multi-caret edit latency, 20,068-line Java file (ms)

| Carets | Op | p50 | worst of 9 | malloc growth for the block |
| ---: | --- | ---: | ---: | ---: |
| 1 | type | 0.75 | 5.53 | 0.7 MB |
| 1 | backspace | 0.78 | 1.29 | |
| 1 | enter | 1.87 | 3.61 | |
| 1 | undo | 0.74 | 1.04 | |
| 10 | type | 1.65 | 3.45 | 1.5 MB |
| 10 | backspace | 1.96 | 2.03 | |
| 10 | enter | 11.32 | 12.10 | |
| 10 | undo | 2.78 | 3.18 | |
| 100 | type | 14.45 | 18.92 | 14.5 MB |
| 100 | backspace | 15.96 | 16.46 | |
| 100 | enter | 105.82 | 107.70 | |
| 100 | undo | 73.44 | 74.76 | |
| 1,000 | type | 337.17 | 340.19 | 144.0 MB |
| 1,000 | backspace | 341.51 | 342.80 | |
| 1,000 | enter | 1,109.20 | 1,112.19 | |
| 1,000 | undo | 6,241.05 | 6,332.88 | |

Text was restored to the original after every block (`restore=ok`).

### Reading

- Type and backspace scale **linearly** at about 0.14 ms (100 carets) to 0.34 ms (1,000 carets) per caret, i.e. each
  caret pays a full edit pipeline. That is the per-caret `replaceText` run described as D4 in `EDITOR_AUDIT.md`
  (still to be confirmed by profile, not assumed). Against the 16 ms target for 1,000 carets this is **21× over**.
- Enter is about 3× the cost of typing per caret.
- **Undo is superlinear**: 100 → 1,000 carets multiplies the caret count by 10 and the time by 85. This is
  consistent with D4/D5 (one undo action per caret, each re-applying the whole caret set), but the cause is a
  hypothesis until profiled.
- Single caret: p50 0.75 ms for typing is under the 1 ms target; the 5.5 ms worst case needs a larger sample
  (first iteration, layout warm-up?) before it can be called a regression or noise.
- Retained memory scales with caret count (about 144 KB per caret at 1,000), most likely undo records and
  per-caret state; not yet attributed.

## Results: existing `enter-session` (single caret), medians in ms unless stated

| Metric | 20,068 lines | 120,008 lines |
| --- | ---: | ---: |
| Enter, fresh, top | 1.82 | 1.93 |
| Enter, fresh, middle | 2.58 | 2.76 |
| Enter, after scrolling the file, end | 2.77 | 2.87 |
| Enter with line markers, middle | 2.84 | 3.02 |
| Scroll one page | 6.18 | 6.34 |
| Scroll step | 4.01 | 4.02 |
| Paste 5,000 lines | 13.5 | 19.0 |
| Select all occurrences | 90.3 (6,336 selections) | 1,189.3 (37,896 selections) |
| Live line handles after scroll | 573 | 574 |

Enter latency does not grow with document size (the stated performance rule holds on this path). The
select-all-occurrences cost grows with the number of selections created, which is the same many-caret path.

## Targets, and where the baseline stands

| Operation | Target | Baseline |
| --- | --- | --- |
| Single-caret edit transaction | p95 ≤ 1 ms | type p50 0.75 ms, enter p50 1.87 ms (both include layout); p95 not measurable with n=9 |
| Editing with 1,000 carets | p95 ≤ 16 ms | type p50 337 ms: **not met** |
| Main-thread synchronous typing work | p95 ≤ 4 ms | single caret met at p50; tails unmeasured |
| Full-document reconstruction during typing | zero | not re-verified here; `StringMaterializationRegressionTests` exists |

## Reproduce

```bash
swift build -c release --product PerfHarness
caffeinate -u -d -i -s .build/out/Products/Release/PerfHarness multicaret synthetic --lines 20000 --samples 9 --carets 1,10,100,1000
caffeinate -u -d -i -s .build/out/Products/Release/PerfHarness enter-session synthetic --lines 20000 --samples 15
caffeinate -u -d -i -s .build/out/Products/Release/PerfHarness enter-session synthetic --lines 120000 --samples 15
```
