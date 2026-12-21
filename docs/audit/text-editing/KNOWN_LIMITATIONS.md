# Known limitations

What is not done, not measured or not verified, as of HEAD. Nothing here has been softened to make a number pass.

## Performance targets not met
- **1,000 carets, p95 16 ms.** Measured p95: type 22.9 ms, backspace 24.1 ms, undo 20.5 ms, Enter 137 ms
  (`06-PERFORMANCE_REPORT.md`). `replaceText` still runs once per caret. Going further needs a single batched edit.
- **10,000 carets:** type 205 ms, Enter 1.4 s (p50 of 3).
- **Single-caret p95 ≤ 1 ms:** p50 is 0.75 ms, but p95 with 9 samples is the maximum and includes one 8.3 ms outlier; not demonstrated.
- **Not measured at all:** indentation guides, structural bracket highlight, drag autoscroll, Core Graphics against Metal frame cost.

## Behaviour limits
- Page Up/Down inside a wrapped line lands on the first fragment.
- Enter continues a comment only when the line starts with the marker; a trailing comment after code is not continued. Markdown
  numbering below an inserted item is not renumbered; an empty nested item loses its marker instead of outdenting.
- Paste re-indent over-indents a block copied from an indented line start when the first line carries no indentation, because the
  original indentation is not recorded.
- Unwrap works on a single selection. Select Inside pairs quotes within one line only.
- Smart Backspace applies to space indents; tab indents delete one tab.
- A programmatic edit refused during IME composition is dropped, not retried.
- Undo payload accounting (`TimedUndoManager.retainedPayloadBytes`) can drift after undo/redo (D1): characterized, not fixed.
- Indentation guides, paste re-indent, comment continuation and Markdown list continuation have switches in Settings > Editor
  (default on; tested by `IDESmartKeysTests`, not looked at on screen). `keybindings.json` problems are listed in Settings > Editor >
  Custom Keybindings (not looked at on screen; the report text is tested, the view is not).
- Not built: transpose words, shuffle and reflow, paste as plain text, rectangular paste, an
  active-scope highlight for the guides, Core Graphics/Metal pixel-parity tests for the guides.

## Verification limits
- No IME, dead-key, VoiceOver or 120 Hz check has been performed by a person: see `MANUAL_VERIFICATION.md`, all Unverified.
- None of the new commands was driven in the running app; the tests call the editor's own entry points and synthesized key events.
- IntelliJ and Zed were not run; their behaviour is taken from their documentation, so no parity claim is made.
- One test, `JavaResolutionAuditTests.testRapidEditsWhileSourcesChange`, failed once in a 17-minute full run and passes alone
  (6 of 6): suspected load-dependent timing, not shown to be unrelated or flaky.
- `IDESQLiteSourceTests.testChartAggregationRunsInNewConsoleAndKeepsTheSourceResult` fails on the original commit `eb4e4ce5` too.
