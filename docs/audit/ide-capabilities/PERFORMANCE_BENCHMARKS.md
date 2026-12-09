# Performance benchmarks

Status: editor engine only. Startup, completion latency, 100 MB files, memory footprint and frame rate are not yet measured.

## Method

- Revision `2bd98d9d`; MacBookPro18,1 (10 cores, 32 GiB), macOS 27.2.1. **On battery**, low power mode off.
- `python3 Scripts/perf-gate.py run --repeats 3` (Release PerfHarness, `caffeinate`), medians. Raw: `evidence/perf/results.json`.
- Harness timings measure the editor engine in-process, not keystroke-to-pixel latency on screen.

| Scenario (ms) | 20k lines | 120k lines |
| --- | --- | --- |
| Enter, fresh, top | 1.80 | 1.89 |
| Enter, fresh, middle | 2.58 | 2.63 |
| Enter after walking, end | 2.66 | 2.80 |
| Scroll step | 4.18 | 4.18 |
| Scroll page | 6.08 | 6.14 |
| Scroll page with many selections | 7.50 | 12.89 |
| Select all occurrences | 93.9 (71.7 on repeat) | 1166 |

Keystroke until observer, p95: 0.22 ms.

## Reading

- Enter and scrolling cost the same at 6x the document size, consistent with work bounded by visible rows.
- Select all occurrences grows with document size and takes about 1.2 s at 120k lines.
- `perf-gate.py check` against `Scripts/perf-budgets.json` exited 1: 20k select-all-occurrences 93.9 ms > 87.97 ms (`evidence/perf/check.log`). A 5-repeat rerun gave 71.7 ms (`evidence/perf/results-20k-repeat.json`), so this is treated as run-to-run variance. No parent-commit comparison was made.
- The audit target "warm keystroke-to-visible-update p95 <= 8 ms" is **not established**: these numbers exclude presentation to the display.
