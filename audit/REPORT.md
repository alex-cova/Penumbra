# Umbra / Penumbra — editor audit against VS Code, Xcode, Sublime Text, Nova, Zed and BBEdit

Audit date: 2026-11-30. Revision under test: `ebb570e6` ("WIP: grapheme boundary selection, StringView expansion, writer/workbench fixes, recheck logs"), which is `main`, two commits ahead of `origin/main`.

The previous draft of this file scored `1dda2a6d` and listed a caret that could sit between the halves of a surrogate pair. That commit snaps selections and edits onto grapheme boundaries and refuses to save an editor-introduced `U+FFFD` from a contiguous buffer. This pass re-measured `ebb570e6`. No product source file was edited. New logs: `audit/logs/head-probes.log`, `audit/logs/head-unit.log`, `audit/logs/contrast-head.log`.

Machine: Apple M1 Pro, 32 GB (`hw.memsize` = 34359738368), macOS 27.2.1 (`26B131`).

Conventions:

- **Observed** — run, measured, or read at the cited line on this revision.
- **Inferred** — drawn from observed facts, not itself exercised in the app UI.
- **Unverified** — not checked; listed in section 6.

Probe tests live in `audit/probes` (its own package, depending on the root package by path). They drive a real `TextView` in a real `NSWindow`, with key events sent through the window. Fixtures come from `audit/fixtures/generate.py`.

---

## 1. Executive summary

**Verdict.** On ordinary source files this is a fast, carefully built editor, in the same class as Sublime Text and Nova for typing, and broader than either of those (and than BBEdit) once Git, the debugger, the terminal, the test runner and the agent are counted. It is behind VS Code, Zed and Xcode on project conventions (no EditorConfig), extension surface, and a few Language Server Protocol edges. The data-loss bug from the previous draft — a caret between surrogate halves — is fixed on this commit. What is left on the hot path is pathological input: undoing a whole-document replace of a 10 MB file freezes the main thread for 11.6 s, and a 1 MB line stalls for about a second when the viewport jumps.

| Area | Score (0–10) | One-line reason |
| --- | --- | --- |
| A. Core editing | 8 | Insertion, selection, Emacs bindings, IME commit, Unicode arrows and line endings hold on this commit; EditorConfig is absent and the indent detector is not what Umbra types with. |
| B. Code intelligence | 8 | Incremental tree-sitter plus native Java/Swift/TypeScript and a versioned LSP client. Positions are implicit UTF-16; formatting ignores the editor's indent; rename and format are not cancelled. |
| C. Performance | 7 | Release, wrap off: typing p95 is 6–8 ms on a 10 MB file, 100k lines and a 2 MB emoji file. A 1 MB line types at 42 ms and a scroll jump takes 1.07 s. Undoing a 10 MB replace takes 11.6 s. |
| D. Reliability | 7 | Saves are temp file, fsync, rename, directory fsync. Symlinks are followed. A read-only file is refused. A read-only folder has no in-place fallback. Disk-full was not exercised. |
| E. Platform | 6 | AppKit text view, SwiftUI chrome, window tabs, Dark Mode, custom session restore. No `NSDocument`, no sandbox, no in-editor text drag, no Quick Look, no system recents. |
| F. Accessibility | 6 | The text view is an accessibility text area. Reduce Motion and zoom are implemented. Default syntax colors pass WCAG AA; line numbers are 3.26:1 and 3.73:1. VoiceOver was not driven. |
| G. Developer workflow | 8 | Terminal, Git gutter and blame, run/test, a DAP debugger and an agent are in the app sources. Keymaps are four presets plus one rebindable action. No plugin API. Not launched end to end this pass. |
| H. Code quality | 7 | Buffer, intelligence and app are separate packages. Swift 6 language mode. 61 targeted tests passed. CI still runs three root filters. SwiftLint is not on this machine and is not in CI. |

**Top 5 risks**

1. **Undo of a whole-document replace on a 10 MB file blocks the main thread for 11.6 s (High, observed).** The replace itself takes 1.9 s. `LineManager.insert` still splits the inserted string one newline at a time.
2. **A 1 MB line misses the typing target and stalls on a scroll jump (High, observed).** Wrap off, which is Umbra's default: typing p50 42.5 ms (over the 16 ms frame target, under the 50 ms "problem" line). A random vertical jump peaked at 1,070 ms. The unwrapped line is capped at 10,000 pt.
3. **The app is not sandboxed (Medium, observed).** `Umbra.entitlements` is an empty dictionary. The app ships Sparkle and starts child processes (terminal, Git, Gradle, language servers). That conflicts with a Mac App Store build of the app, which the root `CLAUDE.md` names as a goal for the engine.
4. **CI does not run the engine suite (Medium, observed).** `.github/workflows/editor-ci.yml` runs three root filters. The grapheme and save fixes on this branch are the kind of change that suite is for.
5. **EditorConfig is absent, and detected indentation is discarded (Medium, observed).** Xcode, Zed, Nova and BBEdit read `.editorconfig`. Umbra types with the Settings value and never applies `detectedIndentStrategy`.

---

## 2. Scorecard

Status: **Present**, **Partial**, **Missing**, **Broken**. Severity applies to the gap.

