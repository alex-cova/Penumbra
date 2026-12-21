# Umbra editing compared with Zed on macOS

**Recommendation** — Protect unsaved cross-file work first. In parallel with that design, ship a small keyboard discovery improvement. Then add syntax sibling selection and evaluate whether live cross-file editing warrants a change to Umbra's document model.

This is a source and documentation review of Penumbra `4e2d4ce1` and the local snapshot at `/Users/alex/Downloads/zed-main`. Zed paths below are relative to that directory. No interactive trials, timing comparisons or test runs were performed. Command declarations establish intent. Runtime availability can depend on focus, preset, language and provider. This plan complements the [broader roadmap](UMBRA_IMPROVEMENT_PLAN.md).

## What changes for someone editing code?

| Task | Zed | Umbra | Decision |
|---|---|---|---|
| Change three of five occurrences | ⌘D adds, ⌘K then ⌘D skips, ⌘U backs out a selection. Control-⌘D adds the previous match. | Sublime shares the forward workflow. Select Previous Occurrence exists in Edit and Find Action (with the aliases "Select Previous Match" and "Undo Selection") and is now bound to ⌃⌘D in the Sublime and VS Code presets, as in Zed's `default-macos.json`; the default and IntelliJ presets keep their own families (`KeymapPresetParityTests`). IntelliJ uses a different selection family. | Expose existing actions and effective bindings. Check macOS shortcut conflicts before adding defaults. |
| Select an adjacent argument without editing it | Grow/shrink and previous/next syntax nodes. Control-⌘↑/↓ move between nodes in the relevant editor context. | Expand/shrink, select inside pair, move statement and Show Siblings exist. Adjacent syntax selection now exists (`selectNextSyntaxNode` / `selectPreviousSyntaxNode`); it and Extend Selection no longer copy the document (see the performance report). | Add nonmutating sibling selection. Moving statements changes text and symbol navigation serves a different task. |
| Transform a block | Zed offers multi-selection, syntax selection and line actions through the editor keymap. | Split selection into lines, column mode, sort, reverse, join, surround, unwrap and recursive folding already have action IDs. | Test selection preservation and undo before adding more transforms. |
| Accept just part of a suggestion | Prediction bindings include whole, word and line acceptance. Control-⌘↓ also appears for next-line acceptance. | Whole, word, line and dismiss actions exist alongside snippets and live templates, and are in Find Action while a suggestion shows (aliases "Accept Next Word", "Accept Next Line", "Accept Edit Prediction"; `CommandPaletteControllerTests`, `InlineCompletionTests`). Escape closes one layer per press, in this order: completion popup, inline suggestion (then edit prediction, inline assist, code actions, hints, search, hover), then block selection, extra carets, the snippet session and finally the host (`EscapeDismissalOrderTests`). | Verify host registration and focus routing. Avoid copying overlapping Zed shortcuts globally. |
| Navigate and refactor | File finder, outline, definitions, references, diagnostics and language services feed editing workflows. | Quick Open, Search Everywhere, usages, hierarchy, context actions, rename, extraction and structural search provide several routes. Workspace edits can target live buffers or closed files. | Keep provider-specific strengths. Verify which actions actually work per language and explain unavailable ones. |
| Fix results across files | Search, diagnostics and references use multibuffers. Edits appear in other open views of the same file before save. | Search, Usages and Problems can open editable excerpts with hit carets, folding, expansion, F4 and undo. Edits stay in the excerpt session until applied. Clean excerpts can follow source changes. | The key difference is when two views agree. Make pending edits and conflicts visible before considering shared buffers. |
| Review a deletion | Zed documents deleted-line gutter indicators and diff review. | The changes builder anchors a deletion to a surviving line with a zero-length mark. The mark alone cannot show the removed text. | Offer read-only deleted context inside the changes workflow. Keep it out of editable ranges. |

### Why start with cross-file work?

Imagine editing two search hits, switching to a source tab, then running the project. In Zed the open source view already reflects the edit. Umbra has a separate pending copy. Save, focus-loss autosave and pre-run handling can apply it. An open file can receive a dirty buffer edit while a closed file can be written to disk. A single “saved” message could obscure that distinction. The restoration recipe records where excerpts came from and omits unsaved text. Restoring the layout alone cannot recover interrupted edits. This is a recovery risk inferred from the design, not a reproduced data-loss incident.

## Delivery order

### 0 · Establish a repeatable comparison — small

Use the same disposable Git checkout in both apps. Record build, macOS, keyboard layout, preset, language server state and autosave settings. Run each task once for discovery and three times with known shortcuts. Record keystrokes, focus changes, time, incorrect edits, undo steps and final disk diff. Keep cold and warm runs separate.

1. In a 100-line file with five identical identifiers, skip the second and fourth, back up one selection, replace three and undo. Repeat in a 120k-line file with emoji before matches.
2. In a nested function call select the middle argument, then its neighbor, then expand and shrink. Repeat with two carets and incomplete syntax.
3. In Swift and TypeScript try completion, snippet tab stops, word acceptance, rename preview and go back. Repeat with the provider offline. Record unsupported cases separately.
4. Search three files, one already dirty, one closed and one open in a split. Edit all hits, inspect the split, change one source externally, save and undo. Repeat with forced termination in a disposable profile.

Use the [performance report](EDITOR_PERFORMANCE_REPORT.md) for harness context. Capture p50/p95 input-to-paint over at least 200 edits per size with the same renderer and hardware. Investigate repeatable p95 regressions over 10% against Umbra's baseline. This is a proposed gate, not a measured difference.

