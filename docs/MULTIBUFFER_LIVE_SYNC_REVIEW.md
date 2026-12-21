# Multibuffer live sync: review (`UMBRA_LIVE_MULTIBUFFER=1`)

Status: experimental, opt-in, default off. This review covers the session-level behaviour that can
be tested without a window. Window-level cases are listed as not covered.

## Design as built

The multibuffer copies each excerpt's text. After a 150 ms typing pause the viewer reads the text
back (`takeEdits`), and with the flag on `IDEMultiBufferSession.mirrorEdits(to:url:)` replays the
dirty excerpts into the open source editor through `TextEditApplicator` as one undo step
("Edit in Multibuffer"). It refuses (the edit stays staged for the normal save planner) when the
source is read-only or composing, the viewer has unread text, an excerpt is empty or changes its
trailing line break, the source no longer holds the excerpt's exact original UTF-16 at its recorded
line, spans overlap, or the replacement would have its line breaks normalised. Later excerpts of the
same file are validated in original coordinates and their start lines shifted by the lines gained.

There are two undo histories: the session's (`IDEMultiBufferUndoHistory`, steps per excerpt) and the
source editor's `UndoManager`. Undo in the source restores the source's text but not the excerpt
(the excerpt is then stale and the next mirror is refused by the exact-text check, so nothing is
misapplied).

## Cost (Release, M5 Max, `IDEMultiBufferSyncCostTests`)

Mirroring an edit into a source: 0.04 ms (100 excerpts), 0.08 ms (1000). The read-back that precedes
it: 1 ms and 9 ms, once per pause, off the keystroke path. Live sync itself is not the expensive part.

## Evidence added

`IDEMultiBufferLiveSyncTests` (8 tests, pure session and `TextView`): pending or composing text is
not mirrored; deleting a whole excerpt stays staged; edits in two excerpts of one file apply together
with the right shift; two files mirror independently; 25 rapid edits stay exact; emoji, ZWJ
sequences and combining marks round-trip with undo; a source that changed above the excerpt is
refused and not misapplied; source undo restores the source. With `IDEMultiBufferUndoTests` (stale
source, CRLF, multi-excerpt line deltas, recovery draft) no defect was found at this level.

## Window level

`IDEMultiBufferLiveWorkspaceTests` (a real `IDEWorkspace` on disposable files): after an edit is mirrored
into an open source, a change made to the file on disk is not overwritten by saving the multibuffer (the
save asks, and on Cancel the disk keeps the other change and the buffer keeps the edit); two multibuffers
on one file, an edit in one is mirrored into the source once and the other follows when the visible
multibuffers refresh (it still shows the old text before that).

## Defect found and fixed: typing during a save

`saveMultiBuffer` awaits the write and each open source's save. Two things went wrong for text typed in
that window (reproduced with `testTypingWhileTheMultiBufferIsSavingIsNotLostOrMarkedSaved`, a real
workspace, a linked open source, typing while the save is suspended):

1. The final `reloadText()` laid the session's text over the viewer, so keystrokes the 150 ms pause had
   not read back yet were deleted. The viewer is now read back (`commitPendingEdits`) before the refresh
   and the reload.
2. `IDEMultiBufferSession.didSave` set each saved excerpt's `originalText` to its text *now*, so an edit
   made between the plan and the write landing would have been reported as saved although it was never
   written. `FilePlan.savedTexts` records the text planned for the write and `didSave` uses that
   (`testDidSaveMarksOnlyTheWrittenTextAsSaved`). Only the first was visible in the window-level
   reproduction; the second is the same window with a closed file and was shown at session level.

## Viewer state across a layout

`IDEMultiBufferViewerStateTests` and `IDEMultiBufferLiveWorkspaceTests` hold what the viewer keeps when its
text is laid out again. Two defects fixed: after a save that renumbered headers (a line number gaining a
digit makes its header longer) the caret stayed on its line but one column off, because `saveMultiBuffer`
reloaded by offset; it now reloads by file line and column (`captureCaret`). A selection inside one excerpt
collapsed to a caret on every reload (save, undo, Expand, Reload); it keeps its length now (a selection
across excerpts still becomes a caret). Checked and fine: the scroll position with the caret in view
(the editor reveals the caret; a reload with the caret scrolled out of view does return toward it, which
was left alone), and folds across a reload (`IDEMultiBufferFoldingViewerTests`).

## Three cases added at window level (no defect found)

All in `IDEMultiBufferLiveWorkspaceTests`, a real `IDEWorkspace` on disposable files.

- **Two source panes of one file** (`workspace.tabs.splitRight()`, one `WorkbenchDocument`, plus a
  multibuffer): a multibuffer edit reaches both panes once (the pane mirror replays it; the second
  `mirrorEdits(to:)` finds nothing dirty), a direct edit in the second pane reaches the first, and after
  the multibuffer follows the source a new multibuffer edit lands exactly in both. Undo and redo in one
  pane leave both panes equal. Nothing is saved. The test does not pin how many steps one undo takes: its
  edits all happen in one run-loop turn, so the undo manager groups them.
- **Marked text (IME)**: composition in the source leaves the excerpt staged and the source untouched, the
  composition stays open and commits normally, and the next multibuffer edit mirrors both edits together.
  Composition in the viewer holds the mirror until it ends. The input client's own methods
  (`setMarkedText`, `insertText`) drive it, as an input context would; **no real input method is
  involved.** The source side is guarded twice (`mirrorEdits` and `TextEditApplicator`), so removing the
  session's check alone does not fail the test; removing the viewer-side check in `onEdited` does.
- **300 files, 50 rapid pauses**: with one file open in a source pane, 25 edits to its excerpt each reach
  the source on their pause, 25 edits to other excerpts stay staged, no file is written before the save, and
  the explicit save then writes the open source and the staged files and leaves the session clean. A pause
  (read-back, layout, mirror) took 11.5 ms p50 and 12.3 ms max in this Debug test build (300 excerpts,
  `MBCOST workspace` line); not a Release number.

## Not covered

A real input method (as opposed to its client calls).

## Recommendation

Keep copy-and-mirror, opt-in. A shared authoritative model (source buffers own the text, excerpts
are anchored ranges as in Zed's `multi_buffer`, one undo history per buffer) would remove the stale
excerpt after a source undo and the double history, but it changes the viewer's document model,
save planner and recovery journal; the measured cost does not justify it. No rewrite was started.
