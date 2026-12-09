# Performance and memory (second pass)

## Setup

MacBook Pro (MacBookPro18,1), M1 Pro, 10 cores, 32 GB, macOS 27.2.1, Swift 6.4.2, Release build, AC power,
display kept awake. HEAD was built from `git archive` into a separate folder; the WIP from the working tree.
The machine was otherwise in normal use.

## Enter in the middle of a freshly opened file

`PerfHarness enter-session synthetic --lines N`, 6 runs per cell, 15 samples per run.

| Version | Lines | Median of run medians | Range of run p95 | (live handles, extracts) seen |
| --- | ---: | ---: | --- | --- |
| HEAD | 20,000 | 2.57 ms | 2.76 to 2.88 ms | (200,6) ×1, (246,12) ×4, (246,13) ×1 |
| WIP | 20,000 | 2.55 ms | 2.79 to 5.80 ms | (200,6) ×3, (244,12), (246,13), (249,12) |
| HEAD | 120,000 | 2.69 ms | 2.80 to 3.06 ms | (196,6) ×4, (242,12) ×2 |
| WIP | 120,000 | 2.63 ms | 2.73 to 3.15 ms | (196,6) ×1, (242,12) ×3, (242,13) ×2 |

The harness reports p90 and p95, not p99; 15 samples could not support one. The single 5.80 ms p95 is one run
and is not evidence of a tail regression.

**Conclusion: no Enter regression from the WIP is visible.** The counters are bimodal on both versions (SP-12).

## Gate (`Scripts/perf-gate.py`, 3 repeats, medians)

| Metric | HEAD | WIP |
| --- | ---: | ---: |
| Enter, walked middle, 120k | 2.71 ms | 2.78 ms |
| Scroll step, 120k | 4.18 ms | 4.19 ms |
| Scroll page, 120k | 6.15 ms | 6.16 ms |
| Select all occurrences, 20k (budget 88 ms) | 95.7 ms | 92.0 ms |
| Select all occurrences, 120k | 1.17 s | 1.16 s |
| Keystroke until observer, p95 | 0.215 ms | 0.218 ms |

All three `check` invocations exited 1: both absolute checks on the select-all budget, the paired check on that
and the two noisy counters.

## Not measured

Frame presentation on screen, app launch, project open, indexing, completion latency (including SP-14), the
diagnostics fan-out (SP-07), and memory over long sessions. No claim is made about any of them.
