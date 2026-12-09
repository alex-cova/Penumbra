# Performance and memory audit

Hardware is a 10-core Apple M1 Pro MacBookPro18,1, 32 GiB, macOS 27.2.1 with Swift 6.4.2/Xcode 27.2. The first editor pass and Gradle runs used local Release/optimized binaries while other audit activity was present. The machine was on AC when checked. The paired run below is the more relevant regression comparison. Benchmarks use synthetic editor content and process logs. They do not measure interaction-to-pixel latency.

## First release editor run

`python3 -I Scripts/perf-gate.py run --repeats 3 --harness .build/release/PerfHarness --out /tmp/umbra-wip-audit/editor-perf.json` completed in 233.9 s. The script records the median metric across three runs. Keystroke budget uses an approximately 8,000-line Java fixture and 30 samples per run. The p95 below is the median of the three within-run p95 values. The gate output does not expose enough individual samples to compute p99.

| Metric (ms unless noted) | 20k lines | 120k lines |
| --- | ---: | ---: |
| Fresh Enter, top, median | 2.010 | 3.186 |
| Fresh Enter, middle, median | 2.869 | 3.773 |
| Scroll step, median | 3.611 | 3.859 |
| Scroll page, median | 6.534 | 6.750 |
| Scroll page with selections, median | 8.344 | 13.474 |
| Select all occurrences, median | 106.540 | 1205.859 |

Keystroke to mutation observer p95 was **0.212 ms**, with zero synchronous highlight-line calls, drawable acquisitions before observer, or waits counted in the harness. The observer excludes frame presentation. The 8 ms warm input-to-pixel target remains unverified.

`python3 -I Scripts/perf-gate.py check /tmp/umbra-wip-audit/editor-perf.json` exited 1. Four misses compared with `Scripts/perf-budgets.json`: 120k top Enter 3.186 > 2.388 ms, middle 3.773 > 3.381 ms, 20k walked-end extracts 12 > 11, and 20k select-all 106.540 > 87.966 ms. Historical clean HEAD had 20k select-all 93.9 ms, then 71.7 ms on repeat, and 120k select-all 1166 ms. That alone does not attribute these misses to WIP. [Historical editor benchmark](../ide-capabilities/PERFORMANCE_BENCHMARKS.md)

## Gradle log buffering

The repo script builds a synthetic child-pipe load and the old console from `763fc47e`, along with current streaming code, using `swiftc -O`. The historical baseline here refers to the retained-console architecture. It is distinct from clean WIP HEAD. The workload is 255 ASCII bytes plus a newline per record. RSS is maximum resident set size reported by macOS `/usr/bin/time -l`. Single observations do not support percentiles.

| Input | Old capture elapsed | Old RSS MiB | Disk-backed stream elapsed | New RSS MiB |
| --- | ---: | ---: | ---: | ---: |
| 0 MiB | 0.015 s | 6.06 | 0.006 s | 9.02 |
| 100 MiB | 3.243 s | 212.94 | 0.470 s | 10.70 |
| 500 MiB | 16.356 s | 1013.12 | 2.102 s | 11.41 |

`python3 -I Scripts/gradle-log-benchmark.py --sizes 0 100 500` exited 1 inside the sandbox because `time` could not read `kern.clockrate`. The approved rerun completed the old and streaming rows above with byte verification, then trapped on the requested zero-byte **selection** case. The script's default selection suite starts at 1 MiB. The corrected selection command `python3 -I Scripts/gradle-log-benchmark.py --mode selection --sizes 1 100 500` exited 0 in 18.7 s. 100 and 500 MiB copies correctly refused beyond 32 MiB, all exports were byte-verified, and a 16 KiB display window decoded in 0.529–0.594 ms across depths. Full export was 0.072 s at 100 MiB and 0.365 s at 500 MiB, before byte-by-byte validation. Selection RSS was 11.97, 52.30 and 53.58 MiB respectively. These are isolated components; UI layout, retention and mixed binary/ANSI workloads are separate.

## Memory and remaining workloads

- Workspace window retention cases pass, and versioned recovery plus file-backed editor/spilled ResultStore mechanisms exist. That does not establish steady-state RSS or cleanup after dozens of sessions. Terminal and AI transcript/provider retention remain unmeasured on this WIP.
- LSP host pipe `AsyncStream<Data>.makeStream()` uses default unbounded buffering. Measure bytes queued under realistic bursts and a slow consumer. Transport correctness requires preserving message boundaries and delivery.
- Project Replace planning holds open-buffer snapshots and reads every candidate's full UTF-8 text in a detached task. It is cross-file, not on the typing path. Measure a cancelled large replace and verify I/O exits after project generation changes.
- Current cold app startup, first project open, large-project indexing, completion time to first visible result, diagnostic refresh and DB grid/terminal/agent long-session memory have no release-grade end-to-end measurements. Prior launch probes and inlay gates are scoped to their revisions and fixtures. [Core editor performance evidence](../core-editor/TEST_RESULTS.md) · [Inlay baseline](../../inlay-hints/PERFORMANCE_BASELINE.md)

