# Umbra / Penumbra — editor audit against VS Code, Xcode, Sublime Text, Nova, Zed and BBEdit

Audit date: 2026-11-30. Revision under test: `0c1d19f2` ("WIP: EditorConfig, keybindings, line/typeset fixes, head-check logs"), which is `main`, three commits ahead of `origin/main`.

The previous draft of this file scored `ebb570e6` and still described EditorConfig as missing. That commit is the parent of this one. This pass re-measured `0c1d19f2`. No product source file was edited. Logs: `audit/logs/head2-probes.log`, `audit/logs/head2-unit.log`, `audit/logs/head2-perf.log`, `audit/logs/contrast-head2.log`, `audit/logs/head2-umbra-build.log`.

Machine: Apple M1 Pro, 32 GB (`hw.memsize` = 34359738368), macOS 27.2.1 (`26B131`).

Conventions:

- **Observed** — run, measured, or read at the cited line on this revision.
- **Inferred** — drawn from observed facts, and not itself exercised in the app UI.
- **Unverified** — not checked; listed in section 6.

Probe tests live in `audit/probes` (its own package, depending on the root package by path). They drive a real `TextView` in a real `NSWindow`, with key events sent through the window. Fixtures come from `audit/fixtures/generate.py`.

---

## 1. Executive summary

**Verdict.** On ordinary source files this is a fast editor, in the same class as Sublime Text and Nova for typing, and broader than either of those (and than BBEdit) once Git, the debugger, the terminal, the test runner and the agent are counted. The two hot-path stalls from the parent draft are gone on this commit: undoing a whole-document replace of a 10 MB file takes 57 ms, and jumping inside a 1 MB line takes about 36 ms. What remains on that line is a steady 37 ms of typing, over a frame and under the 50 ms problem line. EditorConfig, input-method geometry, the read-only-folder save, default line-number contrast, and LSP cancellation are in the tree and the probes that cover them passed.

| Area | Score (0–10) | One-line reason |
| --- | --- | --- |
| A. Core editing | 9 | Grapheme carets, Emacs bindings, IME, encodings and line endings hold; EditorConfig's standard keys are applied. Indent guides are absent, and `charset` is a save-time rule. |
| B. Code intelligence | 8 | Incremental tree-sitter, native Java/Swift/TypeScript, cancelled rename and format, and pull diagnostics. Format options are the global tab preference taken when the server starts. `positionEncodings` cannot be sent. |
| C. Performance | 8 | Release, wrap off: typing p95 is 5–7 ms on a 10 MB file, 100k lines and a 2 MB emoji file. A 10 MB undo is 57 ms. A 1 MB line types at 37 ms; its vertical jump max is 36 ms. |
| D. Reliability | 8 | Saves are temp file, fsync, rename, directory fsync, with a temp-directory fallback when the folder is read-only. Local history rewrites its index atomically. Disk-full was not exercised. |
| E. Platform | 7 | AppKit text view, SwiftUI chrome, tabs, Dark Mode, system recents, in-editor text drag. Release turns on the hardened runtime. The app is unsandboxed by a written decision. No `NSDocument`, no Quick Look. |
| F. Accessibility | 7 | Default syntax colors and line numbers clear WCAG AA. Increase Contrast swaps line numbers to the text color. Reduce Motion and zoom are implemented. VoiceOver was not driven. |
| G. Developer workflow | 8 | Terminal, Git gutter and blame, run/test, a DAP debugger and an agent are in the app sources. A `keybindings.json` file rebinds editor actions. No plugin API. Not launched end to end this pass. |
| H. Code quality | 8 | Buffer, intelligence and app are separate packages. Swift 6 language mode. 65 targeted tests passed. CI runs that regression filter and still omits `EditorConfigTests` and `BulkLineEditTests`. SwiftLint is not on this machine. |

**Top 5 risks**

1. **A 1 MB line types at a steady 37 ms (Medium, observed).** Under the 50 ms problem line, over the 16 ms frame target on every sample. A horizontal jump in that line peaked at 111 ms. The vertical jump that took 1.07 s on the parent commit now peaks at 36 ms.
2. **LSP formatting does not follow the file's indent (Medium, observed in code).** `IDELanguageServerHost` reads `com.umbra.editor.tabWidth` and `useSpacesForTab` once, when the server starts. A file whose EditorConfig says tabs is typed with tabs and formatted with the global preference.
3. **CI does not run the new EditorConfig or bulk-line tests, or the full suites (Medium, observed).** The grapheme, writer, Emacs, undo and LSP line filters are in the library job. `EditorConfigTests` and `BulkLineEditTests` are not. A green CI run would not have compiled those two files' assertions.
4. **The shipping app is unsandboxed, and the root guide still describes an App Store app (Low, observed).** `Umbra.entitlements` is an empty dictionary with a comment that direct distribution is the channel. `CLAUDE.md` still says Umbra is intended for the Mac App Store. The engine stays on public APIs.
5. **EditorConfig `charset` changes the save, and opening still auto-detects (Low, observed in code).** `max_line_length` is ignored. A project that relies on the charset key to reopen a file will not get that behavior until save.

---

## 2. Scorecard

Status: **Present**, **Partial**, **Missing**, **Broken**. Severity applies to the gap.

