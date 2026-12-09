# UI and UX (second pass)

**No interactive or visual inspection was done in this pass.** Nothing here is a judgement about appearance.
[`../UI_UX_AUDIT.md`](../UI_UX_AUDIT.md) records the in-process window tests and isolated app probes; they were
not re-run.

Usability consequences of the source and test findings:

| Where | What the user sees | Finding |
| --- | --- | --- |
| Changes, discard on a symlink | Another file loses its edits; the link stays changed; no error | SP-01 |
| Publish sheet | Success, although the push went to a different destination | SP-02 |
| Breakpoint gutter during a Swift session | A new dot that never stops the program, and earlier ones stop working | SP-03 |
| Test run | A spinner that does not finish if a test reads input | SP-04 |
| Explorer, Mark as Excluded | The mark looks saved and is gone at the next launch | SP-05 |
| Database chart with parameters | No prompt appears | SP-06 |
| Swift run settings | No place to set arguments or a working directory | SP-18 |

Also noted, source only: `menu.*` keybinding overrides have no conflict detection.

**Still open:** keyboard-only navigation, VoiceOver, Full Keyboard Access, IME, appearance in light and dark, and
a signed-build walkthrough.
