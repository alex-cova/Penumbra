# Editing behaviour specification

What Umbra does, stated so a test can check it. Every rule names the test that pins it. "IntelliJ" and "Zed" notes cite the
command names in their documentation as I recall them; neither editor was run for this work, so a note is a pointer, not a
verified comparison. Where Umbra is known to differ, or I could not tell, the rule says so.

## Offsets and text
- All ranges in the view are UTF-16 `NSRange`. Selections lie on grapheme boundaries (fuzz invariant, `EditingFuzzTests`).
- Inserted text is normalized to the document's line ending; a CRLF document stays CRLF (`DifferentialScenarioTests.testCRLFDocumentsKeepTheirLineEndingOnDuplicate`).
- Backspace removes a whole grapheme: an emoji family, a letter with combining marks (`testBackspaceRemovesAWholeEmojiFamily`, `…CombiningSequence…`).

## Carets and selections
- Several carets that land on the same position are one caret (`MultiSelectionController.normalize`; fuzz model).
- The first selection written in a scenario is the primary one; scenarios do not compare which caret is primary.
- **Add Carets to Line Ends** puts a caret at the end of each selected line (`MultiCaretAndTabScenarioTests`). It put them at the starts before D10.
- **Split Selection into Lines** keeps each line's text selected; **Select Previous Occurrence** searches backward in windows (`SplitSelectionScenarioTests`, `OccurrenceScenarioTests`).
- **Select Inside Brackets or Quotes** selects the contents of the innermost pair around each selection; again it adds the delimiters; again it goes one pair out. Brackets inside strings and comments do not count. Quotes pair within one line (`PairSelectionScenarioTests`).
- **Unwrap** removes the innermost pair around a single selection and keeps the contents, as one undo step. With several selections it does nothing.

## Movement
- Up/Down keep a goal column per caret across short lines. The column is a UTF-16 offset within the line fragment, **not an x position**: tabs and wide glyphs do not line up (`VerticalMovementScenarioTests`). IntelliJ and Zed keep x; this is a known difference.
- Page Up/Down move the caret one viewport (minus one line) and scroll with it; Shift extends; every caret moves. In a wrapped line the caret lands on the first fragment (`PageMovementScenarioTests`).
- Drag-selecting past the top or bottom of the viewport scrolls at 2–40 points per tick (60 Hz) and keeps extending the selection until the pointer returns or the button is released (`DragAutoscrollTests`).

## Typing and deleting
- Tab with a selection indents every selected line; Tab with a caret inserts a tab or the indent. ⇧Tab outdents: a full unit, a tab, or the spaces that are there up to one unit (D19, `DifferentialScenarioTests`).
- Tab precedence: completion popup, then snippet placeholder, then inline ghost text (only with no active snippet), then indent (`TabPrecedenceTests`).
- Backspace in leading spaces removes back to the previous indent stop, for every caret; after text it removes one grapheme; with tab indentation it removes one tab (`BackspaceScenarioTests`).
- Option+Delete removes a word; undo puts the caret back where it was, not a selection of the word (D20).
- Enter on a line comment (`//`, `///`, `//!`, `#`, `--`) continues the marker and spacing when the caret is past the marker. Enter on a Markdown list item, checkbox or quote continues it; on an empty item it removes the marker and ends the list. Numbered items count up; items below are not renumbered (`EnterContinuationScenarioTests`).
- Paste of several lines at the start of an indented line re-indents the block to that line, outside strings and comments, with one caret (`PasteReindentScenarioTests`, `PasteReindenterTests`).

## Lines
- **Delete Line** removes the line and its break; the caret keeps its column on the line that moves up, clamped (`testDeleteLineRemovesTheWholeLineAndItsBreak`). IntelliJ does the same as far as I recall.
- **Duplicate** puts the copy below with the caret on the copy. With carets on adjacent lines Umbra treats them as one block; I did not establish what IntelliJ or Zed do there, so no claim is made.
- **Join Lines** replaces the break and the next line's leading whitespace with one space; the caret ends at the last join.
- **Move Line Up/Down** keeps the caret in the line; at the first or last line it does nothing.
- **Toggle Case** cycles lower → UPPER → Title; it does not toggle between two states (documented in the code). This differs from a two-state toggle.
- **Sort** and **Reverse Lines** operate on the selected rows; each selected block is reordered separately and is left selected including its trailing break.
- **Copy/Cut with no selection** take the whole line and mark it on the pasteboard (`com.penumbra.line-copy`); pasting a marked line with only carets inserts it above the caret's line (`LineClipboardScenarioTests`).

## Undo
- One command is one undo step, including multi-caret edits, which restore every original caret and the primary one (`UndoSelectionRestoreTests`, `UndoGroupingDefectTests`, every `assertScenario`, which also redoes).
- Typing is cut into steps at pauses (the idle timer restarts on each keystroke), not every fixed second (D3).
- A group opened with `performUndoStep` cannot be closed by an inner `endUndoGrouping`, the idle timer, or `undo`/`redo` (D2).
- `setState(addUndoAction:)` registers only the text that changed (D7, `SetStateUndoTests`).

## Programmatic edits
- `TextEditApplicator.apply` is refused (returns `false`, text untouched) while an input method holds marked text (`CompositionGuardTests`). The refusal is not retried.

## Keybindings
- `keybindings.json` entries with an invalid key, an unknown command, a removal of an unbound key, or a chord that would be unreachable are skipped and reported; the rest apply (`KeymapOverrideTests`).
