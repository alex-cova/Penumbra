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

## Not verified
- **Nobody has used these changes in the running app.** No tool for controlling a native app was available. The tests send real
  `NSEvent`s to a `TextView` in a window, which does not cover Umbra's own menus or how it looks.
- **Zed was not run.** Statements about it come from its source.
- IME, dead keys, VoiceOver, 120 Hz.

## To try by hand
1. Double-click a word, keep the button down and drag both ways. Repeat with a triple click.
2. Option-click three places, then one of them again.
3. Option-drag a column over a folded block, then delete. Drag past the right edge of a long unwrapped line.
4. Press Down through lines with tabs, Chinese text and emoji.
5. Command-D past the last match, with one Skip, then type and undo. The view should follow each added match.
6. Copy three selections, one with a line break; paste at three carets, then at one.
7. Type Japanese or Chinese with several carets.
