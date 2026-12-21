# Performance report

Release `PerfHarness`, Metal on, 20,068-line synthetic Java, Apple M5 Max, macOS 27.3. Before is the binary built from `0b04c77a`;
after is the working tree. Raw output: `evidence/baseline-0b04c77a/` and `evidence/after/`.

## Editing with many carets
Milliseconds, p50 of 15 (at 10,000 carets: 5 before, 3 after).

| Carets | Type | Backspace | Enter | Undo |
|---:|---:|---:|---:|---:|
| 1 | 0.32 → 0.32 | 0.35 → 0.33 | 0.88 → 0.89 | 0.33 → 0.32 |
| 10 | 0.62 → 0.42 | 0.67 → 0.45 | 3.60 → 2.38 | 0.64 → 0.43 |
| 100 | 4.12 → 1.85 | 4.79 → 2.34 | 33.0 → 17.9 | 4.48 → 2.10 |
| 1,000 | 45.6 → 17.5 | 56.4 → 23.3 | 344 → 136 | 48.7 → 20.2 |
| 10,000 | 899 → 205 | 1,129 → 276 | 5,847 → 1,379 | 925 → 233 |

**The December target, p95 of 16 ms at 1,000 carets, is not met:** 22.9 ms typing, 24.1 backspace, 20.5 undo, 137 Enter
(with 15 samples p95 is the maximum). One of three typing samples at 10,000 carets took 818 ms; not investigated.

## What was slow
A 1 ms sample of the main thread at 1,000 carets, before the change:

- **Typing, 23% waiting for the text lock.** Each caret's edit cancelled the background parse and started another, which then
  read the text the next caret was editing. The parse now restarts once, when the last edit has landed.
- **Typing, 19% in `MetalRenderer.invalidateGlyphs`.** It copied every visible fragment once per caret. It now changes them in place.
- **Enter, 53% computing indentation.** Every caret read and lexed up to 8 KB before it. Carets whose scans overlap now share one
  read (`EnterScanCache`), and the lexer builds no string for words it never inspects.

This replaces step G of the plan (one batched edit for all carets). Each caret still goes through `replaceText`, so line index,
parser and observers see the same sequence of edits as before. What remains is spread over that path; going further needs the
batched edit.

A first version of the shared read always took 64 KB and made Enter at 10 distant carets slower (3.6 → 4.4 ms). It now reads ahead
only when scans overlap.

## Single caret and scrolling
Both binaries run in the same session, 120,008 lines, n=100, p50 / p99 ms.

| | Before | After |
|---|---:|---:|
| Type, middle | 0.439 / 0.551 | 0.432 / 0.493 |
| Delete, middle | 0.428 / 0.457 | 0.415 / 0.455 |
| Indent 50 lines | 2.240 / 2.358 | 2.216 / 2.354 |
| Scroll a page | 2.695 / 8.905 | 2.669 / 4.378 |

No operation measured is slower beyond run-to-run noise.

## Not measured
Horizontal drag autoscroll, column selection over many rows, vertical movement with many carets, Core Graphics rendering, memory.
