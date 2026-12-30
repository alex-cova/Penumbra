# Performance baseline

`PerfHarness` built in release from `9031fdf6`, on an Apple M1 Pro (32 GB, macOS 27.3), 30 December 2026. The load average was 3.8 (1 minute) and 10 (15 minutes) when the runs started, after several builds, so treat differences under about 20% as noise.

Reproduce: `swift build -c release --product PerfHarness`, then run `.build/release/PerfHarness <scenario>`.

## Targets

| Target | Measured | Result |
|---|---|---|
| Typing P95 under 8 ms | 1 caret, 20,000 lines: p50 0.6 ms, p95 8.3 ms (15 samples, one outlier) | At the limit |
| First useful completion P95 under 50 ms | Synthetic sites: 2.6 ms. Very large file: 49 to 53 ms. End to end, warm popup: 8.6 ms | Exceeded for large files |
| Symbol navigation P95 under 100 ms | Go to definition: cold 30 to 61 ms, warm under 3 ms | Met |
| Warm local search under 100 ms | Not measured | |

## Editor

`enter-session synthetic`, median (p95):

| Operation | 20,000 lines | 120,000 lines |
|---|---|---|
| Enter at top of a fresh file | 2.0 ms (2.2) | 1.9 ms (2.2) |
| Enter in the middle | 2.4 ms (2.6) | 2.6 ms (2.8) |
| Enter with 14,000 line markers, middle | 2.5 ms (2.8) | 2.7 ms (2.8) |
| Scroll step | 4.0 ms (5.3) | 3.9 ms (5.3) |
| Scroll page | 6.1 ms (8.3) | 6.1 ms (8.5) |
| Select all occurrences | 63 ms (6,336 selections) | 297 ms (37,896 selections) |
| Paste 5,000 lines | 13.6 ms | 16.6 ms |

`docs/PERFORMANCE_RULES.md` asks for Enter under 2 ms and scroll under 6 ms. Several of these are already above that at the baseline.

`multicaret synthetic --lines 20000`, p95:

| Carets | Type | Backspace | Enter | Undo |
|---|---|---|---|---|
| 1 | 8.3 ms | 1.3 ms | 4.2 ms | 1.1 ms |
| 100 | 17 ms | 6.3 ms | 36 ms | 5.3 ms |
| 1,000 | 53 ms | 60 ms | 274 ms | 53 ms |

## Java

| Scenario | Result |
|---|---|
| `java-completion`, ten synthetic site kinds | fast and final P95 at most 2.6 ms |
| `java-completion`, very large file | member access 48 ms, lambda chain 49 ms, class name 48 ms (P95 up to 53 ms) |
| `java-completion-latency`, first popup | 21 ms cold, 8.6 ms P95 warm |
| `java-goto-definition`, 3,000 lines | cold 30 to 61 ms, warm 0.1 to 3 ms |
| `java-diagnostics latency`, 2,026 lines | syntax 7 ms, inspections 181 ms, `javac` check 417 ms |

## Not yet measured

Typing during a real Gradle sync (the window probe), memory footprint of a large project, Search Everywhere, find in files and very large build logs. Task 23 covers editor performance and memory.