### A. Core editing

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| ←/→ and ⌫ over grapheme clusters | Present | — | `unicode.arrows` / `unicode.backspace`: `inside-cluster stops=[]`, `loneSurrogate=false` (`audit/logs/head-probes.log`). |
| ↑/↓ over grapheme clusters | Present | — | `unicode.vertical: inside-cluster stops=[] of 54`. Typing after ↑ saves valid UTF-8 (`unicode.verticalThenType`). |
| Caret assigned to a raw UTF-16 offset inside a cluster | Present | — | `unicode.interiorCaret`: assigned offset 1, caret stayed at 0, typed `x` plus an intact family emoji, `loneSurrogate=false`. Setter: `TextInputView.selectedTextRange` calls `sanitizedSelection` (`TextInputView.swift:59-67`), which calls `GraphemeBoundary.snap` (`GraphemeBoundary.swift:9-24`). `GraphemeBoundarySelectionTests` 5/5 passed (`head-unit.log`). |
| Mouse hit-testing on one ZWJ family | Present (this sample) | — | `unicode.mouseHit`: 141 x positions, `inside-cluster hits=[]`. `closestIndex` itself does not snap (`LineController.swift:895-907`); the selection setter does, after the hit. |
| Standard Mac bindings and Emacs ⌃A/E/K/F/B/T/N/P/D/H | Present | — | `emacs.failures: []` (`head-probes.log`). Selectors in `TextInputView+MouseKeyboard.swift`. |
| Undo/redo, IME commit as one step, multi-caret undo, caret-move ends the group | Present | — | `ime.japanese` undo steps `[""]`, `undo.caretMove` leaves `hello`, `undo.multicaret` restores three carets, `undo.depth` undoes 300 edits. Group cap 10,000 (`TimedUndoManager.swift:5`). |
| Unicode text, RTL, CJK display | Present | — | `unicode.rtl` moves in logical order. Visual-order movement, which `NSTextView` does through RTL runs, is not implemented. Informational. |
| IME commit (Japanese, Korean, press-and-hold, dead keys, several carets) | Present | — | `ime.japanese`, `ime.korean`, `ime.pressAndHold` (`café`), `ime.deadKey` (`café`), `ime.multicaret` text `aか\nbか`. |
| IME geometry (`characterIndex(for:)`, `attributedSubstring`) | **Broken** | Low | F-07. |
| Line endings (LF, CRLF, CR) detected and kept on Enter and paste | Present | — | `crlf.enter` bare LFs = 0; `cr.enter` LFs = 0; `crlf.paste` bare LFs = 0. |
| Encodings (UTF-8, BOM, UTF-16 LE/BE, Windows-1252) and a file with no trailing newline | Present | — | Eight round-trips in `head-probes.log`, including `no_trailing_newline.txt`, byte-identical when unchanged and preserving encoding, BOM and ending when edited. |
| Tabs, spaces, indent width, auto-indent | Present | — | `IDEPreferences.apply(to:)` sets `.space` or `.tab` (`IDEPreferences.swift:1448`). Enter indent is `EnterController` (`Sources/Penumbra/CLAUDE.md`). Not re-probed as a keystroke this pass. |
| Detected indent applied to typing | **Partial** | Medium | F-05. `TextViewState.detectedIndentStrategy` is filled (`TextViewState.swift:183`). Umbra overwrites `indentStrategy` from preferences (`IDEPreferences.swift:1448`). |
| EditorConfig | **Missing** | Medium | F-05. |
| Multi-cursor, column selection, find/replace (regex), project search | Present | — | Regex replace of `(b)` → `[$1]x` yields `a[b]xc`. The `$999…x` replacement that used to trap survives (`crash.*` in `head-probes.log`). Project search: `Sources/EditorIntelligence/Search/ProjectSearchEngine.swift`. |
| Bracket matching, auto-pairs, comments, move/duplicate line, folding | Present | — | Documented in `Sources/Penumbra/CLAUDE.md` and covered by engine tests. Not re-probed this pass. |
| Indentation guides | Missing | Low | `rg -i 'indentGuide\|indentationGuide' Sources Umbra/Sources` → no hits. |

### B. Code intelligence

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Syntax highlighting | Present | — | Incremental tree-sitter. Grammar packs in `Package.swift:25-48`, plus CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML, GraphQL, Markdown. |
| LSP document versioning and incremental sync | Present | — | `LanguageServerClient.notifyEdited` sends ranged changes when the server's UTF-16 length matches, otherwise the whole text (`LanguageServerClient.swift`, `notifyEdited`). Not re-executed against a live server. |
| LSP position encoding | **Partial** | Medium | F-06. Outgoing positions are UTF-16 via `lspTextLocation` (`TextView.swift:2389-2390`, `PenumbraEditorAdapter.swift:191-197`). `InitializeParams.general` is `nil` (`LanguageServerClient.swift:180`), so `positionEncoding` is not negotiated. |
| LSP line numbering vs U+2028/2029/0085 | Present | — | Editor row 4, `lspTextLocation` line 1, matching LSP (`lsp.lineSeparators` in `head-probes.log`). `LSPLineNumberingTests` 7/7 passed. |
| LSP request cancellation | Partial | Low | F-12. Hover, completion, definition, references and the other methods around `LanguageServerClient.swift:216-517` use `cancellableRequest`. `requestRename` (`:363-374`) and `requestFormatting` (`:377-399`) call the server directly. |
| Diagnostics | Partial | Low | F-12. `requestDiagnostics` returns the `publishDiagnostics` cache (`LanguageServerClient.swift:200-202`). No `textDocument/diagnostic` pull. |
| Formatting options | Partial | Medium | F-06. `FormattingOptions(tabSize: 4, insertSpaces: true)` is hardcoded (`LanguageServerClient.swift:380`). |
| Outline, go to symbol, fuzzy go to file | Present | — | `QuickOpenFileRanker.swift`, `FuzzyMatcher.swift`, Structure via `LanguageServiceRegistry`. Not re-exercised in the UI this pass. |
| Native Java / Swift / TypeScript intelligence | Present | — | `Sources/JavaIntelligence`, `SwiftIntelligence`, `TypeScriptIntelligence`. |

