# Performance after the parity work

Release `PerfHarness` built from branch `intellij-parity` (CPU quiet, macOS 27.3, Apple M1 Pro).
Commands are reproducible from the repository root after `swift build -c release --product PerfHarness`.
Compare with `PERFORMANCE_BASELINE.md` (same machine, commit `9031fdf6`).

## Editor

`enter-session synthetic --lines 20000 --samples 15` (baseline in parentheses):

| Operation | After p50 (p95) |
|---|---|
| Enter fresh top | 1.80 ms (2.05) (baseline 2.0 / 2.2) |
| Enter fresh middle | 2.41 ms (2.71) (baseline 2.4 / 2.6) |
| Enter with 14,000 markers, middle | 2.48 ms (2.98) (baseline 2.5 / 2.8) |
| Scroll step | 4.02 ms (5.44) (baseline 4.0 / 5.3) |
| Scroll page | 6.09 ms (8.41) (baseline 6.1 / 8.3) |
| text_copy after edit | 2.41 ms |
| live line handles after opening | 64 (no growth with edits; baseline same order) |

### 1,000 carets

`multicaret synthetic --lines 20000 --carets 1,100,1000 --samples 5` (baseline 1,000-carets row in parentheses):

| Carets | Type p50 (p95) | Backspace p50 (p95) | Enter p50 (p95) | Undo p50 (p95) |
|---:|---|---|---|---|
| 1 | 0.79 ms (4.37) | 0.81 ms (1.14) | 1.91 ms (3.39) | 0.79 ms (0.99) |
| 100 | 4.64 ms (18.05) | 5.76 ms (5.98) | 33.3 ms (35.6) | 5.13 ms (5.23) |
| 1,000 | 43.1 ms (53.9) (baseline 53 ms) | 55.3 ms (55.6) (baseline 60 ms) | 260 ms (262) (baseline 274 ms) | 49.3 ms (49.5) (baseline 53 ms) |

All multicaret blocks restore the original text (`restore=ok`); malloc growth for 1,000 carets is ~10 MB.

### 1 MB lines

Fixture: one 1 MiB line (`line_1mb_plain.txt`, 1,048,577 bytes; `line_1mb.java`, 1,048,594 bytes inside `class Big { ... }`).

| Operation on one 1 MiB line | Plain text | Java highlighted |
|---|---|---|
| Open (`state_init`) | 16.8 ms | 71.3 ms (plain line index 3.1 ms) |
| `TextView.setState` | 66.2 ms | 56.5 ms |
| First layout proxy | 10.2 ms | 7.9 ms |
| Open + first layout | 94.0 ms | 136.4 ms |
| Scroll average frame (30 frames) | 0.02 ms (worst 0.20 ms) | 0.02 ms (worst 0.30 ms) |
| Keystroke p95 at middle | 0.068 ms | 0.034 ms (`typing_batch` 40 ms for 20 edits) |
| Resident delta on open | 41.6 MB | 65.1 MB |

Note: the Java 1 MiB single-line file with eager parse reports `isSyntaxTreeReady: false` after `TextViewState.init`; plain text and viewport/deferred paths are unaffected. This remains a known limitation for a single line of that size in Java highlighting.

## Java / diagnostics / Spring

The Java changes in this branch were verified by the suites listed in `VERIFICATION.md` (0 failures):
`JavaCompletionCorpusTests` (600 cases, baseline ratchet), completion/navigation/refactoring suites,
LSP 91 tests (1 live skipped), Spring 106 tests, and halo sweep 1,522 files / 0 errors. Release
compilation of `PerfHarness` completed in 267 s.
