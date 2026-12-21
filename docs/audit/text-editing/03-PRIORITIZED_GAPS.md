# Prioritized gaps

Ordered by risk of a wrong edit, then frequency. Numbers refer to `02-ZED_UMBRA_BEHAVIOR_MATRIX.md`.

1. **Edits the user cannot see or did not ask for:** G12 (a column edit over a fold also edits the end of the fold's header line), G16 (paste puts the wrong text at carets), G4 (adjacent matches merge, so replacing them loses text).
2. **The active caret jumps:** G1, G2, G6, G7. Seen on every multi-caret edit; affects Escape, scrolling and Shift-extend.
3. **Direction:** G3, G14.
4. **Everyday friction:** G10, G9, G8, G5, G15.
5. **Scale:** G18. Largest risk, smallest audience; last.

Decided, no work: G11, G17, G19. Needs a person: G20.