### C. Performance

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Open + first frame, ordinary files | Present | — | This pass, isolated, wrap off: 10 MB Java load 57 / first frame 239 ms; 100k lines 20 / 203 ms; emoji 16 / 228 ms. Section 4. |
| Typing on ordinary files | Present | — | p95 with a run-loop turn: 6.4 ms (10 MB), 7.9 ms (100k lines), 6.2 ms (emoji). Under 16 ms. |
| Typing on a 1 MB line | Partial | Medium | F-02. p50 42.5 ms, p95 43.0 ms. |
| Scrolling ordinary files | Present | — | Smooth p95 ≈ 9.4–9.8 ms. Jump max 18 ms (10 MB), 18 ms (100k), 29 ms (emoji). |
| Scrolling inside a 1 MB line | **Broken** | High | F-02. Jump max 1,070 ms; smooth-scroll max 326 ms. |
| Undo of a large edit | **Broken** | High | F-01. Replace 1,901 ms, undo 11,625 ms. |
| Memory vs file size | Present | — | After the syntax-ready wait, versus process start: 10 MB Java +58 MB, 100k lines +52 MB, emoji +58 MB, 1 MB line +96 MB. |
| Keystroke work bounded by the viewport | Present | — | `docs/PERFORMANCE_RULES.md`. This pass did not re-run `PerfHarness`. The 10 MB and 100k typing numbers above are the evidence that a normal keystroke stays cheap. |

### D. Reliability

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Atomic save (temp, fsync, rename, directory fsync) | Present | — | `DocumentWriter.write` (`DocumentWriter.swift:119-129`). `DocumentWriterTests` 20/20 passed. |
| Refusing an editor-split character | Present (contiguous buffer) | — | `GraphemeBoundarySelectionTests.testSaveRefusesASplitClusterAndKeepsATypedReplacementCharacter`. `corruptText` (`DocumentWriter.swift:128-129`). A piece tree is not scanned for unpaired surrogates (`StringView.swift:215-216`); that case was not constructed. |
| Symlinks | Present | — | `symlink.save: link still a symlink=true; target updated=true`. |
| Read-only files | Present | — | Engine throws `readOnlyFile` (`readonly.file.save`). The app asks before overwrite (`IDEWorkspace+Saving.swift:154-157`). Autosave is not interactive, so it does not overwrite. |
| Read-only folder | Partial | Low | F-08. |
| Disk full | Partial | — | `failure` maps `ENOSPC`/`EDQUOT` to `diskFull` (`DocumentWriter.swift`). Not exercised (section 6). |
| Autosave and crash recovery | Present | — | Idle autosave and `Umbra/Sources/Umbra/Recovery/`. A full-app crash was not reproduced. |
| External changes | Present | — | Content hash in `IDEOpenDocumentDiskSync.swift`. Not re-probed this pass; that file is unchanged on `ebb570e6`. |
| Large files and binary files | Present | — | 50 MB degraded / 500 MB read-only (`LargeFilePolicy.swift:48-49`). Binary open refused: `invalidEncoding` (`binary.open`). Umbra routes sniffed binaries to the hex editor (`IDEHexRouting`). |
| `fatalError` on the replace parser | Present (gone) | — | `crash.*` probes survived `$999…x`. |
| Local-history index | Partial | Low | F-10. |
| Swift 6 language mode | Present | — | `.swiftLanguageMode(.v6)` (`Package.swift:10`, `Umbra/Package.swift`). No separate `SWIFT_STRICT_CONCURRENCY` setting. The filtered test build compiled in that mode. |

### E. Platform

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Document model | Missing (`NSDocument`), custom equivalent Present | Low | `rg NSDocument` over `*.swift` → no hits. Workspace, save and recovery are custom. |
| Recents | Partial | Low | In-app Open Recent. `noteNewRecentDocumentURL` → no hits, so Dock and Finder recents are not updated. |
| Window restoration, tabs, full screen, Dark Mode | Present | — | `IDESessionStore.swift`; `IDERootView.swift` tabbing; `ThemeCatalog.swift`. |
| Services | Present | — | `validRequestor` (`TextInputView+NSTextInputClient.swift:65-70`). |
| Drag and drop of files | Present | — | `.onDrop(of: [.fileURL])` on `IDERootView`. |
| Drag and drop of text in the editor | **Missing** | Low | No `NSDraggingSource` / `registerForDraggedTypes` under `Sources/Penumbra`. |
| Quick Look, command-line document launcher | Missing | Low | `rg QLPreview` → no hits. No `umbra` opener; there is a headless `umbra-agent`. |
| `open -a` | Present | — | `IDEAppDelegate.application(_:open:)`. Not launched this pass. |
| Sandbox | **Missing** | Medium | F-03. |
| Hardened runtime, notarization | Partial | Low | F-11. |

### F. Accessibility

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Font scaling | Present | — | Editor zoom 50–300% in `IDEPreferences`. This is a point size, not `NSFont.preferredFont`. |
| Contrast (WCAG AA 4.5:1) | Partial | Low | F-09. `audit/logs/contrast-head.log`. |
| Increase Contrast | Missing | Low | `rg accessibilityDisplayShouldIncreaseContrast` → no hits. |
| Reduce Motion | Present | — | `MotionPreference.swift` reads `accessibilityDisplayShouldReduceMotion`. |
| VoiceOver | Partial | — | `TextInputView+Accessibility.swift` returns `.textArea`. VoiceOver itself was not run (section 6). |

### G. Developer workflow

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Terminal, Git, build/run, debugger, AI | Present | — | `Umbra/Sources/Umbra/Terminal`, `Git`, `Run`, `Debug`, `Agent`. Not launched end to end this pass. |
| Extensibility | Missing | Low | No editor plugin API. Language servers are a catalog under `Umbra/Sources/Umbra/LanguageServers/`. |
| Settings and keybindings | Partial | Medium | Four presets (`IDEPreferences.swift:2047-2071`). The only rebind found is `GoToFileShortcut` (`:2001`). |

