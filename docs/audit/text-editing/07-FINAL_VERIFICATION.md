# Final verification

Working tree on `perf-editing-pass`, based on `0b04c77a`. Nothing is committed.

## Suites
Debug, all tests, parallel lanes.

| Suite | Ran | Passed | Skipped | Failed | Baseline ran |
|---|---:|---:|---:|---:|---:|
| Library, XCTest | 6,808 | 6,775 | 33 | 0 | 6,774 |
| Umbra, XCTest | 4,675 | 4,547 | 128 | 0 | 4,675 |
| Swift Testing, library / Umbra | 20 / 109 | 20 / 109 | 0 | 0 | 20 / 109 |

## Gaps
"Fails before" means the test was also run against the sources of `0b04c77a` and failed there. Directions were not stored then, so
a small stand-in reported every selection as forward; direction assertions fail there by construction.

| Gap | Result | Test | Fails before |
|---|---|---|---|
| G1 primary after edits | fixed | `PrimaryCaretScenarioTests`, `EditingFuzzTests` | yes (scenarios) |
| G2 primary after merging | fixed | `SelectionSetTests` | not run, new type |
| G3, G14 direction | fixed | `testUndoBringsBackTheDirectionOfEachSelection`, column drag test | yes |
| G4 touching selections | fixed | `testReplacingTouchingMatchesReplacesEachOne` | yes |
| G5–G7 occurrences | fixed | `OccurrenceScenarioTests` | yes |
| G8 Option-click | fixed | `testOptionClickAddsACaretAndASecondClickRemovesIt` | yes |
| G9 word and line drag | fixed | `PointerSelectionScenarioTests` | yes |
| G10 x goal | fixed | `testMovesFollowTheScreenAcrossTabsAndWideCharacters` | yes |
| G12 columns over folds | fixed | `testAColumnEditLeavesFoldedLinesAlone` | yes |
| G15 horizontal autoscroll | fixed | `testATickPastTheTrailingEdgeScrollsSideways` | yes |
| G16 clipboard pieces | fixed | `ClipboardPiecesScenarioTests` | yes |
| G18 1,000 carets | improved, target not met | `06-PERFORMANCE_REPORT.md` | – |
| G20 IME with several carets | unverified | – | – |

Also found and fixed: Backspace at two carets in one indent deleted characters twice; forward delete dropped a caret at the end of
the document; growing a column past a short row jumped to the next line.

## Existing tests changed
- `CaretNavigationKeyTests.testShiftRightMergesSelectionsThatGrowIntoEachOther`: expected a merge on touching. Now expects two
  selections on touching and one on overlap (G4, a decision in the plan).
- `OccurrenceScenarioTests.testDoesNothingAtTheFirstOccurrence`: replaced, since Previous now continues around the end (G5).
- `MultiSelectionTests.testAddSelectionAppendsNonEmptyRange…`: calls `setSelections`; `addSelection` on the controller is gone.
- `EditingFuzzTests`: also checks the primary and directions, and picks touching selections.

## The checks in Umbra
`EditingEndToEndTests` (Umbra suite) does each check in Umbra's own editor: a workspace in an off-screen window, a Java file opened
from disk, the IntelliJ keymap, and mouse and key events sent through the window. All pass.

| # | Check | Notes |
|---|---|---|
| 1 | Word and line drags after a double or triple click, both ways | |
| 2 | Option-click adds three carets, a second click removes one | |
| 3 | Column drag over a folded method, delete, undo | folded with Command-minus |
| 3b | Drag past the right edge of a long line scrolls | the timer's ticks are called with a given point |
| 4 | Down and Up through tabs, Chinese and emoji | |
| 5 | Next Occurrence around the end, type, undo | Control-G; Skip has no key in the IntelliJ keymap and was not used here |
| 6 | Copy three selections, one with a line break; paste at three carets, then one | Copy and Paste actions sent directly, not from the menu |
| 7 | Compose and confirm Japanese at three carets, undo | the calls an input method makes, not an input method |

Check 7 found two faults that were there before this work, both fixed:
- **The pointer over the editor split undo steps.** `TextInputView.hitTest` ended the step, and AppKit hit tests whenever it needs to
  know what is under the pointer. A click ends the step now (`testThePointerOverTheEditorDoesNotSplitAnUndoStep`).
- **A pause of a second while composing split the step**, so undo went back to unconverted text
  (`testAPauseWhileComposingDoesNotSplitTheUndoStep`).

## Not verified
- **No person has looked at these changes on screen.** How carets and selection highlights look, the feel of autoscroll with a real
  pointer, and the Edit menu are untested.
- A real input method and its candidate window, dead keys, VoiceOver, 120 Hz.
- Zed was not run. Statements about it come from its source.