## Additional measurements

| Debug workload | Samples | p50 | p95 | p99 | Observation |
| --- | ---: | ---: | ---: | ---: | --- |
| Original DB grid, 200 rows | 175 | 1.29 ms | 5.32 ms | 48.42 ms | 6 frames >16.7 ms |
| Viewport DB grid, 200 rows | 175 | 1.24 ms | 1.39 ms | 29.77 ms | 4 frames >16.7 ms; 5 placeholder frames |
| Viewport DB grid, 100,000 rows | 385 | 1.28 ms | 1.43 ms | 20.49 ms | 4 frames >16.7 ms; 5 placeholder frames |
| Workspace resize, 60 ticks | 60 | 17.88 ms | — | — | p90 20.73 ms, max 21.69 ms |
| Explorer, 2,040 rows, selection | fixture | 0.80 ms | — | — | p90 1.13 ms, max 1.18 ms |
| Explorer, 2,040 rows, width update | fixture | 6.77 ms | — | — | p90 8.12 ms, max 10.29 ms |

These are app test-host layout/scroll samples from `umbra-window-rest.log`. The DB fixture compares implementations at equal 200-row size and exercises the viewport implementation at 100,000 rows. It does not include a real driver, server query time or screen presentation. Resize produced AppKit conflicting-constraint diagnostics with redacted details and then completed.

The large-file Debug fixture labeled `520 MB` writes 520 × 22,000 copies of a 46-byte ASCII line (about 502 MiB). Open, set-state and layout took **27.37 s** and reported **828 MiB** process RSS including XCTest. The passing assertion is read-only tier with editing disabled. Neither time nor RSS is a test assertion. This demonstrates correct tier selection and expensive open behavior on this workload. To characterize production cost, compare against the clean Release app at the same file size with startup RSS subtracted and split open/read/layout spans.

## Paired clean HEAD comparison

The clean HEAD Release PerfHarness was built with `swift build -c release --product PerfHarness -j 8` in 264.1 s, exit 0. Ran the same three-repeat gate first in the clean archive (212.4 s), then in the WIP checkout (211.1 s). Both runs exited 0 and emitted 92 metrics each. A short LLDB baseline diagnostic build overlapped the early clean editor pass. Most activity was serialized. The gate compares to the recorded clean archive via `--parent`.

| Metric | Clean HEAD | WIP |
| --- | ---: | ---: |
| 120k fresh Enter, top, median | 1.923 ms | 1.857 ms |
| 120k fresh Enter, middle, median | 2.717 ms | 2.630 ms |
| 120k fresh Enter, middle, glyph extracts/Enter | 6 | 12 |
| 120k fresh Enter, middle, live line handles | 196 | 242 |
| 120k scroll page, median | 6.321 ms | 6.322 ms |
| 120k select all occurrences, median | 1172.167 ms | 1172.382 ms |
| 20k select all occurrences, median | 84.564 ms | 72.681 ms |
| Java mutation observer, median run p95 | 0.213 ms | 0.221 ms |

`python3 -I Scripts/perf-gate.py check /tmp/umbra-wip-audit/paired-wip.json --parent /tmp/umbra-wip-audit/paired-head.json` exited 1 in 0.1 s. It flagged two paired counter regressions at 120k fresh mid-file Enter. Glyph extracts doubled and live line handles rose about 23%. No timing or absolute-budget violation was reported in this comparison. Early absolute misses did not recur. The initial WIP pass had the same 242 live handles and 13 extracts at the paired hotspot. Trace which layout path loads or retains the additional handles before assigning a cause. A handle count at this checkpoint is distinct from a demonstrated memory leak. The 120k global selection stall is also present on clean HEAD. Thresholds were preserved.

## Split-editor retention

`.build/release/PerfHarness inlay-cycles synthetic --lines 20000 --cycles 50` exited 0 in 129.5 s. With two Metal editors opening, scrolling and closing the same 20k-line document per cycle, heap was 8.0 MB at first measurement, 8.6 MB near midpoint and 8.7 MB at the end. Reported growth was 0.004 MB/cycle. All 50 secondary panes displayed hints, there were 100 hint requests and 100 lens requests across the workload, and 0 of 100 editors remained alive. The historical post-fix run settled at 8.6 MB and reported 0.007 MB/cycle. This reproduces the bounded synthetic split workload. It does not cover retained workspaces, terminal or MLX sessions. [Previous split retention gate](../../inlay-hints/FINAL_VERIFICATION.md#split-views-and-memory)