### H. Code quality

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Layer separation | Present | — | `EditorIntelligence` depends on nothing (`Package.swift:138`). The adapter is `PenumbraEditorAdapter.swift`. |
| Tests for the grapheme and save fixes | Present | — | `head-unit.log`: 61 tests, 0 failures (writer, Emacs, grapheme selection, LSP lines, encodings, undo). |
| Full suite on this commit | Partial | — | Not re-run. Morning logs (before 12:44) are in section 6. |
| CI | Partial | Medium | F-04. |
| Linting | Partial | Low | `.swiftlint.yml` exists. `which swiftlint` → not found. No workflow runs it. No SwiftFormat config. |
| Documentation | Present | — | Per-area `CLAUDE.md`, `docs/PERFORMANCE_RULES.md`, `docs/ADDING_A_LANGUAGE.md`. |
| Dependencies | Present | — | `Package.resolved`: LanguageClient 0.8.2, LanguageServerProtocol 0.14.2, JSONRPC 0.9.2, swift-syntax 603.0.2. |

---

## 3. Detailed findings

### 3.0 Closed on this revision

Confirmed on `ebb570e6`. These were the open high bug and the save hole in the previous draft.

| What was wrong | Evidence it is closed |
| --- | --- |
| Assigning the selection to offset 1 inside `👨‍👩‍👧` and typing wrote `U+FFFD` | `unicode.interiorCaret`: caret stayed at 0; the text is `U+0078` plus the intact family emoji; `loneSurrogate=false`. `GraphemeBoundarySelectionTests` 5/5 passed, including programmatic selections, find/replace, undo, and a language-server edit that lands inside a cluster. |
| A split that did reach the buffer could be saved | `testSaveRefusesASplitClusterAndKeepsATypedReplacementCharacter` inserts through `stringView.replaceText` (bypassing the setter), expects `corruptText`, and checks the destination is still `keep-me` with no `.penumbra-` temp left behind. A `U+FFFD` the user typed is still saved. |

### High

#### F-01 — Undoing a whole-document replace of a 10 MB file freezes the main thread for 11.6 s

- **What's wrong.** Replacing the entire buffer and undoing it runs on the main thread for far longer than a frame. The text does come back intact.
- **Why it matters.** A minified file, a generated source file, or Replace All on a large buffer is a normal editor action. VS Code and Zed keep that off the frame budget by rebuilding the line index in bulk, or by swapping a snapshot. An 11 s freeze looks like a hung app.
- **Evidence (observed).** Release probe `testUndoOfWholeDocumentReplaceOn10MB`, `audit/logs/head-probes.log`: `replace-all 1900.8ms, undo 11624.6ms, restored identical=true`. The test passed (the assertion is text equality, not time). `LineManager.insert` (`Sources/Penumbra/LineManager/LineManager.swift:354-409`) walks each newline in the inserted string and calls `setLength` / `insertLine` per break. The fixture is `audit/fixtures/large_10mb.java` (10,486,510 bytes, 363,515 lines).
- **How to reproduce.** `AUDIT_WRAP=0 swift test -c release --package-path audit/probes --filter testUndoOfWholeDocumentReplaceOn10MB`. Watch `PROBE undo.large`.
- **Fix.** For a replacement that covers most of the buffer, rebuild the line index from the new text in one pass (or install the inverse buffer as a snapshot) instead of inserting line by line. Keep the inverse string the undo manager already stores (`TimedUndoManager`); the cost is the index, not the bytes.

#### F-02 — A 1 MB line types at 42 ms and a scroll jump stalls for about a second

- **What's wrong.** With wrapping off, a single 1 MB line is typeset as one fragment up to a 10,000 pt cap. Typing in the middle is a steady 42 ms. Jumping the viewport while that line is involved spikes past a second. Smooth scrolling also has a 326 ms outlier.
- **Why it matters.** Minified JSON and generated one-line files are common. The audit target is under 16 ms from keystroke to a flushed frame; anything consistently over 50 ms is a problem. 42 ms misses the frame target on every sample. The jump is a visible hitch.
- **Evidence (observed).** Isolated release run, `AUDIT_WRAP=0 AUDIT_CASE=one_line_1mb.json`, `audit/logs/head-probes.log`:

  - Open: load 10.9 ms, first frame 217 ms, syntax-ready wait 12.1 ms.
  - Typing, 120 samples, including `CATransaction.flush`: p50 42.50 ms, p95 43.00 ms, max 43.42 ms.
  - Enter, 30 samples: p50 12.10 ms, max 39.75 ms.
  - Smooth scroll, 240 steps: p50 9.14 ms, p95 16.88 ms, max 325.58 ms.
  - Vertical jump, 40 samples: p50 12.29 ms, p95 47.92 ms, max 1,069.87 ms.
  - `contentSize=(9988.0, 17584.0)`.

  The cap is `LayoutManager.constrainingLineWidth`, which returns `10_000` when wrapping is off (`LayoutManager.swift:163-170`). The same process, on ordinary files, stays under 16 ms (section 4), so this is the long line, not the machine.
- **How to reproduce.** `AUDIT_WRAP=0 AUDIT_CASE=one_line_1mb.json swift test -c release --package-path audit/probes --filter testOpenTypeScroll`.
- **Fix.** Typeset and hit-test only the columns that intersect the viewport, plus a small overscan. Stop syntax highlighting past a column cap on that line. The 10,000 pt cap already admits the line is too expensive to paint in full; the typesetter should honor the visible slice of it.

### Medium

#### F-03 — The app is not sandboxed

- **What's wrong.** The shipping entitlements file is empty. Distribution can turn on the hardened runtime only when a signing identity is present (F-11). The process starts a terminal, Git, Gradle, the JDK and language servers, and Sparkle is in `Info.plist`.
- **Why it matters.** The root `CLAUDE.md` says Umbra is intended for the Mac App Store and that `Penumbra` must stay sandbox-safe. The engine can honor that and the app still cannot ship in the sandbox as it is built today. Direct distribution (Zed, Nova, Sublime) does not need the sandbox; an App Store build does.
- **Evidence (observed).** `Umbra/Resources/Umbra.entitlements` is `<dict/>`. `Scripts/build-app.sh:136-147` signs with `--options runtime` only when `CODESIGN_IDENTITY` is set. Notarization (`:161`) needs Apple ID, password and team ID, which were not available.
- **How to reproduce.** `cat Umbra/Resources/Umbra.entitlements`.
- **Fix.** Decide the channel. For the App Store, a sandboxed target without Sparkle, with user-chosen folders as security-scoped bookmarks, and with helper processes that the sandbox allows. For direct distribution, say so in the entitlements comment and keep the engine free of private API, which it already is.

