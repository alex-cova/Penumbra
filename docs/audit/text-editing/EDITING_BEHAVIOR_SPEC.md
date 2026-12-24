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
- Selections that overlap, start together, or have a caret on their edge merge. Two non-empty selections that only touch stay separate (`SelectionSetTests`, `CaretNavigationKeyTests`).
- Each selection has a direction and one is primary. Both survive edits, undo and redo (`PrimaryCaretScenarioTests`, `EditingFuzzTests`).
- **Select Next / Previous Occurrence** continue around the end of the document until every match is selected; the added match is the primary, and **Skip** replaces it. Started from a caret, only whole words match; text the user selected matches anywhere (`OccurrenceScenarioTests`).
- Option-click adds a caret, or removes the selection already there unless it is the only one. A drag after a double or triple click selects whole words or lines (`PointerSelectionScenarioTests`).
- **Column selection** follows x on screen and takes one range per visible line; folded lines are never part of it. A row too short to reach the column keeps a caret at its end, and typing there adds no padding.
- Copying several selections remembers each one: with as many carets, a paste gives each its own piece; otherwise every caret gets all of it (`ClipboardPiecesScenarioTests`).
- **Add Carets to Line Ends** puts a caret at the end of each selected line (`MultiCaretAndTabScenarioTests`). It put them at the starts before D10.
- **Split Selection into Lines** keeps each line's text selected; **Select Previous Occurrence** searches backward in windows (`SplitSelectionScenarioTests`, `OccurrenceScenarioTests`).
- **Select Inside Brackets or Quotes** selects the contents of the innermost pair around each selection; again it adds the delimiters; again it goes one pair out. Brackets inside strings and comments do not count. Quotes pair within one line (`PairSelectionScenarioTests`).
- **A word** for double-click, ⌘D, Toggle Case, semantic selection and occurrence highlighting is a whole identifier: letters, digits, `_`, and combining marks (`WordSelectionTests`). Caret movement by word may stop inside one (camelCase, snake_case).
- Shift-click extends from the selection's anchor, whichever end that is. After a double or triple click it keeps that word or line and goes on by whole ones (`PointerSelectionScenarioTests`).
- **Unwrap** removes the innermost pair around a single selection and keeps the contents, as one undo step. With several selections it does nothing.

## Movement
- Up/Down keep a goal x position per caret across short lines, so the caret stays in place on screen past tabs and wide glyphs (`VerticalMovementScenarioTests`). An edit, a click or a sideways move resets it. From a selection, ↑ goes on from its start and ↓ from its end; ← and → only collapse it.
- Page Up/Down move the caret one viewport (minus one line) and scroll with it; Shift extends; every caret moves. In a wrapped line the caret lands on the first fragment. On the first or last row they go to the start or end of the document. They share the goal column with Up/Down (`PageMovementScenarioTests`).
- **Back and Forward** go to the text that was remembered, also after lines were added or removed above it. A stop on the caret's own line is skipped, and one whose text is gone goes to the closest place left (`NavigationHistoryTests`, `SelectionRestorationScenarioTests`).
- Drag-selecting past any edge of the visible text scrolls at 2–40 points per tick (60 Hz) and keeps extending the selection until the pointer returns or the button is released (`DragAutoscrollTests`).

## Typing and deleting
- Tab with a selection indents every selected line; Tab with a caret inserts a tab character, or, in a file indented with spaces, spaces up to the next tab stop (`MultiCaretAndTabScenarioTests`). ⇧Tab outdents: a full unit, a tab, or the spaces that are there up to one unit (D19, `DifferentialScenarioTests`).
- Tab precedence: completion popup, then snippet placeholder, then inline ghost text (only with no active snippet), then indent (`TabPrecedenceTests`).
- Backspace in leading spaces removes back to the previous indent stop, for every caret; after text it removes one grapheme; with tab indentation it removes one tab (`BackspaceScenarioTests`).
- Deleting a selection deletes exactly the selection, never the rest of an indent step or a closing bracket (`DeletionScenarioTests`).
- Pairs, tag closing and bracket skipping apply to typed characters only, never to pasted, completed or dictated text (`TypingAndPasteScenarioTests`).
- **Surround With** a block template goes around whole statements: the first line's indentation stays outside, the others go in one level, with the document's indent unit (`SurroundTemplateTests`). Snippets use the document's line breaks (`TextViewSnippetSessionTests`).
- Option+Delete removes a word at every caret; undo puts the caret back where it was, not a selection of the word (D20).
- Enter on a line comment (`//`, `///`, `//!`, `#`, `--`) continues the marker and spacing when the caret is past the marker. Enter on a Markdown list item, checkbox or quote continues it; on an empty item it removes the marker and ends the list. Numbered items count up; items below are not renumbered (`EnterContinuationScenarioTests`).
- Paste of several lines at the start of an indented line re-indents the block to that line, outside strings and comments, with one caret (`PasteReindentScenarioTests`, `PasteReindenterTests`).

## Lines
- **Delete Line** removes the line and its break; the caret keeps its column on the line that moves up, clamped (`testDeleteLineRemovesTheWholeLineAndItsBreak`). IntelliJ does the same as far as I recall.
- **Duplicate** puts the copy below with the caret on the copy. With carets on adjacent lines Umbra treats them as one block; I did not establish what IntelliJ or Zed do there, so no claim is made.
- **Join Lines** replaces the break and the next line's leading whitespace with one space, or nothing next to a bracket; a second comment marker (`//`, `///`, the language's own) goes too. The caret ends at the last join (`JoinLinesScenarioTests`).
- **Move Line Up/Down** keeps the caret in the line; at the first or last line it does nothing.
- Indent, outdent, comment, reindent and move edit only the characters that change, so folds, breakpoints and selections in the lines stay. Above 500 edits neighbouring ones are joined (`LineEditScenarioTests`). A collapsed fold is copied, cut, deleted, duplicated, moved and indented as one line.
- **Toggle Case** cycles lower → UPPER → Title; it does not toggle between two states (documented in the code). This differs from a two-state toggle.
- **Sort** and **Reverse Lines** operate on the selected rows; each selected block is reordered separately and is left selected including its trailing break.
- **Copy/Cut with no selection** take the whole line and mark it on the pasteboard (`com.penumbra.line-copy`); pasting a marked line with only carets inserts it above the caret's line (`LineClipboardScenarioTests`).

## Undo
- One command is one undo step, including multi-caret edits, which restore every original caret and the primary one (`UndoSelectionRestoreTests`, `UndoGroupingDefectTests`, every `assertScenario`, which also redoes).
- Typing is cut into steps at pauses (the idle timer restarts on each keystroke), not every fixed second (D3), and by a click. This holds for several carets too. Paste, cut, a forward delete of a selection, a completion with its imports, and ⌃K are each a step of their own (`TypingAndPasteScenarioTests`). A command that changes nothing leaves no step (`EditingCommandFuzzTests`). A composition is never cut by a pause (`MultiCaretMarkedTextTests`).
- A group opened with `performUndoStep` cannot be closed by an inner `endUndoGrouping`, the idle timer, or `undo`/`redo` (D2).
- `setState(addUndoAction:)` registers only the text that changed (D7, `SetStateUndoTests`).

## Programmatic edits
- `TextEditApplicator.apply` is refused (returns `false`, text untouched) while an input method holds marked text (`CompositionGuardTests`). The refusal is not retried.

## Keybindings
- `keybindings.json` entries with an invalid key, an unknown command, a removal of an unbound key, or a chord that would be unreachable are skipped and reported; the rest apply (`KeymapOverrideTests`).
