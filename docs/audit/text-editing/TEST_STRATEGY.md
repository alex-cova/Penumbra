# Test strategy

## Layers
1. **Scenario tests** (`Tests/PenumbraTests/EditingScenarios/`, helper `Helpers/EditorScenario.swift`). A document with its selections written inline (`|` caret, `«…»` selection), an action, the expected document. `assertScenario` also undoes and redoes and checks both, so every editing scenario is an undo/redo round-trip test. ~136 assertions at HEAD.
2. **Randomized oracle** (`EditingFuzzTests`). A seeded generator applies typing at several carets, replacements, selection moves, deletes, undo and redo to a real `TextView` and to a plain `String` model that shares no code with the editor. After every step the text, line count and selection validity must agree. The alphabet is hostile: combining marks, ZWJ emoji, flags, surrogate pairs, CJK, RTL, CRLF. A failing seed is reproduced with `FUZZ_SEED=<n>` and kept in `regressionSeeds`. Default 40 seeds; `FUZZ_SEEDS=1000` ran clean (89 s).
3. **Pure-function tests** for everything that can be separated from a view: `PasteReindenter`, `IndentGuideGeometry`, `DragAutoscroll.delta`, `EnclosingPairs`, `Keymap.applyOverrides`, `CaretShiftAccumulator`.
4. **Defect regression tests.** Each audited defect has a test that failed first (`UndoGroupingDefectTests`, `TabPrecedenceTests`, `StructuralBracketHighlightTests`, …); `EDITOR_AUDIT.md` names them.
5. **Probes.** `SetStateControllerProbeTests` checks that controllers holding their own text copy follow `setState`.
6. **Generated documentation.** `CommandReferenceTests` fails when `COMMAND_REFERENCE.md` no longer matches the action list and presets.
7. **Benchmarks**, not tests: `PerfHarness` (`enter-session`, `multicaret`), release builds only.

## How results are read
`swift test` prints "N failures (M unexpected)", where *unexpected* counts only uncaught exceptions. Real failures appear as `error: -[Suite test]` lines. A run is judged by its exit code and those lines, never by the summary, and never through `tail` (which hides the exit code).

## Commands
```bash
caffeinate -u -d -i -s swift test                       # library suite, display on
caffeinate -u -d -i -s swift test --package-path Umbra  # app suite
FUZZ_SEEDS=1000 swift test --filter EditingFuzzTests
UPDATE_COMMAND_REFERENCE=1 swift test --filter CommandReferenceTests
```

## What is not tested
Anything needing a person: input methods, dead keys, VoiceOver, pixel-level rendering on a real display, 120 Hz smoothness (`MANUAL_VERIFICATION.md`). Core Graphics against Metal pixel parity for the new indentation guides. Behaviour in the running app: the tests call the editor's entry points and synthesized key events.

## Rules kept
No existing test was deleted, skipped or had a threshold relaxed. Three existing tests were changed because they asserted an implementation detail that the work changed on purpose (`DocumentWriterTests` and `WorkbenchSaveTests` for a per-document content generation; `PieceTreeTests` for an unseeded shuffle); each still asserts the same property.
