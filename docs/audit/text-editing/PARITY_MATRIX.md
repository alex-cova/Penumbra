# Parity matrix

Initial status as of `eb4e4ce5`. **No row is "Verified" yet.** "Verified" requires a test I ran or observed
behaviour in the app; in this first pass every status comes from reading source or a test name, so rows are
`Partially implemented`, `Missing` (nothing found by search; a probe test confirms it in Phase 1/2) or
`Unverified` (code exists, nothing executed). Final status, implementation references and automated test
references are filled in as phases land. IntelliJ/Zed columns cite their documentation only; neither editor has
been run for this work.

Test names are existing suites unless marked *(new)*.

| Feature | Expected behaviour | IntelliJ ref | Zed ref | Initial Umbra | Source / evidence | Existing tests | Final | Limitations |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Char / word movement | Option+arrows by word class | caret stops | word movement | Unverified | `TextInputView+CaretStops.swift`, `WordCaretStops` | WordCaretStopsTests, CaretNavigationKeyTests | | |
| Subword (camelCase) movement | Stops at humps | Camel humps option | subword | Partially implemented | `isCamelHumpsNavigationEnabled` (`TextView.swift:997`), off by default, never enabled by Umbra | WordCaretStopsTests | | setting + action needed |
| Smart Home / End | first non-blank toggle | yes | yes | Unverified | `LineBoundaryNavigator.swift` | LineBoundaryNavigatorTests | | |
| Doc start/end, paragraph | | | | Unverified | `MouseKeyboard.swift:430-451` | CaretNavigationKeyTests | | |
| Page Up / Down | moves caret by a page | yes | yes | Missing (search) | no handler in editor; palette only | none | | |
| Vertical move, goal column | column kept over short lines | yes | yes | Missing | `LineMovementController.swift:113-117` keeps a character offset only | VerticalCaretGraphemeTests (graphemes only) | | |
| Matching bracket nav | jumps to counterpart, skips strings/comments | yes | yes | Unverified | `TextInputView.swift:3087` uses `isStructural` | BracketNavigationTests | | highlight is text-only |
| Enclosing block nav | | yes | | Unverified | `CodeBlockNavigator.swift` | CodeBlockNavigatorTests | | |
| Move across folds / soft wrap | | | | Unverified | `LineMovementController.swift:121-167` | VerticalCaretGraphemeTests | | no fold-specific test |
| Word / line / paragraph select | double, triple click, ⌘L | yes | yes | Unverified | `MouseKeyboard.swift:66-71, 520-544`; `TextInputView.swift:4929` | TextViewKeyboardSelectionTests | | |
| Expand / shrink structural | | yes | yes | Unverified | `SemanticSelectionController.swift` | SemanticSelectionControllerTests | | |
| Select inside quotes / brackets | | yes | yes | Missing (search) | none | none | | |
| Rectangular / column select | | yes | yes | Unverified | `BlockSelectionController.swift` | BlockSelectionTests, ColumnSelectionModeTests | | |
| Drag-select autoscroll | | yes | yes | Missing (search) | none found | none | | |
| Add caret above/below, alt-click | | yes | yes | Unverified | `TextInputView.swift:3147-3151`, `MouseKeyboard.swift:145-150` | MultiSelectionTests | | |
| Select next / skip / all occurrences | | yes | yes | Unverified | `TextInputView.swift:3013-3111` | MultiSelectionTests | | |
| Select previous occurrence | | yes | yes | Partially implemented | only "unselect last" (`:3073`) | | | |
| Split selection into lines | keeps each line's text selected | yes | yes | **Implemented but defective** | `addSelectionsOnEachLine` collapses to line starts (D10) | MultiSelectionTests (asserts the starts) | | |
| Carets at line ends | | yes | yes | **Implemented but defective** | command "Add Carets to Line Ends" places carets at line starts (D10) | MultiSelectionTests | | |
| Collapse to primary | | yes | yes | Unverified | Esc, `MouseKeyboard.swift:334` | MultiSelectionTests | | |
| Multi-caret typing / delete / Enter | atomic | yes | yes | Partially implemented | works, but one pipeline run + one undo action per caret (D4, D5) | MultiSelectionEditingTests | | atomicity of undo not guaranteed |
| Multi-caret undo | one step restores all carets | yes | yes | Unverified | `addUndoOperation` `TextInputView.swift:3965-3989` | MultiSelectionEditingTests | | |
| Typing coalescing | split at pauses | yes | yes | **Implemented but defective** | timer never reset (D3) | TimedUndoManagerTests | | |
| Nested undo groups | | | | **Implemented but defective** | D2 | none | | |
| Undo memory cap | accurate | | | **Implemented but defective** | D1 | none | | |
| Auto pairing | context-aware | yes | yes | Unverified | `BasicCharacterPair`, `CharacterPairContext` | SmartCharacterPairTests | | string/comment awareness not checked |
| Smart Enter indent | | yes | yes | Unverified | `Enter/` | Enter suites, JavaEnterHandlingTests | | |
| Comment continuation (`//`) | | yes | yes | Missing (search) | no handler | none | | |
| Markdown list continuation | | yes | yes | Missing (search) | no handler | none | | |
| Smart Backspace | unindent by stop | yes | yes | Partially implemented | `TextInputView.swift:3611-3629` | SmartCharacterPairTests | | |
| Tab / Shift-Tab with selection | indent / outdent | yes | yes | **Implemented but defective** | D11 | none | | |
| Tab precedence | popup > snippet > ghost > indent | | | **Implemented but defective** | D12 | InlineCompletionTests (no ordering test) | | |
| Delete / duplicate / move / join line | | yes | yes | Unverified | `TextInputView.swift:4804-5025`, services | LineOperationsTests, JoinLinesServiceTests | | |
| Copy / cut line, no selection | | yes | yes | Missing | `copy`/`cut` `TextInputView.swift:1520-1559` no-op | none | | |
| Sort / reverse / dedupe / blank / trim | | yes | yes | Unverified | `IDETextTransform.swift` | IDETextTransformTests | | Umbra-only |
| Shuffle lines | | | | Missing (search) | | none | | |
| Case transforms | upper..kebab | yes | yes | Unverified | `IDETextTransform.swift:55-71`, `TextInputView.swift:5202` | IDETextTransformTests | | |
| Transpose chars | | | yes | Unverified | `TextInputView+KillAndTranspose.swift:60` | | | |
| Transpose words / lines | | | yes | Missing (search) | | none | | |
| Surround / unwrap | | yes | | Partially implemented | surround only (`SurroundTemplate`) | SurroundTemplateTests | | |
| Reflow paragraph | | | yes | Missing (search) | | none | | |
| Line / block comment toggle | | yes | yes | Unverified | CE-13, CE-14 | CommentToggleServiceTests, BlockCommentTests | | |
| Move statement | | yes | | Unverified | `StatementRangeService` | StatementRangeServiceTests | | |
| Paste distribution over carets | | yes | yes | Partially implemented | one clipboard line per caret (`TextInputView.swift:1532`) | MultiSelectionEditingTests | | no separate fragments type |
| Paste indentation | | yes | yes | Missing (search) | | none | | |
| Find: regex, case, capture groups | | yes | yes | Unverified | `FindSearchEngine`, `ReplacementStringParser` | FindSearchEngine*Tests | | |
| Find: whole word, in selection, history | | yes | yes | Partially implemented | engine has whole word; bar does not (`FindPanelBarView.swift:80-82`) | | | |
| Find: select matches as carets | | yes | yes | Partially implemented | `selectAllOccurrences` works on the word/selection, not the find query | | | |
| Replace all atomic undo | | yes | yes | Unverified | `BatchReplaceSet` | BatchReplaceUndoTests | | |
| Indentation guides | | yes | yes | Missing | CE-18 | none | | |
| Whitespace rendering | | yes | yes | Unverified | `InvisibleCharacterConfiguration.swift` | | | single Umbra switch |
| Soft wrap | | yes | yes | Unverified | `WordWrappingLineBreakSuggester` | OverlayScrollerTests | | |
| Caret blink / animation | | | | Unverified | `CaretAnimation.swift` | CaretBlinkTests | | |
| CG vs Metal parity | | | | Unverified | tests mostly run CG | MetalPresentedPixel* | | |
| IME composition | not interrupted by async | | | Partially implemented | D13; `isComposingText` guards two paths | MultiCaretMarkedTextTests | | real IMEs untested |
| Accessibility text area | | | | Partially implemented | CE-27 | | | VoiceOver unverified |
| Settings: tab/indent/spaces/wrap/caret | | | | Unverified | `IDEPreferences.swift:15-134` | | | |
| Per-language settings | | yes | yes | Partially implemented | Smart Keys only (`IDESmartKeys.swift:40`) | | | |
| .editorconfig | | yes | yes | Unverified | `EditorConfig.swift:51-75` | EditorConfigTests | | |
| Command ids / palette / keybinding | stable id, palette, rebindable | yes | yes | Partially implemented | `EditorActionID`, `CommandRegistry`; ~148 Umbra commands use ad-hoc ids | KeymapTests, IDEMenuShortcutsTests | | no runtime conflict check; `keybindings.json` ids not validated |
| Large documents (100 MB) | | | | Unverified | CE-24, `docs/PERFORMANCE_AUDIT.md` | LargeFileOpenTests | | |

