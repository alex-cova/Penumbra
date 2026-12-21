# Editing contract

Adds to `EDITING_BEHAVIOR_SPEC.md`, which still holds except where this file says otherwise.

## Coordinates
- **Storage offset:** UTF-16 `Int` / `NSRange`. The only unit selections and edits are stored in.
- **Boundaries:** selections snap to grapheme clusters; edit ranges only step off split surrogate pairs (`GraphemeBoundary`).
- **Line position:** row and UTF-16 column (`LinePosition`). For line commands, not for vertical movement.
- **View x:** points in the text view. Used by vertical movement and column selection. Any edit drops the stored goal. A resize keeps it, since points still mean the same place on screen; after a font size change the first vertical move still uses the old one.
- A folded row has no display position. Commands driven by geometry must skip it; commands driven by offsets may include it.

## Selections
- A set of ranges in document order, each with a direction, and one primary.
- **Head and tail:** forward is anchor at the start, head at the end; reversed is the opposite. A caret has no direction.
- **Primary** follows its text. After sorting, merging or an edit it is the selection that contains the old primary's position. It is the one Escape keeps, scrolling follows and occurrence commands extend from.
- **Merging:** two selections merge when they overlap, when they start together, or when one is a caret on the other's boundary. Touching non-empty selections stay separate. Normalizing twice changes nothing.
- A merged selection takes the direction of the primary if it took part, otherwise of the first.

## Column selection
- Corners are a row and an x. Each visible document row gives one range; folded rows give none.
- Moving the head left of the anchor makes every range reversed. The primary is the row under the head.
- Selecting never changes text and typing never adds padding: a short row is clipped to its end.
- **Kept difference from Zed:** short rows keep a caret at their end during a mouse drag. Existing Umbra tests and block paste depend on one range per row.

## Edits
- A command reads one set of selections, plans all replacements, asks the delegate once per range before changing anything, applies them bottom-up, then sets selections once. If any range is refused, nothing changes.
- One command is one undo step. Undo restores ranges, directions and the primary; redo restores the state after the edit.
- Asynchronous results carry `contentGeneration` and are dropped when it moved on (unchanged).

## Clipboard
- Copying several selections joins the pieces with the line ending and stores each piece's UTF-16 length under a private type.
- Pasting with as many selections as pieces gives each its own piece. Without the private type, the line-count rule applies as before. Otherwise the whole text goes to every selection.
- The private type is ignored if its lengths do not add up to the text.