#### F-04 — CI runs three engine filters, not the suite

- **What's wrong.** The library job builds the package and then runs `WorkbenchSaveTests|TextFileEncodingTests|CompletionAcceptSaveReparseTests`. The grapheme, Emacs, undo and LSP line-number tests are local-only.
- **Why it matters.** The bugs fixed on the two commits ahead of `origin/main` are regressions in those unrun suites. A green CI run would not have caught them.
- **Evidence (observed).** `.github/workflows/editor-ci.yml:77`. Umbra's job (`:169`, `Scripts/ci-umbra-tests.sh`) runs the app suite except live-agent and one stress test. This pass: 61 library tests, 0 failures (`audit/logs/head-unit.log`). The full library suite was not re-run (section 6).
- **How to reproduce.** Read the workflow. Run the filter from section 4.3 locally; it is not what CI runs.
- **Fix.** Add the regression filters that already exist (`GraphemeBoundarySelectionTests`, `DocumentWriterTests`, `EmacsKeyBindingTests`, `LSPLineNumberingTests`, `TimedUndoManagerTests`) to the library job. A later step can run the whole `PenumbraTests` target; it took about 16 minutes this morning on an earlier commit.

#### F-05 — No EditorConfig, and the indent detector is not applied

- **What's wrong.** Nothing reads `.editorconfig`. The engine does detect tabs versus spaces after a parse and stores `detectedIndentStrategy`. Opening a file in Umbra then sets `indentStrategy` from Settings, so a file of 4-space Java is edited with whatever the preference says (the default is spaces, `useSpacesForTab` defaults to true at `IDEPreferences.swift:1276`).
- **Why it matters.** Xcode 16, Zed, Nova and BBEdit apply `indent_style`, `indent_size`, `end_of_line`, `charset`, `insert_final_newline` and `trim_trailing_whitespace` from the repo. VS Code and Sublime do it through an extension that most projects assume. A contributor's editor and the project's convention diverge, and a save can change line endings or indentation the file did not have. Line endings of an already-opened file are preserved (scorecard); the missing piece is the project file that would have chosen them.
- **Evidence (observed).** `rg -il editorconfig Sources Umbra/Sources` → no implementation. `.editorconfig` appears as an unrecognized name in `Tests/PenumbraTests/LanguageIdentifierTests.swift:72`. Detector write: `TextViewState.swift:183`. Preference overwrite: `IDEPreferences.swift:1448`.
- **How to reproduce.** Open a Java file that is indented with tabs while Settings is "spaces". Type Enter. The new line is spaces. Drop an `.editorconfig` with `indent_style = tab` beside it and reopen. The behavior does not change.
- **Fix.** Parse EditorConfig on open (the standard keys only) and apply it ahead of the global preference, with the preference as the fallback when the file has no match. Until that exists, apply `detectedIndentStrategy` when the user has not set an explicit per-file override, so a tabs file stays tabs.

#### F-06 — LSP positions assume UTF-16, and format requests ignore the editor's indent

- **What's wrong.** The client never sends `general.positionEncodings`. Every outgoing `character` is the editor's UTF-16 column. A server that answers in UTF-8 (clangd can, and the spec allows the server to pick when the client does not ask) will place diagnostics and completions on the wrong column once a line contains a non-ASCII character. Separately, every formatting request says 4 spaces, whatever Settings or the file uses.
- **Why it matters.** UTF-16 versus UTF-8 columns are a standing source of "the squiggle is on the wrong token" bugs. Formatting that disagrees with the buffer then fights the next save.
- **Evidence (observed).** `LanguageServerClient.swift:180` (`general: nil`). `lspPosition` copies `line` and `column` (`:978-980`). Adapter columns come from `lspTextLocation` (`PenumbraEditorAdapter.swift:191-197`), which counts only CR/LF/CRLF (`TextView.swift:2386-2390`). That part is tested (`LSPLineNumberingTests`, and `lsp.lineSeparators`). `FormattingOptions(tabSize: 4, insertSpaces: true)` is `LanguageServerClient.swift:380`. No live server was started, so a UTF-8 server was not shown mis-placing a caret. The missing negotiation is the code; the mis-placement is inferred for a server that does not default to UTF-16.
- **How to reproduce.** Read `make` in `LanguageServerClient.swift` around the `InitializeParams`. Format a Go file whose `gofmt` is tabs, or a project whose indent is 2, and compare the returned edits with Settings.
- **Fix.** Advertise `positionEncodings: ["utf-16"]` and keep today's columns, which matches the protocol default and makes the choice explicit. Pass `tabSize` and `insertSpaces` from the text view's `indentStrategy` into `FormattingOptions`.

### Low

#### F-07 — Input-method geometry uses the wrong coordinate space, and an over-long substring is dropped

- **What's wrong.** `characterIndex(for:)` converts the point with `convert(_:from: nil)`, which treats a screen point as a window point. The candidate window and press-and-hold ask with screen coordinates. A point far outside the window returns 0 rather than `NSNotFound`. `attributedSubstring(forProposedRange:)` returns nil when the proposed range runs past the end, instead of the clamped tail.
- **Why it matters.** Marked-text commit itself works (section 3 probes). The geometry is what places the candidate window and what some accessibility clients use to hit-test. A wrong index moves the window or inserts into the wrong character. This pass's Japanese, Korean, dead-key and press-and-hold commits still produced the right text, so the failure is the coordinate query, not composition.
- **Evidence (observed).** `TextInputView+NSTextInputClient.swift:60-62` and `:35-40`. Probe: `firstRect(6)` is a screen rect; `characterIndex` of a point inside that rect returned 11, expected 6; a point at (-5000, -5000) returned 0. `attributedSubstring` of `{2, 100}` on `"hello"` returned nil (`ime.attributedSubstring`). Both tests failed (`head-probes.log`).
- **How to reproduce.** `swift test --package-path audit/probes --filter 'testCharacterIndexForScreenPoint|testAttributedSubstringClampsProposedRange'`.
- **Fix.** Convert with `window.convertFromScreen` before `convert(_:from:)`. Return `NSNotFound` when the point misses the text. Clamp the proposed range to the document and set `actualRange`.