## Status update after Phases 1–3 (HEAD `98771015`)

"Tested" means an automated test I ran passes; none of these has been exercised in the running app, and no IME or
VoiceOver check has been performed. IntelliJ/Zed behaviour is taken from their documentation, not from running them.
Rows above that are not listed here are unchanged.

| Feature | Final | Implementation | Tests | Limitations |
| --- | --- | --- | --- | --- |
| Page Up / Down | Tested | `movePage` in `TextInputView+MouseKeyboard.swift`; scrolls through `didRequestScrollBy` | PageMovementScenarioTests | wrapped lines land on the first fragment |
| Vertical move, goal column | Tested | `LineMovementController.beginVerticalMoves` | VerticalMovementScenarioTests | UTF-16 column in the fragment, not x: tabs and wide glyphs do not align |
| Select inside quotes / brackets | Tested | `EnclosingPairs`, `selectInsidePair` | PairSelectionScenarioTests | quotes pair within one line; bounded 4 KB window |
| Unwrap | Tested | `unwrapSelection` | PairSelectionScenarioTests | single selection only |
| Select previous occurrence | Tested | `selectPreviousOccurrence` | OccurrenceScenarioTests | |
| Split selection into lines | Tested | `splitSelectionIntoLines` | SplitSelectionScenarioTests | |
| Carets at line ends | Tested (D10 fixed) | `addCaretsToLineEnds` | MultiCaretAndTabScenarioTests | |
| Multi-caret undo | Tested | `TextInputView+CoalescedUndo.swift` | UndoSelectionRestoreTests, EditingFuzzTests | |
| Typing coalescing, nested groups | Tested (D2, D3 fixed) | `TimedUndoManager.performUndoStep` | UndoGroupingDefectTests | byte accounting (D1) only characterized |
| Copy / cut with no selection | Tested | `TextInputView+LineClipboard.swift` | LineClipboardScenarioTests | |
| Reverse lines | Tested | `LineSortService.reverseOperation` | ReverseLinesScenarioTests | |
| Enter continues `//`, `#`, `--` comments | Tested | `LineCommentEnterHandler` | EnterContinuationScenarioTests | only when the line starts with the marker; trailing comments after code are not continued |
| Enter continues Markdown lists, checkboxes, quotes | Tested | `MarkdownListEnterHandler` | EnterContinuationScenarioTests | later numbers are not renumbered; empty nested item loses its marker instead of outdenting |
| Smart Backspace | Tested | `backspaceUnindentRange` | BackspaceScenarioTests | space indents only; tab indents delete one tab |
| Paste re-indent | Tested | `PasteReindenter` | PasteReindenterTests, PasteReindentScenarioTests | first line without indent: over-indents blocks copied from an indented line start |
| Tab with a selection indents | Tested (D8 fixed) | | TabPrecedenceTests | |
| Keybinding validation | Tested | `Keymap.applyOverrides` | KeymapOverrideTests, IDEKeybindingFileTests | no settings UI shows the issues yet |
| Programmatic edits during IME composition | Tested with simulated marked text only | `TextEditApplicator.apply` refuses | CompositionGuardTests | a refused edit is dropped, not retried; real IME unverified |

Still missing or unchanged: drag-select autoscroll, indentation guides, find-bar options (whole word, in selection),
transpose words, shuffle and reflow, paste as plain text, rectangular paste, per-caret clipboard fragments,
structural bracket highlight.