### A. Core editing

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| ←/→ and ⌫ over grapheme clusters | Present | — | `unicode.arrows` / `unicode.backspace`: `inside-cluster stops=[]`, `loneSurrogate=false` (`audit/logs/head2-probes.log`). |
| ↑/↓ over grapheme clusters | Present | — | `unicode.vertical: inside-cluster stops=[] of 54`. Typing after ↑ saves valid UTF-8 (`unicode.verticalThenType`). |
| Caret assigned to a raw UTF-16 offset inside a cluster | Present | — | `unicode.interiorCaret`: assigned offset 1, caret stayed at 0. Setter: `sanitizedSelection` (`TextInputView.swift:2531-2536`) calls `GraphemeBoundary.snap` (`GraphemeBoundary.swift:9`). `GraphemeBoundarySelectionTests` passed inside the 65-test run (`head2-unit.log`). |
| Mouse hit-testing on one ZWJ family | Present (this sample) | — | `unicode.mouseHit`: 141 x positions, `inside-cluster hits=[]`. |
| Standard Mac bindings and Emacs ⌃A/E/K/F/B/T/N/P/D/H | Present | — | `emacs.failures: []` (`head2-probes.log`). |
| Undo/redo, IME commit as one step, multi-caret undo, caret-move ends the group | Present | — | `ime.japanese` undo steps `[""]`, `undo.caretMove` leaves `hello`, `undo.multicaret` restores three carets, `undo.depth` undoes 300 edits. |
| Undo of a whole-document replace | Present | — | Release: replace 41.2 ms, undo 57.0 ms, text identical (`PROBE undo.large`, `head2-perf.log`). Threshold: `TextEditHelper.bulkLineEditThreshold` = 2,048 (`TextEditHelper.swift:20`). |
| Unicode text, RTL, CJK display | Present | — | `unicode.rtl` moves in logical order. Visual-order movement, which `NSTextView` does through RTL runs, is not implemented. Informational. |
| IME commit (Japanese, Korean, press-and-hold, dead keys, several carets) | Present | — | `ime.japanese`, `ime.korean`, `ime.pressAndHold` (`café`), `ime.deadKey` (`café`), `ime.multicaret` text `aか\nbか`. |
| IME geometry (`characterIndex(for:)`, `attributedSubstring`) | Present | — | `ime.characterIndex`: screen point returned 6, expected 6; a point far outside returned `NSNotFound`. `ime.attributedSubstring` of `{2, 100}` on `"hello"` returned `"llo"`. Both tests passed. |
| Line endings (LF, CRLF, CR) detected and kept on Enter and paste | Present | — | `crlf.enter` bare LFs = 0; `cr.enter` LFs = 0; `crlf.paste` bare LFs = 0. |
| Encodings (UTF-8, BOM, UTF-16 LE/BE, Windows-1252) and a file with no trailing newline | Present | — | Eight round-trips in `head2-probes.log`, including `no_trailing_newline.txt`. |
| Tabs, spaces, indent width, auto-indent | Present | — | `IDEPreferences.indentStrategy(for:)` (`IDEPreferences.swift:1454-1478`): EditorConfig, then `detectIndentStrategy()`, then the preference. Enter indent is `EnterController`. Not re-probed as a keystroke this pass. |
| EditorConfig | Present | — | `EditorConfig.swift` reads `indent_style`, `indent_size`, `tab_width`, `end_of_line`, `charset`, `insert_final_newline`, `trim_trailing_whitespace`. `EditorConfigTests` passed. |
| EditorConfig `charset` on open, and `max_line_length` | **Partial** | Low | F-05. `charset` is applied in `WorkbenchDocument.save` (`WorkbenchDocument.swift:325-332`). Nothing reads it in `load`. `max_line_length` falls through `default` (`EditorConfig.swift:198-199`). |
| Multi-cursor, column selection, find/replace (regex), project search | Present | — | Regex replace of `(b)` → `[$1]x` yields `a[b]xc`. The `$999…x` replacement survived (`crash.*` in `head2-probes.log`). Project search: `Sources/EditorIntelligence/Search/ProjectSearchEngine.swift`. |
| Bracket matching, auto-pairs, comments, move/duplicate line, folding | Present | — | Implemented in `Sources/Penumbra` (see `Sources/Penumbra/CLAUDE.md`). Not re-driven as keystrokes this pass. |
| Indentation guides | Missing | Low | `rg -i 'indentGuide\|indentationGuide'` over `*.swift` → no hits. |

### B. Code intelligence

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Syntax highlighting | Present | — | Incremental tree-sitter. Grammar packs in `Package.swift:25-48`, plus CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML, GraphQL, Markdown. |
| LSP document versioning and incremental sync | Present | — | `LanguageServerClient.notifyEdited` sends ranged changes when the server's UTF-16 length matches. Not re-executed against a live server. |
| LSP position encoding | **Partial** | Low | F-06. Outgoing positions are UTF-16 via `lspTextLocation` (`TextView.swift:2389-2390`). `general` is `nil` (`LanguageServerClient.swift:196-199`). The comment records that `GeneralClientCapabilities` has no `positionEncodings` field and that the spec's default is UTF-16. |
| LSP line numbering vs U+2028/2029/0085 | Present | — | Editor row 4, `lspTextLocation` line 1 (`lsp.lineSeparators`). `LSPLineNumberingTests` passed. |
| LSP request cancellation, including rename and format | Present | — | `requestRename` (`LanguageServerClient.swift:407-409`) and `requestFormatting` (`:425`, `:436`) call `cancellableRequest`. |
| Diagnostics, including pull | Present | — | `requestDiagnostics` (`:223-237`) returns the push cache, and when `diagnosticProvider` is set also sends `textDocument/diagnostic`. No live server. |
| Formatting options follow the buffer | **Partial** | Medium | F-06. Options come from `formattingStyle` (`:418`). The host sets that from `UserDefaults` at server start (`IDELanguageServerHost.swift:182-207`), not from `textView.indentStrategy`. |
| Outline, go to symbol, fuzzy go to file | Present | — | `QuickOpenFileRanker.swift`, `FuzzyMatcher.swift`, Structure via `LanguageServiceRegistry`. Not re-exercised in the UI this pass. |
| Native Java / Swift / TypeScript intelligence | Present | — | `Sources/JavaIntelligence`, `SwiftIntelligence`, `TypeScriptIntelligence`. |

