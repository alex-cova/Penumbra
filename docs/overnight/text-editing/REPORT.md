# Text editing: second pass

- **Starting commit:** `deef0de` ("Update Sparkle appcast for 1.7.11.")
- **Branch:** `claude/project-thread-phaq43`, local commits only, nothing pushed
- **Scope:** text editing commands, selection, cursor movement, input handling, undo/redo, and their tests
- **State:** finished for what can be done without a Mac

## Read this first: what was not verified

No Mac was reachable. This work was done on Linux.

- **The app was never launched**, and nothing here was seen on screen.
- **The repository's own test suites were never run** (`swift test`, `swift test --package-path Umbra`). They need AppKit.
- What ran instead is a scratch harness, not committed. It compiles the real editing source files with Swift 6.4.4 against
  stand-ins for AppKit, in Swift 5 language mode, and runs 685 of this repository's tests.
- The harness includes only the parts of `TextInputView` and `TextView` that these tests need. Layout, wrapping, folding
  geometry, tree-sitter and drawing are stand-ins, so wrapped-line and bidirectional behaviour were read, not run.
- **Three changed files were only syntax-checked, never type-checked:** `EditorIntelligenceController.swift`,
  `InlineCompletionController.swift` and `OccurrenceHighlightController.swift`, as well as the completion test.
- Umbra and `PerfHarness` were not compiled. A text search found no use of the internals that were removed.
- Swift 6 concurrency checking of the changed files has not been done by a compiler.
- Zed's source was not available, so nothing here is a claim about Zed.

**Before merging, run on a Mac:** a build of both packages, then both suites with `caffeinate -u -d -i -s`, then the manual
list at the end.

## Findings, causes and fixes

Severity: **A** loses or damages text, **B** wrong result in everyday use, **C** small.

### Text lost or damaged
| | Problem | Cause | Commit |
|---|---|---|---|
| A | Join Lines deleted characters on lines with emoji or accents | Character counts were used as UTF-16 offsets | `119ccbf` |
| A | Deleting a selection could delete more than was selected (a closing bracket, or the rest of an indent step) | The rule for a caret was applied to selections | `c2d6bd5` |
| A | Pasted or completed text could get extra brackets or tags | Every insertion went through the rules for typed characters | `b6c0175` |
| B | Surround With around several indented lines indented them twice, put tabs into files that use spaces, and lost the indentation of a block selected from column 0. In Python this changes the program | The first line's indentation was added to lines that already had it | `8529681` |
| B | Snippets and Surround With added LF line breaks to CRLF files | Their text skipped the line-ending step | `8529681` |
| B | Transposing at several carets dropped the other selections | Only carets were kept | `b11ec65` |

### Selection and movement
| | Problem | Cause | Commit |
|---|---|---|---|
| B | Double-click, ⌘D and Toggle Case took part of a `snake_case` name, and its occurrences were not highlighted | The system tokenizer splits at `_` | `81a70d0` |
| B | Word movement stuck on emoji and accents | The next stop snapped back to where the caret was | `436603f` |
| B | Shift-click extended from the wrong end of a reversed selection | It used the start of the range, not the anchor | `bc4d92f` |
| B | Option-Delete worked at one caret only | It was written for a single selection | `c2d6bd5` |
| B | Go Back landed on the wrong text after lines were added above, or did nothing after lines were removed | Places were stored as line numbers and never moved | `ad55ae4` |
| C | Up/Down after an edit or Page Down could use an old column | One of the stored goals was not dropped | `b22ad78` |
| C | Right-click in a second selection collapsed all of them; ⌘D with several carets kept one | Only the primary selection was looked at | `b22ad78` |

### Undo
| | Problem | Cause | Commit |
|---|---|---|---|
| B | Paste and cut were undone together with the typing before them | They joined the open typing group | `b6c0175` |
| B | Typing at several carets was undone one character at a time | Each keystroke was an isolated group | `b6c0175` |
| B | A completion that adds an import needed two undos, and the first removed only the import | The import's own step closed the completion's group. *Not run, see above* | `c456773` |
| B | Replace All and Start New Line did not restore carets on undo | The selections were not recorded | `b6c0175`, `b22ad78` |
| C | Commands that changed nothing left an empty undo step, so ⌘Z seemed to do nothing | Groups were opened before knowing if there was an edit | `92ffe84` |

### Line commands
| | Problem | Cause | Commit |
|---|---|---|---|
| B | Indenting, commenting or moving lines dropped folds and breakpoints in them | The whole block was replaced | `47de130` |
| B | Copy, cut, delete, duplicate and move on a collapsed fold took only its first line | Hidden lines were not counted as part of it | `47de130` |