#### F-08 — A writable file in a read-only folder cannot be saved

- **What's wrong.** The writer needs to create a temp file next to the destination. When the directory is not writable, save throws `permissionDenied` and leaves the original bytes alone. There is no fallback that writes the file in place.
- **Why it matters.** A file mode of `0644` inside a directory of `0555` is a real layout (some sync and cache folders). The user can edit and then cannot save, with the buffer still dirty.
- **Evidence (observed).** `readonly.dir.save` in `head-probes.log`: `permissionDenied`, `original intact=true`. The probe calls `XCTFail`. `DocumentWriter` creates the temp in the destination directory.
- **How to reproduce.** `swift test --package-path audit/probes --filter testSaveIntoReadOnlyDirectory`.
- **Fix.** If the destination file is writable and creating the sibling temp fails with `EACCES`, write a temp in `NSTemporaryDirectory`, fsync it, and replace the destination only if the volume allows. If the volume is read-only, keep today's error (`readOnlyVolume` already exists).

#### F-09 — Default line-number colors are below WCAG AA

- **What's wrong.** On the default light and default dark palettes, `lineNumber` against the editor background is under 4.5:1. Syntax colors on those palettes clear 4.5:1. Increase Contrast is not read.
- **Why it matters.** Line numbers are the column people use to navigate. AA is the bar BBEdit and Xcode themes are held to for body text; 3.3:1 fails it.
- **Evidence (observed).** `python3 audit/scripts/contrast.py` → `audit/logs/contrast-head.log`. `defaultLightID` (`hextech-light`) line numbers 3.26:1. `defaultDarkID` (`armada-dark`) 3.73:1. `hextech-dark` line numbers are 5.11:1. `rg accessibilityDisplayShouldIncreaseContrast` → no hits.
- **How to reproduce.** `python3 audit/scripts/contrast.py`.
- **Fix.** Darken the light line-number color and lighten the dark one until the script prints at least 4.5. Add a second pair, or a mix with the label color, when `accessibilityDisplayShouldIncreaseContrast` is set.

#### F-10 — The local-history index is appended in place

- **What's wrong.** Object blobs are written with `Data.write(options: .atomic)`. The event index is `seekToEnd` plus `write` on `index.jsonl`. A crash can tear the last line. The loader skips a line that does not decode.
- **Why it matters.** Local history is the recovery path for a bad agent edit or a refactor. A torn line is tolerated; a crash that corrupts more than the last line is not repaired, and the write is not fsynced.
- **Evidence (observed).** `IDELocalHistoryStore.swift:184-226`. The comment at `:209` documents the skipped torn line. Not crashed on purpose this pass.
- **How to reproduce.** Read `appendToIndex`. The store tests cover the happy path; they were not re-run.
- **Fix.** Append through a temp plus rename of the whole index, or write the line to a side file and record its name in an atomic manifest. Keep the torn-line skip as a reader fallback.

#### F-11 — Hardened runtime is off in the Xcode project, and the release script signs with `--deep`

- **What's wrong.** `Umbra.xcodeproj` sets `ENABLE_HARDENED_RUNTIME = NO` (two configurations, `project.pbxproj:499` and `:525`). `Scripts/build-app.sh` is the release path and passes `--options runtime`, and it passes `--deep` on the app bundle (`:141`). `--deep` is not a substitute for signing each nested code item on its own. Notarization was not run.
- **Why it matters.** A binary that is hardened only on the script path, and only when credentials exist, is easy to ship unsigned from an Xcode archive. Notarization rejects a bundle whose nested helpers were not signed as themselves.
- **Evidence (observed).** The lines above. `build-app.sh:145-146` prints `Skipping codesign` when `CODESIGN_IDENTITY` is empty. This pass did not set it.
- **How to reproduce.** `rg ENABLE_HARDENED_RUNTIME Umbra/Umbra.xcodeproj`. Read `Scripts/build-app.sh` from line 136.
- **Fix.** Turn the hardened runtime on in the Xcode project for Release. Sign the helper, then the frameworks, then the app, without `--deep`. Keep notarization behind the existing credential check.

#### F-12 — Rename and format are not cancelled, and diagnostics are push-only

- **What's wrong.** Cancelling the caller's task sends `$/cancelRequest` for hover, completion, navigation, code actions, semantic tokens, document symbols and code lens. Rename and formatting do not go through that helper, so a closed popup or a second format request leaves the first one running until the server answers. Diagnostics are whatever the server last pushed. A server that only answers `textDocument/diagnostic` (pull) publishes nothing.
- **Why it matters.** A stuck rename or format holds the server's queue. Pull diagnostics are how some current servers report errors after the push model.
- **Evidence (observed).** `cancellableRequest` call sites at `LanguageServerClient.swift:216`, `:241`, `:317`, `:331`, `:344`, `:357`, `:432`, `:485`, `:502`, `:517`, `:724`, `:816`. `requestRename` `:371` and `requestFormatting` `:387` and `:396` call `server.rename` / `server.formatting` / `server.rangeFormatting`. `requestDiagnostics` `:200-202` reads `publishedDiagnostics`. No live server was used.
- **How to reproduce.** Read those functions. A unit test that cancels a rename task and expects `$/cancelRequest` does not exist; the code path is the evidence.
- **Fix.** Route rename and both formatting methods through `cancellableRequest`. When the server advertises `diagnosticProvider`, send `textDocument/diagnostic` and merge it with the push cache.