### C. Performance

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Open + first frame, ordinary files | Present | — | Release, wrap off: 10 MB Java load 55 / first frame 233 ms; 100k lines 20 / 194 ms; emoji 15 / 241 ms. Section 4. |
| Typing on ordinary files | Present | — | p95 with a run-loop turn: 5.6 ms (10 MB), 7.4 ms (100k lines), 5.2 ms (emoji). Under 16 ms. |
| Typing on a 1 MB line | Partial | Medium | F-02. p50 36.8 ms, p95 37.3 ms, max 38.2 ms. |
| Scrolling ordinary files | Present | — | Smooth p95 ≈ 9.2–9.8 ms. Jump max 22 ms (10 MB), 18 ms (100k), 27 ms (emoji). |
| Scrolling inside a 1 MB line | Present | — | Vertical jump max 35.8 ms (parent commit: 1,070 ms). Smooth max 38.4 ms. One horizontal jump reached 111 ms (p95 27.4 ms). |
| Undo of a large edit | Present | — | Replace 41.2 ms, undo 57.0 ms (parent: 1,901 ms and 11,625 ms). |
| Memory vs file size | Present | — | After the syntax-ready wait, versus process start: 10 MB Java +58 MB, 100k lines +51 MB, emoji +58 MB, 1 MB line +73 MB. |
| Keystroke work bounded by the viewport | Present | — | `docs/PERFORMANCE_RULES.md`. Long lines past 12,000 UTF-16 units typeset a window (`LineController.swift:23-27`). This pass did not re-run `PerfHarness`. |

### D. Reliability

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Atomic save (temp, fsync, rename, directory fsync) | Present | — | `DocumentWriter.write` (`DocumentWriter.swift:136-151`, `writeUTF8` from `:200`). `DocumentWriterTests` passed (21 tests in `head2-unit.log`). |
| Refusing an editor-split character | Present (contiguous buffer) | — | `DocumentTextIntegrity.blocksSave` (`DocumentWriter.swift:43-45`). A file-backed piece tree is not scanned (`StringView.swift:207-208`). |
| Symlinks | Present | — | `symlink.save: link still a symlink=true; target updated=true`. |
| Read-only files | Present | — | Engine throws `readOnlyFile` (`readonly.file.save`). |
| Read-only folder | Present | — | `readonly.dir.save: save succeeded`. Fallback: `writeViaTemporaryDirectory` when creating the sibling temp throws `permissionDenied` (`DocumentWriter.swift:217-224`). |
| Disk full | Partial | — | `failure` maps `ENOSPC`/`EDQUOT` to `diskFull` (`DocumentWriter.swift:566`). `testSaveOnFullDisk` skipped (`AUDIT_FULL_VOLUME` unset). |
| Autosave and crash recovery | Present | — | `Umbra/Sources/Umbra/Recovery/`. A full-app crash was not reproduced. |
| External changes | Present | — | Content hash in `IDEOpenDocumentDiskSync.swift`. Not re-probed this pass; that file is unchanged on `0c1d19f2` (`git show --stat`). |
| Large files and binary files | Present | — | 50 MB degraded / 500 MB read-only (`LargeFilePolicy.swift:48-49`). Binary open refused: `invalidEncoding` (`binary.open`). Umbra routes sniffed binaries to the hex editor. |
| Local-history index | Present | — | `appendToIndex` rewrites the whole index with `Data.write(options: .atomic)` (`IDELocalHistoryStore.swift:213-230`). A torn line from an older build is still skipped (`:209`). The write errors are `try?`. |
| Swift 6 language mode | Present | — | `.swiftLanguageMode(.v6)` (`Package.swift:10`, `Umbra/Package.swift:13`). The filtered test build compiled in that mode. |

### E. Platform

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Document model | Missing (`NSDocument` subclass), custom equivalent Present | Low | `rg 'class .*NSDocument'` over `*.swift` → no hits. Workspace, save and recovery are custom. |
| Recents | Present | — | `NSDocumentController.shared.noteNewRecentDocumentURL` (`IDEWindowRegistry.swift:258`, `IDEWorkspace.swift:1425`). |
| Window restoration, tabs, full screen, Dark Mode | Present | — | `IDESessionStore.swift`; `IDERootView.swift` tabbing; `ThemeCatalog.swift`. |
| Services | Present | — | `validRequestor` (`TextInputView+NSTextInputClient.swift:74-79`). |
| Drag and drop of files | Present | — | `.onDrop(of: [.fileURL])` on `IDERootView`. |
| Drag and drop of text in the editor | Present | — | `TextInputView` conforms to `NSDraggingSource` (`TextInputView+MouseKeyboard.swift:878`). A 4 pt drag inside a non-empty selection calls `beginTextDrag` (`:86-96`). Not driven with a real drag this pass. |
| Quick Look | Missing | Low | `rg QLPreview` over `*.swift` → no hits. |
| Command-line document open | Partial | Low | `IDEWorkspace` reads `--open` and `--open-folder` (`IDEWorkspace.swift:1159-1166`). There is a headless `umbra-agent` (`Umbra/Package.swift:34`). No `umbra` opener binary. |
| `open -a` | Present | — | `IDEAppDelegate.application(_:open:)`. Not launched this pass. |
| Sandbox | Missing, documented | Low | F-03. |
| Hardened runtime | Present on Release | — | `ENABLE_HARDENED_RUNTIME = YES` on the Release configuration (`project.pbxproj:525`). Debug is `NO` (`:499`). `Scripts/build-app.sh:137-148` signs nested items, then the helper, then the app, with `--options runtime`, and does not pass `--deep`. Notarization was not run. |