## Files

Production code is in `Sources/Penumbra`: `TextView/Core`, `TextView/Navigation`, `TextView/Indent`, `TextView/Highlight`,
`TextView/TextSelection` and `EditorIntelligenceAdapter`. New files: `Core/TextInputView+LineEdits.swift` and
`Navigation/WordSelection.swift`. Nothing in Umbra, `EditorIntelligence`, packages or CI changed. Full list:
`git diff --stat deef0de..HEAD`. `docs/audit/text-editing/EDITING_BEHAVIOR_SPEC.md` states the new rules.

## Tests

All on the Linux harness.

| Run | Result |
|---|---|
| Baseline `deef0de` | 593 tests, 1 skipped, 56 assertion failures in 41 tests, which I attribute to the stand-ins |
| Final | 685 tests, 1 skipped, failures only in those same 41 tests (56 assertions) |
| New tests for the first batches, run on the baseline | 53 failures, as they should |
| `EditingFuzzTests`, 20,000 seeds (at `92ffe84`) | pass |
| `EditingCommandFuzzTests`, 4,000 seeds LF and 3,000 with CRLF (at `92ffe84`) | pass |

The tests for navigation history, Surround With and snippets were not run against the old code. `EditingCommandFuzzTests` is
new: it runs random sequences of editing commands, then undoes and redoes all of them and compares text and selections. It
found at least four of the bugs above.

## Measurements

Release build on the Linux harness, one run each, a file of identical 28-character lines. Drawing, layout and parsing are not
included, so these compare the editing code only. `PerfHarness` was not run.

| | Lines | Before | After |
|---|---|---|---|
| Type a character | 100,000 | 0.025 ms | 0.025 ms |
| Newline | 100,000 | 0.068 ms | 0.068 ms |
| Backspace | 100,000 | 0.078 ms | 0.078 ms |
| Move a line up | 100,000 | 0.142 ms | 0.134 ms |
| Indent the whole file | 400 | 5.9 ms | **19.0 ms** (slower) |
| Indent the whole file | 20,000 | 437 ms | 59 ms |
| Indent the whole file | 100,000 | 21,310 ms | 316 ms |

Indenting a few hundred lines is slower because each line is now its own edit, which is what keeps folds and breakpoints.

## Remaining issues

- Typing `(` right after Backspace, before the view has laid out, does not add the `)`. `isRestoringPreviouslyDeletedText` is
  left over from iOS; removing it needs a check with a real input method.
- Undoing an input method's replacement leaves the replaced text selected instead of the earlier caret.
- After typing in a column selection, extending it uses the old x. Page Down followed by ↓ does not share the column.
- With several carets, a multi-line snippet has no placeholders to step through (as before).
- Toggle Comment puts markers on blank lines or skips them as existing tests require. I left it.
- 1,000 or more carets still make one edit per caret (`KNOWN_LIMITATIONS.md`).

## For other areas

- **Performance:** `PieceTree.split` recounts an added piece on every split, so many edits in a large unsaved buffer take
  quadratic time. Derive the two halves' checkpoints from the original's.
- **Performance:** `TextEditHelper.apply(BatchReplaceSet)` compares each replacement with all earlier ones. The previous one
  is enough.
- **Performance:** `InlineCompletionController.accept` copies the document up to the caret to find the start of the line.
- **Language servers:** multi-line snippets from a server are inserted without the current line's indentation. The built-in
  providers indent theirs, so the fix belongs where server items are converted.

## Integration risks

- `TextInputView.swift` changed most and is where conflicts with other branches are likely.
- Indent, comment and move now report several small changes to `didChangeContent` instead of one large one. Observers that
  assume one change per command should be checked: bookmarks, breakpoints, language server sync, mirrored editors, Vim.
- Double-click and ⌘D selecting whole `snake_case` names is a change users will notice.
- `NavigationHistory` drops stops on the caret's own line when stepping. Umbra shares one history between editors.

## Check by hand on a Mac

1. Japanese or Chinese input, a dead key (⌥E, E), and press-and-hold accents, with one caret and with three.
2. Double-click and ⌘D on `snake_case`, then drag; shift-click on both sides of a reversed selection.
3. Fold a method, set a breakpoint below it, then indent, comment, move and undo.
4. Accept a completion that adds an import, then ⌘Z once.
5. Surround With on several indented lines, in Swift and in Python.
6. Type at three carets, pause, type more, then undo twice.
7. Jump to a definition, add lines above, then go back.
8. Up, Down, Home and End in wrapped lines and around right-to-left text.