### 1 · Make pending edits recoverable — medium

- In `IDEMultiBufferViewerView` show the number of pending files and a keyboard-accessible list with Jump to Source. Distinguish pending excerpts, changes applied to an unsaved open buffer, disk writes and conflicts. Preserve existing save triggers.
- In `IDEMultiBufferSession` checkpoint dirty excerpts atomically in private, project-scoped local recovery storage. Include file identity, original and edited text, location and revision. Keep the lightweight recipe backward compatible. Flush on lifecycle transitions and bound the typing debounce. Clear only confirmed entries on save or explicit discard. Respect project privacy and recovery preferences.
- On restart offer Review, Restore as Pending and Discard. Reuse the save planner's location checks. Show a diff for ambiguous, changed or missing sources. Never write on restore. Check that run and Git actions surface unresolved conflicts before continuing.

**Exit** — Kill after a confirmed checkpoint, reopen and recover exact Unicode edits with zero source writes. Test duplicate blocks, external edits, moved files, partial failures, stale checkpoints and a second restart. Preserve unrelated dirty edits. Extend `IDEMultiBufferRecipeTests`, `IDEMultiBufferModelTests` and `IDEMultiBufferUndoTests`. Document the maximum uncheckpointed interval.

### 2 · Make existing commands easier to reach — small, independent of 1

Trace each action from menu and palette through the active keymap to the focused editor. Start with previous occurrence, skip, selection undo, expand/shrink and partial acceptance. Add missing registrations only after checking host-provided actions. Index familiar search terms such as “select next match” and “accept next word”. Show the effective shortcut or a route to assign one. Keep user overrides and existing presets intact.

**Exit** — Each applicable command appears once, executes from the palette, and matches the displayed binding after a remap. Exercise completion popup, snippet, inline proposal, normal indentation and IME composition separately. Verify Escape dismisses the active surface without losing carets. Extend `KeymapPresetParityTests`, `IDEKeymapPresetTests` and `OccurrenceScenarioTests` with dispatch tests.

### 3 · Select adjacent syntax nodes — medium

Add previous/next actions to `EditorActionID`, Find Action and Edit. Extend the semantic selection path to resolve named siblings from the current parse snapshot. Map byte ranges to UTF-16 per caret, ignore separators, preserve unmatched carets and prevent crossing excerpt boundaries. Reject stale results. Ship palette-first until the preset conflict audit is complete.

**Exit** — The second benchmark task works in Swift and TypeScript without modifying text. Selection undo restores the original ranges. Cover comments, emoji, edge siblings, nested calls, stale parses and mixed-language excerpts in `SemanticSelectionControllerTests` and integration tests.

### 4 · Improve review, then decide on live edits — separate experiments

- **Deletion context, medium.** Render removed lines as read-only diff content with a source or diff jump. Test first-line, EOF and whole-file deletions. Verify Select All Hits, copy, save and undo never insert removed content.
- **Live edits, large.** Prototype two open views behind a feature flag after recovery tests pass. Use one authoritative document revision and range mapping. Test split views, overlapping excerpts, external mutation, undo across files, save and discard. Keep closed-file writes explicit in the prototype. Compare against the improved staged workflow using task 4.
- **Decision gate.** Adopt live editing only if it eliminates stale-view mistakes in the trials, preserves undo and disk correctness, and passes the latency gate. Otherwise keep the staged model. Defer broad keymap replacement, renderer changes and new completion providers until measurements identify a need.

## Source trail

| Area | Umbra / Penumbra | Local Zed |
|---|---|---|
| Commands | [Presets](../Sources/Penumbra/TextView/Keymap/Keymap.swift), [Edit menu](../Umbra/Sources/Umbra/App/Menus/IDEEditMenu.swift), [Find Action](../Sources/Penumbra/Workbench/CommandPalette/CommandRegistry+BuiltInActions.swift), [action IDs](../Sources/Penumbra/TextView/Keymap/EditorActionID.swift) | `assets/keymaps/default-macos.json`, `docs/src/command-palette.md` |
| Selection | [Semantic selection](../Sources/Penumbra/TextView/TextSelection/SemanticSelectionController.swift), [dispatch](../Sources/Penumbra/TextView/Core/TextInputView+MouseKeyboard.swift) | `crates/editor/src/selection.rs` around lines 798–859, `crates/editor/src/editor_tests.rs` around 45282 |
| Suggestions and navigation | [Inline completion](../Umbra/Sources/Umbra/Completion/IDEInlineCompletionService.swift), [snippets](../Sources/EditorIntelligence/Snippets), [structural search](../Umbra/Sources/Umbra/StructuralSearch) | `docs/src/completions.md`, `docs/src/snippets.md`, `docs/src/finding-navigating.md` |
| Cross-file behavior | [Session](../Umbra/Sources/Umbra/MultiBuffer/IDEMultiBufferSession.swift), [recipe](../Umbra/Sources/Umbra/MultiBuffer/IDEMultiBufferRecipe.swift), [workflow notes](../Umbra/Sources/Umbra/MultiBuffer/CLAUDE.md), [applier](../Umbra/Sources/Umbra/Workspace/IDEWorkspaceEditApplier.swift), [changes](../Umbra/Sources/Umbra/MultiBuffer/IDEMultiBufferChanges.swift) | `docs/src/multibuffers.md`, `docs/src/git.md` |