### F. Accessibility

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Font scaling | Present | — | Editor zoom in `IDEPreferences`. This is a point size, not `NSFont.preferredFont`. |
| Contrast (WCAG AA 4.5:1) | Present | — | `audit/logs/contrast-head2.log`. `defaultLightID` line numbers 5.10:1. `defaultDarkID` 4.96:1. `hextech-dark` 5.11:1. Invisible-character glyphs are under 3:1 on every palette (they are meant to be faint). |
| Increase Contrast | Present | — | `IDEEditorTheme.rebuild` calls `palette.withIncreasedContrast()` when `accessibilityDisplayShouldIncreaseContrast` is set (`IDEEditorTheme.swift:23-24`). That variant sets `lineNumber` to the text color (`ThemePalette.swift:153-160`). |
| Reduce Motion | Present | — | `MotionPreference.swift` reads `accessibilityDisplayShouldReduceMotion`. |
| VoiceOver | Partial | — | `TextInputView+Accessibility.swift` returns `.textArea`. VoiceOver itself was not run (section 6). |

### G. Developer workflow

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Terminal, Git, build/run, debugger, AI | Present | — | `Umbra/Sources/Umbra/Terminal`, `Git`, `Run`, `Debug`, `Agent`. Not launched end to end this pass. `swift build --package-path Umbra` completed (`head2-umbra-build.log`, 22 s, incremental). |
| Extensibility | Missing | Low | No editor plugin API. Language servers are a catalog under `Umbra/Sources/Umbra/LanguageServers/`. |
| Settings and keybindings | Present | — | Four presets (`IDEPreferences.swift:2088-2092`). `IDEKeybindingFile` applies `~/Library/Application Support/Umbra/keybindings.json` after the preset (`IDEKeybindingFile.swift:3-30`, called from `IDEPreferences.keymap` at `:647`). A missing file leaves the preset unchanged. |

### H. Code quality

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Layer separation | Present | — | `EditorIntelligence` depends on nothing (`Package.swift:138`). The adapter is `PenumbraEditorAdapter.swift`. |
| Tests for grapheme, save, EditorConfig, bulk lines | Present | — | `head2-unit.log`: 65 tests, 0 failures. |
| Full suite on this commit | Partial | — | Not re-run. Morning logs are for a commit before `ebb570e6` (section 6). |
| CI | Partial | Medium | F-04. `.github/workflows/editor-ci.yml:77` runs the grapheme, writer, Emacs, undo and LSP line filters. It does not name `EditorConfigTests` or `BulkLineEditTests`. |
| Linting | Partial | Low | `.swiftlint.yml` exists. `command -v swiftlint` → not found. No workflow runs it. No SwiftFormat config. |
| `try!` and `fatalError` on user paths | Present (contained) | — | Eight `try!` in `Sources/Penumbra`, all `NSRegularExpression` literals in Markdown preview. Three in `Umbra/Sources/Umbra`, the same pattern. `DocumentWriter` and `DocumentLoader` have none. `fatalError` on the text view is `init(coder:)` and a handful of internal type checks (`LayoutManager.swift:1119`, `TextInputView.swift:3306`). |
| Documentation | Present | — | Per-area `CLAUDE.md`, `docs/PERFORMANCE_RULES.md`, `docs/ADDING_A_LANGUAGE.md`. |
| Dependencies | Present | — | `Package.resolved`: LanguageClient 0.8.2, LanguageServerProtocol 0.14.2, JSONRPC 0.9.2, swift-syntax 603.0.2. |

---

## 3. Detailed findings

### 3.0 Closed on this revision

Confirmed on `0c1d19f2`. These were open in the draft that scored `ebb570e6`.

