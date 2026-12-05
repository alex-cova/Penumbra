# Editing architecture

The pipeline map, with file and line references, is in `EDITOR_AUDIT.md`. This file records what changed in the structure
and why, and what was deliberately left alone.

## Left alone
The buffer (`StringView` over an `NSMutableString` or a `PieceTree` of UTF-8 pieces with a UTF-16 API), `LineManager` on
`PackedLineIndex`, tree-sitter highlighting, the Core Graphics and Metal paint backends, `EditorIntelligence` having no
dependency on `Penumbra`. No profile or test pointed at any of them, so none was rewritten.

## Changed, and the evidence
| Change | Where | Why |
| --- | --- | --- |
| One coalesced undo action per multi-caret edit, with `CaretShiftAccumulator` replacing the O(N²) caret remap | `TextInputView+CoalescedUndo.swift` | 1,000-caret undo took 6.2 s (N undo actions each replaying the caret set); now 95 ms (`PERFORMANCE_RESULTS.md`) |
| `performUndoStep { }`: a group that inner begin/end calls, the idle timer and `undo`/`redo` cannot close | `TimedUndoManager.swift` | an inner `endUndoGrouping` split an outer step (D2) |
| Idle timer restarts on every edit | `TimedUndoManager.swift` | typing was cut into fixed ~1 s steps (D3) |
| Overlay layout and structure relayout held until a batch ends | `SelectionOverlayController`, `TextInputView` | one layout per batch instead of one per caret |
| `contentGeneration` unique per `StringView` | `StringView.swift` | a stale-result token saved before `setState` could match another document (D8) |
| `setState(addUndoAction:)` stores the changed span only | `TextInputView.differingSpan` | it stored the whole document (D7) |
| Goal column and page movement state | `LineMovementController`, `TextInputView+MouseKeyboard.swift` | the engine kept only a character offset |
| Enter handlers for line comments and Markdown | `Enter/ContinuationEnterHandlers.swift` | the chain already existed; two handlers added behind two opt-in flags |
| `IndentGuideView` + `IndentGuideGeometry`, painted by both backends from one set of rectangles | `Language/IndentGuideView.swift`, `LinePaintBackend`, `MetalRenderer` | mirrors `MethodSeparatorView`; work bounded by visible rows |
| `EnclosingPairs` | `TextSelection/EnclosingPairs.swift` | bounded text scan (4 KB each side) shared by Select Inside and Unwrap |
| Composition guard in `TextEditApplicator` | `EditorIntelligenceAdapter/` | every programmatic edit funnels through it |
| `Keymap.applyOverrides` | `Keymap/Keymap+Overrides.swift` | validation lives in the library so it is testable without the app |

## Constraints kept
- `Penumbra` and `EditorIntelligence` stay App-Store-safe: no private API, no process spawning, no new dependency.
- Smart-typing behaviours are opt-in flags on `TextView` and default off; Umbra turns them on (`IDEPreferences.applySmartKeys`).
- Hot paths read lines through `lineInfo`/`contentRange`/`location(ofRow:)`, not handles; the guide cache is keyed by content generation and visible rows.

## Not done
The single-pass batched forward pipeline for N carets (`IMPLEMENTATION_PLAN.md` 1.3): each caret still runs `replaceText`.
The measured cost is in `KNOWN_LIMITATIONS.md`; it was judged not worth its risk now.
