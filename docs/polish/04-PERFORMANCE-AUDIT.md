# Performance and memory

Release builds, M5 Max, macOS 27.3, 2026-12-23. "Start" is commit `776866ea`, "change" is the working tree. Both ran in the same session,
the change first; an earlier session, on an earlier state of the change, ran them the other way round with the same outcome.

## Editing (medians, ms)
| Measure | Budget | Start, 3 runs | Change, 3 runs |
|---|---:|---|---|
| Enter, middle of 20,000 lines | 2 | 1.049 / 1.083 / 1.069 | 1.070 / 1.046 / 1.057 |
| Enter, end, after scrolling the file | 2 | 1.044 / 1.046 / 1.064 | 1.029 / 1.044 / 1.067 |
| Scroll one page | 6 | 2.960 / 2.983 / 2.964 | 2.989 / 2.919 / 2.983 |
| Scroll one page, p95 | | 5.71 / 4.65 / 4.71 | 4.55 / 4.71 / 4.73 |
| Keystroke until observers ran, p95 | 4 | 0.219 / 0.265 / 0.268 | 0.237 / 0.222 / 0.218 |

One run each: 120,000 lines Enter 1.073 → 1.107, page 3.013 → 2.997, memory 136 → 137 MB; typing with 100 carets 1.84 → 1.86;
scroll-frame p95 8.2 → 8.5; Java inspections of 10,000 lines 491 → 495 ms. Enter p95 is taken from 15 samples, so one slow sample
sets it (2.77 at the start, 2.68 with the change, 1.1 to 1.2 otherwise). p99 is not reported for the same reason.

**Result:** no measurable change in editing speed, everything within budget. F-01 (over budget on 10 December) does not reproduce on this Mac.

## Soak (F-21 to F-23)
The `polish-soak` probe scenario: 40 generated Java files of 2,000 methods opened and closed three times, 8 project switches, 3 floods of 2 million terminal lines.

| Build | Memory about 2 min after all tabs closed | CPU after closing | CPU time by then |
|---|---:|---|---:|
| Before these fixes | 644 MB | about one core, still busy at 130 s | not recorded |
| F-21 | 256 MB | about 5 cores, idle by 130 s | 15 min |
| F-21, F-22 | 207 MB | about 2 cores, idle by 60 s | 5.5 min |
| F-21, F-22, F-23 | 180 MB | about 2 cores, idle by 60 s | 6.7 min |

The app starts at 119 to 137 MB. Project switches end at 198 MB and stay level; after the floods it holds 178 MB. One run per row, so small
differences between rows mean nothing. Live child-process jobs at the end: 219 before F-23, 1 after.
"Before these fixes" is this working tree, not the starting commit; the code behind all three findings is older than this pass.

## Not measured
Startup time, very long chats, repeated window open/close, energy use, and any Mac other than this one.