| What was wrong | Evidence it is closed |
| --- | --- |
| Undoing a whole-document replace of a 10 MB file blocked the main thread for 11.6 s | `PROBE undo.large`: replace 41.2 ms, undo 57.0 ms, `restored identical=true`. `TextEditHelper.replaceText` rebuilds the line index when the edit spans more than 2,048 lines (`TextEditHelper.swift:47-56`). `BulkLineEditTests` 2/2 passed. |
| A vertical jump inside a 1 MB line stalled for about a second | Same harness, wrap off: jump max 35.8 ms, smooth max 38.4 ms (parent: 1,070 ms and 326 ms). `LineController` typesets a window past 12,000 UTF-16 units (`LineController.swift:23-27`). |
| EditorConfig was absent, and detected indent was discarded | `EditorConfig.settings(for:)` and `IDEPreferences.indentStrategy(for:)` (`IDEPreferences.swift:1454-1478`). `EditorConfigTests` passed. |
| `characterIndex(for:)` treated a screen point as a window point, and `attributedSubstring` dropped an over-long range | `ime.characterIndex` and `ime.attributedSubstring` in `head2-probes.log`. Both tests passed. |
| A writable file in a read-only folder could not be saved | `readonly.dir.save: save succeeded`. |
| Default line numbers were 3.26:1 and 3.73:1 | `contrast-head2.log`: 5.10:1, 4.96:1, 5.11:1. Zero foregrounds under 4.5:1 besides invisible-character glyphs. |
| The local-history index was appended in place | `rewriteIndex` writes the whole file with `.atomic` (`IDELocalHistoryStore.swift:220-230`). |
| Rename and format were not cancelled, and diagnostics were push-only | `cancellableRequest` at `LanguageServerClient.swift:407`, `:425`, `:436`. `requestDiagnostics` sends `textDocument/diagnostic` when the server advertises it (`:226-232`). |
| Release signing used `--deep`, and both Xcode configurations left the hardened runtime off | `build-app.sh:139-148` signs nested code, then the app. Release `ENABLE_HARDENED_RUNTIME = YES` (`project.pbxproj:525`). Debug stays `NO`. |
| No system recents, no in-editor text drag, no Increase Contrast, one rebindable action | `noteNewRecentDocumentURL` (`IDEWindowRegistry.swift:258`). `NSDraggingSource` (`TextInputView+MouseKeyboard.swift:878`). `withIncreasedContrast()` (`IDEEditorTheme.swift:23`). `IDEKeybindingFile`. |

### Medium

#### F-02 — A 1 MB line types at 37 ms

- **What's wrong.** With wrapping off, typing in the middle of a single 1 MB line takes about 37 ms on every sample, including the Core Animation flush. Vertical scrolling of that line stays under 40 ms. One of forty horizontal jumps took 111 ms.
- **Why it matters.** Minified JSON and generated one-line files are common. The audit target is under 16 ms from keystroke to a flushed frame. 37 ms misses a frame on every sample and stays under the 50 ms line this audit treats as a problem. The parent commit's one-second vertical stall is gone, so this is the residue.
- **Evidence (observed).** Isolated release run, `AUDIT_WRAP=0 AUDIT_CASE=one_line_1mb.json`, `audit/logs/head2-perf.log`:

  - Open: load 9.8 ms, first frame 207 ms, syntax-ready wait 18.3 ms.
  - Typing, 120 samples, including `CATransaction.flush`: p50 36.81 ms, p95 37.30 ms, max 38.16 ms.
  - Enter, 30 samples: p50 12.08 ms, max 36.58 ms.
  - Smooth scroll, 240 steps: p50 26.47 ms, p95 33.26 ms, max 38.38 ms.
  - Vertical jump, 40 samples: p50 26.94 ms, p95 35.03 ms, max 35.77 ms.
  - Horizontal jump, 40 samples: p50 26.56 ms, p95 27.42 ms, max 110.89 ms.
  - `contentSize=(9988.0, 17584.0)`.

  `LayoutManager.constrainingLineWidth` still returns `10_000` when wrapping is off (`LayoutManager.swift:163-170`). Ordinary files in the same processes stay under 16 ms (section 4).
- **How to reproduce.** `AUDIT_WRAP=0 AUDIT_CASE=one_line_1mb.json swift test -c release --package-path audit/probes --filter testOpenTypeScroll`.
- **Fix.** Keep the viewport window, and stop the keystroke from rebuilding a window as wide as the 10,000 pt cap. Highlight and hit-test the columns that intersect the viewport plus a small overscan. The horizontal-jump outlier is one sample; measure it again after the typeset window shrinks before treating it as its own bug.

#### F-06 — Format options ignore the file, and position encoding is implicit

- **What's wrong.** Every formatting request uses `formattingStyle`, and the host sets that style from two `UserDefaults` keys at the moment the language server process starts. EditorConfig and `detectIndentStrategy()` change `textView.indentStrategy` later and do not update the server. Separately, `InitializeParams.general` is `nil` because this revision of `GeneralClientCapabilities` has no `positionEncodings` field. Columns the editor sends are UTF-16.
- **Why it matters.** A Java file whose `.editorconfig` says `indent_style = tab` is typed with tabs (`IDEPreferences.indentStrategy`) and then reformatted with spaces when the global preference is spaces. The two disagree on the next save. For positions, the LSP spec's default when the client omits the field is UTF-16, which matches this editor. A server that picks UTF-8 anyway will place diagnostics on the wrong column once a line contains a non-ASCII character. That mis-placement was not shown against a live server.
- **Evidence (observed).** `FormattingOptions(tabSize: formattingStyle.tabSize, insertSpaces: formattingStyle.insertSpaces)` at `LanguageServerClient.swift:418`. Host: `IDELanguageServerHost.swift:182-207` (`com.umbra.editor.tabWidth`, `com.umbra.editor.useSpacesForTab`). `general: nil` and the comment at `LanguageServerClient.swift:196-199`. `lspTextLocation` at `TextView.swift:2389-2390`, tested by `LSPLineNumberingTests` and `lsp.lineSeparators`.
- **How to reproduce.** Read those lines. Format a buffer whose EditorConfig indent differs from Settings, after the server is already running, and compare the returned edits with what Enter inserts.
- **Fix.** Set `formattingStyle` from the text view's `indentStrategy` on each format request, so EditorConfig and the detected indent win. When the Language Server Protocol package grows a `positionEncodings` field, send `["utf-16"]`. Until then the omission matches the spec default.