### Platform gaps grouped (Low)

These are absent relative to a document-based Mac editor (BBEdit, Xcode, Nova). Each is a product choice more than a defect. Evidence is the scorecard in section E: no `NSDocument`, no `noteNewRecentDocumentURL`, no Quick Look, no in-editor text drag, no plugin API, keybindings limited to four presets plus Go to File. Recommended order, if they are wanted: system recents (one `NSDocumentController` call after a successful open), text drag via `NSDraggingSource` on the selection, then a keybinding JSON file in front of a UI.

---

## 4. Benchmarks

### 4.1 Method

Release configuration (`swift test -c release --package-path audit/probes`). Each performance fixture ran in its own process (`AUDIT_CASE` set to one file) so a previous 10 MB undo could not inflate the footprint. `AUDIT_WRAP=0` (wrapping off, matching Umbra's default). The harness turns on line numbers, folding, the minimap, method separators, sticky lines and Metal (`PerformanceProbes.swift`).

A sample is: send the key or set `contentOffset`, `layoutSubtreeIfNeeded`, `displayIfNeeded`, `CATransaction.flush`. That is the main thread through a Core Animation flush. It is not a photon measurement (section 6).

Typing is 120 inserts of `x` at the middle of the document. Enter is 30 returns. Smooth scroll is 240 steps of 30 pt. Jumps are 40 random vertical offsets. The syntax-ready column is how long the probe waited for `isSyntaxTreeReady` after the first frame. A 0.0 means the flag was already set; it is not a measurement of a full-document rehighlight.

Targets: typing under 16 ms; consistently over 50 ms is a problem. One display frame on this 120 Hz panel is 8.3 ms.

Fixtures (bytes on disk): `large_10mb.java` 10,486,510 (363,515 lines), `lines_100k.java` 2,875,787 (100,000 lines), `one_line_1mb.json` 1,048,632 (1 line), `emoji_combining.txt` 2,097,379 (8,765 lines).

### 4.2 Results (this commit, release, wrap off)

| Fixture | Load / first frame | Syntax-ready wait | Typing p50 / p95 / max (with run loop) | Enter p50 / max | Smooth p95 / max | Jump p95 / max | Footprint after ready |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10 MB Java | 57 / 239 ms | 0.0 ms | 5.23 / 6.39 / 11.28 ms | 7.58 / 11.02 ms | 9.78 / 10.45 ms | 17.20 / 17.62 ms | +58 MB |
| 100k lines | 20 / 203 ms | 0.0 ms | 5.79 / 7.87 / 9.31 ms | 7.16 / 8.97 ms | 9.82 / 10.47 ms | 17.20 / 17.61 ms | +52 MB |
| 2 MB emoji | 16 / 228 ms | 0.0 ms | 5.46 / 6.23 / 6.55 ms | 5.25 / 9.21 ms | 9.37 / 10.09 ms | 19.30 / 29.49 ms | +58 MB |
| 1 MB line | 11 / 217 ms | 12.1 ms | 42.50 / 43.00 / 43.42 ms | 12.10 / 39.75 ms | 16.88 / 325.58 ms | 47.92 / 1,069.87 ms | +96 MB |

10 MB replace-all then undo, separate process: replace 1,901 ms, undo 11,625 ms, text identical to the fixture (`PROBE undo.large`).

Ordinary files meet the typing target. The 1 MB line does not. Its jump max is the stall in F-02. The 10 MB undo is F-01.

### 4.3 Builds and tests this pass

| Run | Result |
| --- | --- |
| `swift test --filter 'GraphemeBoundarySelectionTests\|DocumentWriterTests\|EmacsKeyBindingTests\|TextFileEncodingTests\|TimedUndoManagerTests\|LSPLineNumberingTests'` | Built the root package for debugging. 61 tests, 0 failures, 2.4 s (`audit/logs/head-unit.log`). |
| Audit probes, debug: `EditingProbes`, `FileIOProbes`, `CrashProbes`, skipping the 10 MB undo | 31 tests, 1 skipped (`AUDIT_FULL_VOLUME` unset), 3 failures (`audit/logs/head-probes.log`). Failures are F-07 (two) and F-08. The interior-caret test passed. |
| Audit probes, release: 10 MB undo, then each fixture alone | All five invocations passed. Times are section 4.2. |
| `python3 audit/scripts/contrast.py` | `audit/logs/contrast-head.log`. Two line-number pairs under 4.5:1. |
| Full root suite, full Umbra suite, `xcodebuild`, a live language server | Not run. |

---

## 5. Prioritized roadmap

### Quick wins (under a day each)

1. **F-07** Convert `characterIndex(for:)` from screen coordinates, return `NSNotFound` on a miss, and clamp `attributedSubstring`.
2. **F-09** Raise the two default line-number colors to at least 4.5:1.
3. **F-12** Route rename and formatting through `cancellableRequest`.
4. **F-06** Pass `indentStrategy` into `FormattingOptions`. Advertise `positionEncodings: ["utf-16"]`.
5. **F-04** Add the 61-test filter from section 4.3 to `editor-ci.yml`.
6. **F-08** In-place save when the file is writable and the directory is not.

### Medium (days to a couple of weeks)

1. **F-05** EditorConfig for `indent_style`, `indent_size`, `end_of_line`, `charset`, `insert_final_newline`, `trim_trailing_whitespace`. Until then, apply `detectedIndentStrategy` when Settings has no per-file override.
2. **F-12** Pull diagnostics when the server advertises them.
3. A keybindings file for per-command rebinding.
4. System recents, Quick Look, text drag, an `umbra` launcher.
5. Increase Contrast variants of the default themes.
6. **F-10** Atomic local-history index. **F-11** Hardened runtime on in the Xcode Release configuration, and sign nested code without `--deep`.

### Architectural

1. **F-01** Bulk line-index rebuild, or a snapshot swap, for a large undo and a large paste.
2. **F-02** Viewport-bounded typesetting of very long lines, and a column cap on highlighting.
3. **F-03** Pick the distribution channel. An App Store target is a sandboxed app without Sparkle.
4. An extension point, if matching VS Code, Nova or Zed on language support matters. The language-server catalog already covers part of it.

---

## 6. Unverified

| Item | Why |
| --- | --- |
| Disk-full save | `testSaveOnFullDisk` needs `AUDIT_FULL_VOLUME`. The code maps `ENOSPC` to `diskFull`. |
| Full `PenumbraTests` and `UmbraTests` on `ebb570e6` | Not re-run. Morning logs, started 10:36 and 10:53, are before this commit (12:44). They record 5,819 root tests, 0 failures, 25 skipped (`audit/logs/test-root-full.log:13973`) and 3,637 Umbra tests, 99 skipped, 1 failure (`test-umbra-full.log:9665`). The failure was `SwiftModelTests.testRepositorySwiftFilesStayWithinTheSyntaxProblemCeiling`. Those counts are not a result for `ebb570e6`. |
| Umbra GUI (status bar, the read-only prompt, Find panel, Git, terminal, debugger) | No interactive app session. Behavior of those windows is inferred from the sources named in the scorecard. |
| VoiceOver | No accessibility client was driven. The text-area override is present. |
| LSP with a live server | Cancellation, line numbers and the initialize params were read in code and, for line numbers, tested. No sourcekit-lsp or typescript-language-server process was started, so a UTF-8 server was not shown mis-placing a column, and latency was not measured. |
| Whether a piece-tree buffer can hold an unpaired surrogate and still save | `documentTextIntegrity` does not scan a piece tree (`StringView.swift:215-216`). The public setter and `replaceText` snap. A direct `stringView.replaceText` was tested only on the small contiguous buffer. |
| Click-to-corrupt on glyphs other than one ZWJ family | The 141-point sample stayed on boundaries. `closestIndex` still returns Core Text's index (`LineController.swift:903`). The setter snaps afterwards, which is what the interior-caret probe measured. |
| `PerfHarness enter-session` on this commit | Not run. The release probes are the typing and scroll numbers for this commit. |
| Code coverage | `--enable-code-coverage` was not run. |
| `xcodebuild` of `Umbra.xcodeproj` | Not run. CI uses SwiftPM. |
| Notarization | `build-app.sh` notarizes only with Apple credentials, which were not available. |
| Typing latency to photons | Measurements stop at the Core Animation flush. |
| Bracket matching, auto-pairs, folding, and Enter indent as keystrokes | Present in the engine and in existing tests. This pass did not drive those commands. |
| SwiftLint on the tree | The binary is not installed (`which swiftlint` → not found). |

---

## Appendix — Project map

**Platforms and UI (observed).** Two SwiftPM packages. The root package (`Package.swift`, tools 6.0) targets macOS 14 and builds in Swift 6 language mode (`Package.swift:10`; vendored `PenumbraLuna` is Swift 5). `Umbra/Package.swift` targets macOS 26, also Swift 6, and depends on the root package by path. The editor is AppKit: `TextView` is a clip-view-backed scroll view (`Sources/Penumbra/TextView/Core/TextView.swift`) and `TextInputView` implements `NSTextInputClient`. Layout is Core Text (`LineTypesetter`). Paint is Core Graphics or a Metal glyph atlas. The app chrome is SwiftUI (`IDETextViewRepresentable`). This is not `NSTextView`, TextKit 2, STTextView or CodeEditTextView. The tree is a Runestone fork.

**Text engine (observed).**

- **Buffer.** `StringView` is a piece tree over a private file mapping, plus an add buffer, for file-backed documents. Small and untitled buffers use `NSMutableString` until 256 KB. The buffer is UTF-8. Public offsets are UTF-16.
- **Lines.** `LineManager` is a red-black tree (`PackedLineIndex`).
- **Selection.** `GraphemeBoundary.snap` runs from `sanitizedSelection` on assignment and from `replaceText` before the buffer changes (`TextInputView.swift:3601`, `GraphemeBoundary.swift`).

**Data flow.** Disk → `DocumentLoader` (BOM, then UTF-8, then `TextFileEncoding.guess`) → `TextViewState` → `TextView.setState` → layout of visible rows → draw. Edits go through `TextInputView.replaceText`. `PenumbraEditorAdapter` publishes a `Document` snapshot to `EditorIntelligence`. Save: `DocumentWriter` resolves a symlink, refuses a read-only file unless asked, refuses `corruptText` when the integrity snapshot says so, writes a temp, fsyncs, renames, fsyncs the directory.

**Threading (observed).** `TextView` and `TextInputView` are main-actor. The default keystroke parse is deferred (`PenumbraSyncKeystrokeParse` defaults off). LSP and indexing run off the main actor. `LSPRequestTransport` is the cancellation path for the requests listed in F-12.

**Languages (observed).** Tree-sitter packs: Bash, C, C++, Diff, GitIgnore, Go, HTTP, Java, Kotlin, Mermaid, Rust, SQL, Swift, TOML, plus GraphQL, Markdown, CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML. Semantic engines: Java (`JavaIntelligence`, tree-sitter plus `javac`), Swift (tree-sitter, swift-syntax for inspections, SourceKit-LSP when the folder is trusted), TypeScript (tree-sitter plus typescript-language-server when a `package.json` or `tsconfig.json` is present). Other catalog servers are described in `docs/LANGUAGE_SERVERS.md`.

**Build and tests.** SwiftPM for the libraries and the app. `Scripts/build-app.sh` signs and notarizes when credentials are set. Tests: `Tests/PenumbraTests` (327 `*Tests.swift` files) and `Umbra/Tests/UmbraTests` (334). CI: `.github/workflows/editor-ci.yml` on an `xcode-27` runner.