#### F-04 — CI omits the tests this commit added

- **What's wrong.** The library job builds the package and runs `WorkbenchSaveTests|TextFileEncodingTests|CompletionAcceptSaveReparseTests|GraphemeBoundarySelectionTests|DocumentWriterTests|EmacsKeyBindingTests|TimedUndoManagerTests|LSPLineNumberingTests`. `EditorConfigTests` and `BulkLineEditTests` are not in that list. The full `PenumbraTests` target is not what the job runs.
- **Why it matters.** Those two suites are the regression net for the EditorConfig reader and the bulk line rebuild. A green CI run of this workflow would not execute them. The grapheme and save filters that were missing on the parent commit are now in the job.
- **Evidence (observed).** `.github/workflows/editor-ci.yml:77`. This pass: 65 library tests, 0 failures (`audit/logs/head2-unit.log`), which includes both omitted suites. The full library suite was not re-run (section 6).
- **How to reproduce.** Read the workflow filter. `swift test --filter 'EditorConfigTests|BulkLineEditTests'` passes locally and is not what CI names.
- **Fix.** Add `EditorConfigTests` and `BulkLineEditTests` to the library job's filter. A later step can run the whole `PenumbraTests` target.

### Low

#### F-03 — The app is unsandboxed, and the project guide still says App Store

- **What's wrong.** The shipping entitlements file is an empty dictionary. A comment above it says Umbra is distributed directly, because Sparkle, the terminal, Git, Gradle and language servers spawn child processes, and that this app is not an App Store target. The root `CLAUDE.md` still says Umbra and other apps on this framework are intended for Mac App Store distribution, and that `Penumbra` must stay sandbox-safe.
- **Why it matters.** The engine constraint and the app's distribution choice are written down in two places that disagree. Direct distribution (Zed, Nova, Sublime) does not need the sandbox. An App Store build of this entitlements file would not be one.
- **Evidence (observed).** `Umbra/Resources/Umbra.entitlements` lines 4–10 and `<dict/>`. `CLAUDE.md` "App Store safety". `Scripts/build-app.sh:136-151` signs with `--options runtime` only when `CODESIGN_IDENTITY` is set.
- **How to reproduce.** `cat Umbra/Resources/Umbra.entitlements` and read the App Store section of `CLAUDE.md`.
- **Fix.** Point the root guide at the entitlements comment: the libraries stay on public APIs, and the shipping app is a direct-distribution binary. An App Store variant would be a separate target without Sparkle and with security-scoped bookmarks.

#### F-05 — EditorConfig charset is a save rule, and `max_line_length` is ignored

- **What's wrong.** `charset` is copied onto `DocumentWriteOptions` inside `save`. Opening a file still detects a BOM, then UTF-8, then a guess. `max_line_length` is not stored on `EditorConfigSettings`.
- **Why it matters.** Xcode, Zed, Nova and BBEdit apply `charset` when they open the file as well as when they save it. A Latin-1 file that also decodes as something else can open in the wrong encoding and only be rewritten on save. `max_line_length` is what those editors use for the right-margin guide; this editor's margin is the preference, not the project file.
- **Evidence (observed).** Save path: `WorkbenchDocument.swift:324-332`. Parser: `EditorConfig.swift:192-199` (`charset` assigned, `default` breaks). Load path: `WorkbenchDocument.load` has no `EditorConfig` reference (`rg EditorConfig Sources/Penumbra/Workbench` hits `save` only).
- **How to reproduce.** Put `charset = latin1` in `.editorconfig` above a file whose bytes are valid UTF-8 and also meaningful in Latin-1. Open it. The status-bar encoding is the detector's choice. Save, and the bytes follow `charset`.
- **Fix.** When the caller did not pass an encoding, pass `settings.charset` into `WorkbenchDocument.load`. Store `max_line_length` and feed the existing right-margin ruler when the preference has no per-file override.

### Platform gaps grouped (Low)

These are absent relative to a document-based Mac editor (BBEdit, Xcode, Nova). Each is a product choice more than a defect. Evidence is the scorecard in section E: no `NSDocument` subclass, no Quick Look, no `umbra` launcher (there is `--open`), no plugin API, Debug leaves the hardened runtime off. Recommended order, if they are wanted: Quick Look for the current selection, then an `umbra` symlink to the app binary, then turn the hardened runtime on for the Debug configuration that archives are built from if that configuration is ever shipped.

---

## 4. Benchmarks

### 4.1 Method

Release configuration (`swift build -c release --package-path audit/probes --build-tests`, then `swift test -c release --skip-build`). Each performance fixture ran in its own process (`AUDIT_CASE` set to one file) so a previous 10 MB undo could not inflate the footprint. `AUDIT_WRAP=0` (wrapping off, matching Umbra's default, `IDEPreferences.wrapLines` defaults to false at `IDEPreferences.swift:1278`). The harness turns on line numbers, folding, the minimap, method separators, sticky lines and Metal (`PerformanceProbes.swift`).

A sample is: send the key or set `contentOffset`, `layoutSubtreeIfNeeded`, `displayIfNeeded`, `CATransaction.flush`. That is the main thread through a Core Animation flush. It is not a photon measurement (section 6).

Typing is 120 inserts of `x` at the middle of the document. Enter is 30 returns. Smooth scroll is 240 steps of 30 pt. Jumps are 40 random vertical offsets. The syntax-ready column is how long the probe waited for `isSyntaxTreeReady` after the first frame. A 0.0 means the flag was already set.

Targets: typing under 16 ms; consistently over 50 ms is a problem. One display frame on this 120 Hz panel is 8.3 ms.

Fixtures (bytes on disk): `large_10mb.java` 10,486,510 (363,515 lines), `lines_100k.java` 2,875,787 (100,000 lines), `one_line_1mb.json` 1,048,632 (1 line), `emoji_combining.txt` 2,097,379 (8,765 lines).

Parent numbers are the `ebb570e6` column from the previous draft of this file, same harness, same machine class. They are a comparison, not a re-run.

### 4.2 Results (`0c1d19f2`, release, wrap off)

| Fixture | Load / first frame | Syntax-ready wait | Typing p50 / p95 / max (with run loop) | Enter p50 / max | Smooth p95 / max | Jump p95 / max | Footprint after ready |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10 MB Java | 55 / 233 ms | 0.0 ms | 4.58 / 5.63 / 8.81 ms | 6.54 / 9.83 ms | 9.68 / 10.47 ms | 17.72 / 22.18 ms | +58 MB |
| 100k lines | 20 / 194 ms | 0.0 ms | 4.80 / 7.38 / 12.81 ms | 6.93 / 9.34 ms | 9.77 / 10.69 ms | 17.27 / 17.98 ms | +51 MB |
| 2 MB emoji | 15 / 241 ms | 0.0 ms | 4.18 / 5.16 / 5.61 ms | 4.78 / 8.96 ms | 9.24 / 9.70 ms | 18.83 / 26.61 ms | +58 MB |
| 1 MB line | 10 / 207 ms | 18.3 ms | 36.81 / 37.30 / 38.16 ms | 12.08 / 36.58 ms | 33.26 / 38.38 ms | 35.03 / 35.77 ms | +73 MB |

Parent (`ebb570e6`), typing p95 and jump max only: 10 MB 6.39 ms / 17.6 ms; 100k 7.87 / 17.6; emoji 6.23 / 29.5; 1 MB line 43.0 ms / 1,070 ms.

10 MB replace-all then undo, separate process: replace 41.2 ms, undo 57.0 ms, text identical to the fixture (`PROBE undo.large`). Parent: replace 1,901 ms, undo 11,625 ms.

The 1 MB line also recorded a horizontal jump: p50 26.56 ms, p95 27.42 ms, max 110.89 ms (`perf.one_line_1mb.json.scroll.horizontalJump`).

Ordinary files meet the typing target. The 1 MB line does not. Its vertical jump meets it. The 10 MB undo meets it.

### 4.3 Builds and tests this pass

| Run | Result |
| --- | --- |
| `swift test --filter 'GraphemeBoundarySelectionTests\|DocumentWriterTests\|EmacsKeyBindingTests\|TextFileEncodingTests\|TimedUndoManagerTests\|LSPLineNumberingTests\|EditorConfigTests\|BulkLineEditTests'` | 65 tests, 0 failures, 1.2 s (`audit/logs/head2-unit.log`). |
| Audit probes, debug: `EditingProbes`, `FileIOProbes`, `CrashProbes`, skipping the 10 MB undo | 31 tests, 1 skipped (`AUDIT_FULL_VOLUME` unset), 0 failures (`audit/logs/head2-probes.log`). |
| Audit probes, release: each fixture alone, then the 10 MB undo | All five invocations passed. Times are section 4.2 (`audit/logs/head2-perf.log`). |
| `python3 audit/scripts/contrast.py` | `audit/logs/contrast-head2.log`. Line numbers at 4.96:1 or higher. |
| `swift build --package-path Umbra` | `Build complete! (22.10 sec)` (`audit/logs/head2-umbra-build.log`). Incremental debug build. |
| Full root suite, full Umbra suite, `xcodebuild`, a live language server | Not run. |

---

## 5. Prioritized roadmap

### Quick wins (under a day each)

1. **F-04** Add `EditorConfigTests` and `BulkLineEditTests` to the filter in `editor-ci.yml`.
2. **F-06** Pass `textView.indentStrategy` into `setFormattingStyle` on each format, and when the document's EditorConfig changes.
3. **F-05** Pass `charset` into `WorkbenchDocument.load` when the caller did not choose an encoding.
4. **F-03** Align the App Store paragraph in `CLAUDE.md` with the entitlements comment.

### Medium (days to a couple of weeks)

1. **F-02** Shrink the long-line typeset window to the visible columns. Re-measure the 37 ms typing and the 111 ms horizontal outlier.
2. Store `max_line_length` and drive the existing margin ruler from it.
3. Indentation guides, drawn from the indent the line already computed.
4. Quick Look for the selection, and an `umbra` launcher that forwards to `--open`.
5. Advertise `positionEncodings: ["utf-16"]` once `GeneralClientCapabilities` has the field.

### Architectural

1. An extension point, if matching VS Code, Nova or Zed on language support matters. The language-server catalog and `keybindings.json` already cover part of it.
2. An App Store target, if that channel is wanted: a sandboxed app without Sparkle, with security-scoped bookmarks. The entitlements comment says the current binary is not that target.
3. Run `PenumbraTests` and `UmbraTests` on CI. The morning logs on an earlier commit were about 16 minutes for the library suite.

---

## 6. Unverified

| Item | Why |
| --- | --- |
| Disk-full save | `testSaveOnFullDisk` needs `AUDIT_FULL_VOLUME`. The code maps `ENOSPC` to `diskFull` (`DocumentWriter.swift:566`). |
| Full `PenumbraTests` and `UmbraTests` on `0c1d19f2` | Not re-run. `audit/logs/test-root-full.log` and `test-umbra-full.log` were started at 10:36 and 10:53, before `ebb570e6` (12:44) and before this commit (15:48). They are not a result for `0c1d19f2`. |
| Umbra GUI (status bar, Find panel, Git, terminal, debugger, a real text drag) | No interactive app session. `swift build --package-path Umbra` succeeded. Behavior of those windows is inferred from the sources named in the scorecard. |
| VoiceOver | No accessibility client was driven. The text-area override is present. |
| LSP with a live server | Cancellation, line numbers, format options and the initialize params were read in code and, for line numbers, tested. No sourcekit-lsp or typescript-language-server process was started. |
| Whether a piece-tree buffer can hold an unpaired surrogate and still save | `documentTextIntegrity` does not scan a piece tree (`StringView.swift:207-208`). The comment says the piece tree moves a split to the end of the scalar. |
| `PerfHarness enter-session` on this commit | Not run. The release probes are the typing and scroll numbers for this commit. |
| Code coverage | `--enable-code-coverage` was not run. |
| `xcodebuild` of `Umbra.xcodeproj` | Not run. CI and this pass use SwiftPM. The hardened-runtime settings were read from `project.pbxproj`. |
| Notarization | `build-app.sh` notarizes only with Apple credentials, which were not available. |
| Typing latency to photons | Measurements stop at the Core Animation flush. |
| Bracket matching, auto-pairs, folding, and Enter indent as keystrokes | Present in the engine and in existing tests. This pass did not drive those commands. |
| SwiftLint on the tree | The binary is not installed. |
| EditorConfig brace globs and `**` | Implemented in `EditorConfigGlob` (`EditorConfig.swift:217-265`). The one `EditorConfigTests` case covers a closer file winning and `*.java` matching a nested name. Brace expansion was not executed. |

---

## Appendix — Project map

**Platforms and UI (observed).** Two SwiftPM packages. The root package (`Package.swift`, tools 6.0) targets macOS 14 and builds in Swift 6 language mode (`Package.swift:10`; vendored `PenumbraLuna` is Swift 5). `Umbra/Package.swift` targets macOS 26, also Swift 6, and depends on the root package by path. The editor is AppKit: `TextView` is a clip-view-backed scroll view (`Sources/Penumbra/TextView/Core/TextView.swift`) and `TextInputView` implements `NSTextInputClient`. Layout is Core Text (`LineTypesetter`). Paint is Core Graphics or a Metal glyph atlas. The app chrome is SwiftUI (`IDETextViewRepresentable`). This is not `NSTextView`, TextKit 2, STTextView or CodeEditTextView. The tree is a Runestone fork.

**Text engine (observed).**

- **Buffer.** `StringView` is a piece tree over a private file mapping, plus an add buffer, for file-backed documents. Small and untitled buffers use `NSMutableString` until 256 KB. The buffer is UTF-8. Public offsets are UTF-16.
- **Lines.** `LineManager` is a red-black tree (`PackedLineIndex`). An edit that spans more than 2,048 lines rebuilds that index in one pass (`TextEditHelper.swift:17-20`).
- **Selection.** `GraphemeBoundary.snap` runs from `sanitizedSelection` on assignment (`TextInputView.swift:2531-2544`) and from `TextEditHelper` before the buffer changes (`TextEditHelper.swift:216-219`).

**Data flow.** Disk → `DocumentLoader` (BOM, then UTF-8, then `TextFileEncoding.guess`) → `TextViewState` → `TextView.setState` → layout of visible rows → draw. Edits go through `TextInputView.replaceText` and `TextEditHelper`. `PenumbraEditorAdapter` publishes a `Document` snapshot to `EditorIntelligence`. Save: `DocumentWriter` resolves a symlink, refuses a read-only file unless asked, refuses `corruptText` when the integrity snapshot says so, writes a temp beside the destination (or in the temporary directory when that folder is not writable), fsyncs, renames, fsyncs the directory. EditorConfig trim, final newline, line ending and charset are applied in `WorkbenchDocument.save` before that write.

**Threading (observed).** `TextView` and `TextInputView` are main-actor. The default keystroke parse is deferred (`PenumbraSyncKeystrokeParse` defaults off). LSP and indexing run off the main actor. `cancellableRequest` is the cancellation path, including rename, format and pull diagnostics.

**Languages (observed).** Tree-sitter packs: Bash, C, C++, Diff, GitIgnore, Go, HTTP, Java, Kotlin, Mermaid, Rust, SQL, Swift, TOML, plus GraphQL, Markdown, CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML. Semantic engines: Java (`JavaIntelligence`, tree-sitter plus `javac`), Swift (tree-sitter, swift-syntax for inspections, SourceKit-LSP when the folder is trusted), TypeScript (tree-sitter plus typescript-language-server when a `package.json` or `tsconfig.json` is present). Other catalog servers are described in `docs/LANGUAGE_SERVERS.md`.

**Build and tests.** SwiftPM for the libraries and the app. `Scripts/build-app.sh` signs and notarizes when credentials are set. Tests: `Tests/PenumbraTests` (329 `*Tests.swift` files) and `Umbra/Tests/UmbraTests` (334). CI: `.github/workflows/editor-ci.yml` on an `xcode-27` runner.
