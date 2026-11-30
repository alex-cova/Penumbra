# Umbra / Penumbra — editor audit against VS Code, Xcode, Sublime Text, Nova, Zed and BBEdit

Audit date: 2026-11-30. Revision: `main` at the start of the audit, working tree clean (no source file was modified; everything this audit produced is under `audit/`).
Machine: Apple M1 Pro, 32 GB, macOS 27.2.1, Xcode toolchain from `/Applications/Xcode.app`.

Conventions used throughout:

- **Observed** — I ran it, measured it, or read it at the cited line. Logs are under `audit/logs/`.
- **Inferred** — a conclusion drawn from observed facts but not itself exercised (for example "this also happens in the app", when only the engine was driven).
- **Unverified** — not checked; listed in section 6 with the reason.
- Probe tests live in `audit/probes` (a separate Swift package that depends on the root package by path) and drive a real `TextView` in a real `NSWindow`, with key events sent through `NSWindow.sendEvent`. Fixtures are generated deterministically by `audit/fixtures/generate.py`.

---

## 1. Executive summary

**Verdict.** On ordinary source files the engine is fast and well engineered: typing latency is a few milliseconds at 10 MB and 100k lines, saves are atomic and fsynced, encodings round-trip byte for byte, external changes are handled carefully, and the libraries compile cleanly in Swift 6 language mode. The app around it (Git, debugger, terminal, test runner, agent) is far broader than Sublime, Nova or BBEdit. The weak spots are **correctness at the text edges**: one cursor movement that silently corrupts emoji, a regex replace string that crashes the process, CRLF/CR files that become mixed-ending on the first Enter, and saves that break symlinks or ignore read-only files. With Save on Focus Loss on by default, the last three happen without the user pressing ⌘S. None of these is architectural; most are under a day each.

| Area | Score (0–10) | One-line reason |
| --- | --- | --- |
| A. Core editing | 5 | Rich feature set, but ↑/↓ corrupts surrogate pairs, detected line endings are ignored, Emacs bindings and EditorConfig are missing, undo grouping ignores caret moves. |
| B. Code intelligence | 7 | Incremental tree-sitter, versioned and incremental LSP sync, correct UTF-16 positions; no request cancellation and a line-numbering mismatch with LSP on U+2028/2029/0085. |
| C. Performance | 7 | Excellent on normal files (p95 typing ≤ 11 ms at 10 MB). A 1 MB single line types at 25–42 ms; undo of a 10 MB replace freezes for 8.7 s. |
| D. Reliability | 5 | Atomic writes, recovery journal, careful external-change sync; but a reachable `fatalError`, symlink-breaking and read-only-ignoring saves, and generic save errors. |
| E. Platform | 6 | Native AppKit, window tabs, Dark Mode, hardened runtime and notarization; not sandboxed, not NSDocument-based, no text drag and drop, no system recents or Quick Look. |
| F. Accessibility | 6 | AX text area, Reduce Motion and zoom are honored; default syntax colors pass WCAG AA; line numbers do not; Increase Contrast ignored; VoiceOver unverified. |
| G. Developer workflow | 8 | Terminal, deep Git, DAP debugger, run/test, AI agent; only preset keymaps (no per-command rebinding) and no extension system. |
| H. Code quality | 7 | Clean layer split, ~9,400 test functions, strict concurrency in libraries; CI runs only a small slice of the engine suite and never runs SwiftLint or the perf gate. |

**Top 5 risks**

1. **Data corruption from ↑/↓ on emoji (Critical, observed).** Vertical moves land between UTF-16 surrogate halves; typing there turns 👨 into `U+FFFD x U+FFFD`, and that is what gets saved.
2. **Crash from a replace string (High, observed).** `$99999999999999999999x` as a regex replacement in the Find panel traps the process at `ReplacementStringParser.swift:62`. Unsaved work in every tab of the process is at the mercy of the recovery journal.
3. **CRLF and CR files become mixed-ending (High, observed).** The detected line ending is computed and then never applied; Enter inserts LF and pasted LF text is not normalized, and the status bar claims LF.
4. **Saving through a symlink replaces the link (High, observed in the engine; reachable in the app by inference).** The target is left stale and the link becomes a regular file; with Save on Focus Loss this happens on every app switch.
5. **Large-edit undo and long lines block the main thread (Medium, observed).** Undo of a whole-document replace on 10 MB takes 8.7 s; random scroll jumps inside a 1 MB wrapped line stall up to 8.9 s.

---

## 2. Scorecard

Status: **Present** (works, with evidence), **Partial** (works with a documented gap), **Missing**, **Broken** (exists but produces wrong results or crashes). Severity applies to the gap, not to the feature.

### A. Core editing

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| ←/→ and ⌫ over grapheme clusters | Present | — | Probe `unicode.arrows`/`unicode.backspace`: 0 stops inside a cluster, no lone surrogates (`logs/probes-correctness.log:86,88`). |
| ↑/↓ over grapheme clusters | **Broken** | Critical | F-01. |
| Standard Mac bindings (⌘←, ⌥←, ⌃N/P/D/H) | Present | — | Probe `emacs.⌃N/⌃P/⌃D/⌃H` (`probes-correctness.log:95-101`). |
| Emacs ⌃A ⌃E ⌃K ⌃F ⌃B ⌃T | **Missing** | Medium | F-08. |
| Undo/redo, IME commit as one step, multi-caret undo | Present | — | Probes `ime.japanese`, `undo.multicaret` (`probes-correctness.log:104,110`). |
| Undo grouping on caret move | **Broken** | Medium | F-09. |
| Undo depth | Partial | Medium | F-10: capped at 100 groups. |
| Unicode text, RTL, CJK display | Present | — | `unicode.rtl` logical-order movement (`probes-correctness.log:107`). Visual-order movement (as NSTextView does) is not implemented; informational. |
| IME (Japanese, Korean, press-and-hold, dead keys) | Present | — | `probes-correctness.log:92,104-106`. |
| IME at several carets | **Broken** | Medium | F-11. |
| IME geometry (`characterIndex(for:)`, `attributedSubstring`) | Partial | Low | F-17. |
| Line-ending detection and preservation on edit | **Broken** | High | F-03. |
| Encodings (UTF-8, BOM, UTF-16 LE/BE, Windows-1252), no trailing newline | Present | — | Round-trips byte-identical when unchanged and preserve BOM/encoding/ending when edited (`probes-correctness.log:118-125`). |
| Tabs/spaces, indent width | Present | — | `IDEPreferences.swift:1448` (prior audit CE-07). |
| EditorConfig | **Missing** | Medium | F-12. |
| Multi-cursor, column selection | Present | — | Prior audit CE-03/CE-15 with tests; `MultiSelectionController.swift`. |
| Find/replace, regex | Partial | High | Works (`crash.regexReplace.ordinary` = `a[b]xc`), but F-02 crashes. |
| Project search and replace | Present | — | Prior audit CE-11; `IDEWorkspace+FindInFiles.swift:42`. |
| Bracket matching, auto-pairing, line/block comments, move lines, folding | Present | — | Prior audit CE-05/06/08/13/14 with tests. |
| Indentation guides | Missing | Low | No implementation found (`rg -i 'indentGuide|indentationGuide|indent_guide' Sources Umbra/Sources` → no hits), matches prior audit CE-18. |

### B. Code intelligence

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Syntax highlighting | Present | — | Incremental tree-sitter with injections; 14 grammar packs in the root package plus CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML, GraphQL, Markdown. Eager, deferred and viewport parse policies. |
| LSP: document versioning, incremental sync | Present | — | `LanguageServerClient.swift:27-35,555-641` (client-owned versions, falls back to full sync when the base length disagrees). |
| LSP: position encoding | Present | — | Positions are line + UTF-16 column (`LanguageServerClient.swift:955-957`, `PenumbraEditorAdapter.swift:191-197`); `general: nil` at line 180 means no negotiation, so UTF-16, the protocol's mandatory default, applies. |
| LSP: line numbering | **Broken** (edge case) | Medium | F-13. |
| LSP: request cancellation | **Missing** | Medium | F-14. |
| Outline, go to symbol, fuzzy go to file | Present | — | `IDEMenuShortcuts.swift:17,120,225`; `QuickOpenFileRanker.swift`. |
| Native Java/Swift/TypeScript intelligence | Present | — | `Sources/JavaIntelligence`, `SwiftIntelligence`, `TypeScriptIntelligence`; PerfHarness completion budgets pass (`logs/perfharness-release.log:100-106`). |

### C. Performance — see section 4 for numbers

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Open + first frame, 10 MB / 100k lines / 2 MB emoji | Present | — | 200–300 ms including window creation. |
| Typing latency on normal files | Present | — | p95 5–11 ms. |
| Typing on a 1 MB single line | Partial | Medium | p50 25 ms (wrap on) / 42 ms (wrap off, Umbra default). F-06. |
| Scrolling on normal files | Present | — | Smooth steps at the display frame (8.3 ms at 120 Hz); jumps ≤ 21 ms. |
| Scrolling inside a 1 MB line | **Broken** | Medium | Jumps up to 8.9 s (wrap on) / 1.2 s (wrap off). F-06. |
| Undo of a large edit | **Broken** | Medium | 8.7 s main-thread freeze. F-07. |
| Memory | Present | — | +57 MB for 10 MB with viewport parsing; but +634 MB with eager whole-file highlighting (library option, not Umbra's path). |
| Keystroke work bounded by viewport | Present | — | PerfHarness `enter-session`: 1 shift visit per Enter, handles bounded (`perfharness-release.log:252-273`). |

### D. Reliability

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Atomic save (temp + fsync + rename + dir fsync, metadata copy) | Present | — | `DocumentWriter.swift:145-155,296,320-347`. |
| Symlinks | **Broken** | High | F-04. |
| Read-only files | **Broken** | Medium | F-05. |
| Read-only folder, disk full: error reporting | Partial | Low | F-16. Disk-full not exercised (section 6). |
| Autosave | Present | — | Save on Focus Loss default `true` (`IDEPreferences.swift:1323`). |
| Crash recovery | Present | — | `Umbra/Sources/Umbra/Recovery/`; prior audit CE-23 (component-tested, full-app unverified). |
| External change detection | Present | — | Content-based, never replaces a dirty buffer without asking (`IDEOpenDocumentDiskSync.swift:4-12`); files outside the project are covered via their parent directory (`IDEProjectWatcher.swift:113-122`). |
| Large files | Present | — | 50 MB degrade / 500 MB read-only (`LargeFilePolicy.swift`); mmap of a private APFS clone so truncation by another process cannot SIGBUS (`FileMapping.swift`). |
| Binary files | Present | — | Engine refuses with `invalidEncoding` (`probes-correctness.log:112`); Umbra classifies and routes to the hex editor (`IDEWorkspace.swift:4196-4206`). |
| Reachable `fatalError` | **Broken** | High | F-02. |
| `try!` | Present (safe) | — | All 11 in Penumbra/Umbra are static regex literals (e.g. `IDEHTMLText.swift:29`). |
| Swift 6 strict concurrency | Present | — | Library and app targets use `.swiftLanguageMode(.v6)` (`Package.swift:10`, `Umbra/Package.swift:13`); 1 library warning (deprecation). 66 + 75 `@unchecked Sendable`, 38 `nonisolated(unsafe)` (counts from `rg`) are escape hatches worth a periodic review. |

### E. Platform

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| NSDocument | Missing (by design) | Low | No `NSDocument`/`NSDocumentController` in `Umbra/Sources`; custom workspace, save and recovery stack instead. |
| Recents | Partial | Low | App-level Open Recent (`IDEAppCommands.swift:197-214`); `noteNewRecentDocumentURL` never called, so no Dock/Finder/Apple-menu recents. |
| Window restoration | Present (custom) | — | `IDESessionStore.swift`; no `NSWindowRestoration`. |
| Window tabs, full screen | Present | — | `IDERootView.swift:700-715` (`tabbingIdentifier`, `.automatic`). |
| Dark Mode | Present | — | Light/dark default palettes (`ThemeCatalog.swift:8-9`). |
| Services | Present | — | `validRequestor` (`TextInputView+NSTextInputClient.swift:65-70`). |
| Drag and drop of files onto the window | Present | — | `IDERootView.swift:137`. |
| Drag and drop of text in the editor | **Missing** | Low | F-18. |
| Quick Look | Missing | Low | No `QLPreview`/`QuickLook` in `Umbra/Sources`. |
| `open -a Umbra file` | Present | — | `IDEAppDelegate.swift:67` (`application(_:open:)`), document types in `Info.plist` (`public.text`, `public.source-code`, `public.data`, folders). |
| Command-line launcher | Missing | Low | No `umbra` CLI install found (`rg -i 'install.*cli|/usr/local/bin'` → only PATH constants). |
| Sandbox | **Missing** | Medium (for the stated App Store goal) | F-19. |
| Hardened runtime, notarization | Present | — | `Scripts/build-app.sh:140-169` (`--options runtime`, `notarytool`, `stapler`). Uses `codesign --deep`, which Apple discourages. |

### F. Accessibility

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Font scaling | Present | — | Zoom In/Out/Reset (`IDEAppCommands.swift:684`, ⌘= at `IDEMenuShortcuts.swift:205`). |
| Contrast (WCAG AA 4.5:1) | Partial | Low | F-20. |
| Increase Contrast | Missing | Low | No `accessibilityDisplayShouldIncreaseContrast` anywhere. |
| Reduce Motion | Present | — | `MotionPreference.swift:7`, `IDEMotion.swift:22`. |
| Keyboard navigation, VoiceOver | Partial | — | AX text area exists (prior audit CE-27); VoiceOver not exercised (section 6). |

### G. Developer workflow

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Terminal | Present | — | `Umbra/Sources/Umbra/Terminal` (GhosttyVt). |
| Git | Present | — | 40+ files in `Umbra/Sources/Umbra/Git` (status, blame, stash, conflicts, history), `GitIntelligence` package. |
| Build/run, test runner | Present | — | `Umbra/Sources/Umbra/Run`, Gradle/Maven/SwiftPM project systems. |
| Debugger | Present | — | DAP (`Debug/DAPDebugSession.swift`), Java and LLDB sessions. |
| Extensibility | Missing | Low | No plugin or extension API; LSP servers are configurable (`LanguageServers/`), which covers part of the need. |
| Settings, keybindings | Partial | Medium | Four keymap presets (`IDEPreferences.swift:2048-2051`) and one rebindable action (Go to File, `IDEPreferences.swift:2034`); no per-command keybinding editor or file. |
| AI | Present | — | AgentKit, MLX on-device, Apple foundation model, ACP. |

### H. Code quality

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Layer separation | Present | — | `EditorIntelligence` has no dependency on `Penumbra` (only `PenumbraEditorAdapter.swift` connects them); libraries build without the app. |
| Tests | Present | — | Root: 5,819 run, 0 failures. Umbra: 3,637 run, 1 failure (F-23). Section 4.4. |
| CI coverage of the engine suite | Partial | Medium | F-21. |
| Linting | Partial | Low | `.swiftlint.yml` exists, but SwiftLint is not run in any workflow and is not installed locally (`which swiftlint` → not found). |
| Docs | Present | — | `CLAUDE.md` per area, `docs/PERFORMANCE_RULES.md`, `docs/ADDING_A_LANGUAGE.md`, prior audits. |
| Dependency health | Present | — | All pins are tagged versions (10 for the libraries, 45 for Umbra); ChimeHQ LSP stack is pre-1.0 (`languageclient 0.8.2`, `jsonrpc 0.9.2`) and lacks cancellation (F-14). |

---

## 3. Detailed findings (by severity)

Each finding: what is wrong, why it matters, evidence (observed vs inferred), reproduction, recommended fix.

### Critical

#### F-01 — ↑/↓ moves the caret into the middle of grapheme clusters and between surrogate halves; typing there corrupts text

- **What.** Vertical caret movement computes the target offset from an x position without snapping to a grapheme boundary. It lands inside ZWJ sequences, flags, skin-tone modifiers and combining sequences, and even between the two UTF-16 halves of an astral code point.
- **Why it matters.** It's silent data loss: the user presses ↑, types a character, and an emoji turns into two replacement characters, which is what gets saved. VS Code, Xcode, Sublime, Nova, Zed and BBEdit all keep the caret on grapheme boundaries.
- **Evidence (observed).**
  - `unicode.vertical: inside-cluster stops=[1, 2, 3, 4, 56, 5, 57, 6, 58, 7, 9, …] of 54` (`logs/probes-correctness.log:111`).
  - `unicode.verticalThenType: ↑ landed at 1; text after typing x = U+FFFD U+0078 U+FFFD U+200D U+1F469 …; saved bytes=efbfbd78efbfbd…` (`logs/probe-vertical-typing.log`). Offset 1 is between the high and low surrogate of U+1F468.
  - Horizontal movement and Backspace are correct on the same text, so the grapheme logic exists; the vertical path does not use it.
- **Reproduce.** Text `"👨‍👩‍👧👨‍👩‍👧\nab"`, caret at the end of line 2, press ↑, type `x`, save. Probe: `audit/probes … EditingProbes/testTypingAfterVerticalMoveKeepsTextValid`, `testVerticalMovementLandsOnAClusterBoundary`.
- **Fix.** After computing the vertical target (from `CTLineGetStringIndexForPosition` or equivalent), snap it to the nearest grapheme boundary using the same tokenizer as ←/→ (`rangeOfComposedCharacterSequence(at:)` at minimum). Add a defensive snap in the selection setter so no path can place a caret inside a surrogate pair. Add the probe as a regression test.

### High

#### F-02 — A regex replace string crashes the process (`fatalError`)

- **What.** `ReplacementStringParser` traps when a `$` placeholder's digits overflow `Int`.
- **Why it matters.** It's a user-typed input that terminates the app; every tab's unsaved edits depend on the recovery journal. Users type stray `$` and digits into replace fields often (prices, shell snippets).
- **Evidence (observed).** `CrashProbes/testFindPanelReplaceWithHugeGroupNumber` exited with signal 5; stderr: `ReplacementStringParser.swift:62: Fatal error: We thought we were collecting a placeholder…` (`logs/probes-crash.log:1,6`). The Find panel's Replace calls `FindSearchEngine.replacementText` (`FindPanelController.swift:271`), which reaches the parser (`FindSearchEngine.swift:301,845,1030,1055`). Umbra uses this panel (`IDEWorkspace.swift:2019`, `.toggleFindPanel`). `replaceAll` through the NSRegularExpression template path did not crash (`crash.regexReplace.ordinary`).
- **Reproduce.** Find panel → regex on → find `b` in `abc` → replace with `$99999999999999999999x` → Replace.
- **Fix.** Make the parser total: when the collected digits do not form a valid group number (overflow, or greater than the number of capture groups), treat the text literally (VS Code's behavior) or surface an inline validation error; replace the `fatalError` with that fallback. Fuzz the parser with random strings in a unit test.

#### F-03 — Detected line endings are never applied: CRLF and CR files gain bare LFs

- **What.** `TextViewState` computes `detectedLineEndings` (`TextViewState.swift:260`), but `TextView.setState` never assigns it to `lineEndings`, which stays at its default `.lf` (`TextInputView.swift:1076`). Enter inserts `lineEndings` (`TextInputView.swift` `insertText` → `indentController.insertLineBreak(using: lineEndings)`), and paste normalization uses it too. Umbra's status bar reads `textView.lineEndings` (`IDEWorkspace.swift:6249`).
- **Why it matters.** Every Windows-origin or classic-Mac file becomes mixed-ending on the first Enter or paste, which shows up as noise in diffs and breaks tools that require consistent endings. With Save on Focus Loss on, it reaches disk without an explicit save. All six reference editors preserve the detected ending.
- **Evidence (observed).**
  - `crlf.detected: state.detectedLineEndings=Optional(crlf) textView.lineEndings=lf`, and the same for CR (`probes-correctness.log:113,115`).
  - `crlf.enter: bare LF bytes after Enter + save = 1`; `cr.enter: LF bytes … = 1`; `crlf.paste: bare LF bytes after inserting LF text + save = 2` (`probes-correctness.log:114,116,117`).
  - Only tests read `detectedLineEndings`, plus `TextInputView.swift:1697`, which writes the current value back into an exported state (`rg detectedLineEndings Sources Umbra/Sources`).
- **Inferred.** Umbra shows "LF" in the status bar for CRLF files, because it displays `textView.lineEndings`.
- **Reproduce.** Open `audit/fixtures/encodings/crlf.txt`, press Enter, save, `xxd` the file.
- **Fix.** In `setState`, apply `state.detectedLineEndings` (falling back to the user's default for new files) to `lineEndings`, and make the status bar's line-ending menu convert explicitly. Normalize inserted text (paste, drop, completion, snippets) to `lineEndings`.

#### F-04 — Saving through a symlink replaces the link with a regular file and leaves the target stale

- **What.** `DocumentWriter` writes a temp file next to the *path it was given* and `rename`s it over that path (`DocumentWriter.swift:145-155`); metadata is read with `lstat` (`:326`). Nothing resolves the link first. `WorkbenchDocument.load`/`save` and Umbra's `loadDocument` (`IDEWorkspace.swift:4186`) keep the URL as given.
- **Why it matters.** Dotfiles managed by stow/chezmoi, `node_modules` links and monorepo links are common. The user's edit lands in a new file that shadows the link while the real file is unchanged; the link is gone. Combined with Save on Focus Loss (default on) this happens on every app switch.
- **Evidence.** Observed in the engine: `symlink.save: link still a symlink=false; target updated=false` (`probes-correctness.log:128`). Inferred for the app: Umbra's save path (`IDEWorkspace+Saving.swift:133-163`) calls the same writer with the opened URL and no resolution was found.
- **Reproduce.** `ln -s real.txt link.txt`, open `link.txt`, edit, save; `ls -l` shows a regular file and `real.txt` is unchanged.
- **Fix.** Resolve symlinks once at save time (`URL.resolvingSymlinksInPath()` or `realpath`) and write atomically next to the target, keeping the open document's displayed URL as the link. Add a regression test.

### Medium

#### F-05 — Read-only files are overwritten silently

- **What.** Rename-based atomic save succeeds on a `0444` file whenever the directory is writable. Umbra has no writability check before saving.
- **Why it matters.** Read-only is usually intentional (generated files, files locked by another tool). Xcode, BBEdit and Nova warn or ask to unlock; VS Code reports an error and offers "Retry as Sudo/Overwrite".
- **Evidence (observed).** `readonly.file.save: save SUCCEEDED over a 0444 file; content changed=true; mode now=444` (`probes-correctness.log:127`). No `isWritableFile`/access check in `IDEWorkspace+Saving.swift:96-163` (read in full).
- **Fix.** Before writing, check `access(W_OK)` on the target (and the `uchg` flag); prompt "File is locked — Overwrite / Save As / Cancel". Autosave should skip such files and mark the tab.

#### F-06 — Long single lines: typing above 16 ms and multi-second scroll stalls

- **What.** In a 1 MB single-line JSON file, each keystroke costs 25 ms with wrap on and 42 ms with wrap off (the library force-wraps unwrapped lines at 10,000 pt, `LayoutManager.swift:163-170`). Random vertical jumps within the wrapped line stall up to 8.9 s (wrap on) and 1.2 s (wrap off). Smooth scrolling has 244–322 ms spikes.
- **Why it matters.** Minified JS/JSON, lockfiles and logs are routine. Sublime and Zed stay responsive on them; VS Code caps tokenization and rendering for long lines.
- **Evidence (observed).** `logs/perf-release-isolated.log`, `logs/perf-release-json-nowrap.log` (see section 4). PerfHarness `keystroke … one_line_1mb.json` measures 9 ms for the edit alone (`perfharness-release.log:163`), so most of the cost is layout and drawing of the visible portion of the line.
- **Fix.** Typeset long lines in bounded chunks around the viewport (the fragment cache already exists) instead of from the line start; cap per-frame typesetting work and fill in asynchronously; consider a "long line" mode that disables highlighting beyond N columns, as VS Code does.

#### F-07 — Undo of a whole-document replace on 10 MB freezes the main thread for ~8.7 s

- **What.** Select All + type + ⌘Z on a 10 MB file: the replace takes 1.48 s and the undo 8.66 s (Release, `logs/undo10mb-release.log`). A sample taken during the undo shows the main thread reinserting 363,515 lines one at a time into the line tree (`LineManager.insert` → `RedBlackTree.updateAfterChangingChildren`, dominated by retain/release; `logs/undo10mb-sample.txt`).
- **Why it matters.** Select-All-then-type is a common accident and ⌘Z is the natural recovery; a 9 s beachball with no feedback looks like a hang.
- **Fix.** When an edit inserts more than N lines, rebuild the affected line-index range in bulk (the same O(n) path `setState` uses) instead of per-line inserts; alternatively store a snapshot of the piece tree and line index for very large undo records and swap it back.

#### F-08 — Emacs/Cocoa text bindings ⌃A ⌃E ⌃K ⌃F ⌃B ⌃T do nothing

- **What.** `keyDown` routes arrows/Delete/Esc by key code and then hands the rest to the input context, but `doCommand(by:)` (`TextInputView+MouseKeyboard.swift:352`) handles only 28 selectors; `moveToBeginningOfParagraph:`, `moveToEndOfParagraph:`, `deleteToEndOfParagraph:`, `moveForward:`, `moveBackward:`, `transpose:` and `yank:` are absent.
- **Why it matters.** These work in every Cocoa text field on macOS, in Xcode, BBEdit, Nova and Sublime; many Mac developers use them constantly.
- **Evidence (observed).** `emacs.failures: ["⌃A", "⌃E", "⌃K", "⌃F", "⌃B", "⌃T"]`; ⌃N/⌃P/⌃D/⌃H work (`probes-correctness.log:93-103`).
- **Fix.** Map the missing selectors to existing caret/deletion operations (⌃K should fill a kill buffer used by ⌃Y), respecting multi-caret.

#### F-09 — Moving the caret does not end the typing undo group

- **What.** Only mouse clicks (`hitTest`, `TextInputView.swift:2112`) and batch operations end a group; otherwise grouping relies on a 1 s timer.
- **Why it matters.** Typing "hel", moving, typing "X", moving back and typing "lo" within a second undoes all of it in one ⌘Z. VS Code, Sublime and Xcode undo only the last run.
- **Evidence (observed).** `undo.caretMove: typed='helXlo' after one ⌘Z=''` (`probes-correctness.log:89`).
- **Fix.** End the undo group on any selection change that wasn't caused by the edit itself.

#### F-10 — Undo history capped at 100 groups

- **What.** `TimedUndoManager.defaultMaxUndoGroups = 100` (`TimedUndoManager.swift:4`), plus a 64 MB byte cap.
- **Why it matters.** 100 is low for a session of coding; VS Code and Sublime keep far more by default. The byte cap already bounds memory.
- **Evidence (observed).** `undo.depth: 300 separate edits, undo steps available=100` (`probes-correctness.log:108`).
- **Fix.** Raise the group cap substantially (or remove it and rely on the byte cap).

#### F-11 — IME composition with several carets drops the other carets

- **What.** `setMarkedText`/`applyMarkedText` (`TextInputView.swift:5169-5192`) handle only the primary selection.
- **Why it matters.** CJK users with multi-cursor lose their other carets; VS Code, Sublime and Zed mirror the composition.
- **Evidence (observed).** `ime.multicaret: text="aか\nb" carets=[{2, 0}]` (`probes-correctness.log:91`).
- **Fix.** Mirror the marked text at each caret (or, minimally, keep the carets and apply the committed text at each).

#### F-12 — No EditorConfig support

- **Evidence (observed).** `rg -il editorconfig Sources Umbra/Sources` → no files.
- **Why it matters.** Xcode 16, Zed, Nova and BBEdit honor `.editorconfig` natively (VS Code and Sublime via a near-universal plugin). Without it, indent, charset, final-newline and trailing-whitespace settings from the project are ignored.
- **Fix.** Parse `.editorconfig` on open (walk up to `root = true`) and apply `indent_style`, `indent_size`, `tab_width`, `end_of_line` (ties into F-03), `charset`, `insert_final_newline` and `trim_trailing_whitespace`, above the user's defaults.

#### F-13 — LSP line numbers diverge on U+2028, U+2029 and U+0085

- **What.** Penumbra counts U+2028, U+2029 and U+0085 as line breaks; LSP counts only `\n`, `\r\n` and `\r`. Incoming LSP positions are mapped with LSP rules (`SourceTextMap.swift:19-29` breaks only on CR/LF), but outgoing requests and incremental `didChange` ranges use Penumbra's line numbers (`PenumbraEditorAdapter.swift:191-197,320-330` → `lspPosition`, `LanguageServerClient.swift:955-957`).
- **Why it matters.** In any file containing one of these characters (common in JS/JSON string data and pasted text), hover, completion and definition requests point at the wrong line, and incremental edits are applied at the wrong place in the server's copy. The resync check compares lengths (`LanguageServerClient.swift:612,664`), which still match, so the corruption persists until a full sync. VS Code flags "unusual line terminators" for this reason.
- **Evidence.** Observed: `lsp.lineSeparators: Penumbra line=Optional(4) column=Optional(4); LSP line=1` (probe `EditingProbes/testUnicodeLineSeparatorsAgreeWithLSPLineNumbers`). The server-side desynchronization is inferred from the code path; no live server was run.
- **Fix.** Compute LSP positions from UTF-16 offsets with LSP's line rules (`SourceTextMap` already does this) instead of from `TextLocation`, or stop treating these characters as line breaks in the editor.

#### F-14 — LSP requests are never cancelled

- **What.** `LanguageServerClient.cancelRequest(id:)` (`:701`) has no callers. The underlying `JSONRPCSession.sendDataRequest` (`.build/checkouts/JSONRPC/Sources/JSONRPC/JSONRPCSession.swift:186-203`) uses a bare checked continuation with no task-cancellation handler, so cancelling the Swift task neither sends `$/cancelRequest` nor stops waiting. Only inlay hints implement cancellation (`LSPInlayTransport.swift:88-122`).
- **Why it matters.** Superseded completion and hover requests keep running on the server (sourcekit-lsp and tsserver completion can take hundreds of ms), queuing behind each other while typing. VS Code cancels every superseded request.
- **Evidence (observed, static).** Grep and source reading cited above. Effect on latency with a live server is unverified.
- **Fix.** Generalize the inlay transport's `withTaskCancellationHandler` + `$/cancelRequest` pattern to all request kinds.

#### F-19 — The app is not sandboxed, although the docs target the Mac App Store

- **Evidence (observed).** `Umbra/Resources/Umbra.entitlements` is an empty dictionary; `Info.plist` carries Sparkle keys (`SUFeedURL`, `SUPublicEDKey`). `CLAUDE.md` states Umbra is "intended for Mac App Store distribution".
- **Why it matters.** Fine for direct distribution (Sublime, BBEdit and Nova ship this way), but App Store submission would require the sandbox, removing Sparkle, and reworking process spawning (terminal, Gradle, git, LSP servers) under security-scoped access.
- **Fix.** Decide the channel. For the App Store, add a separate sandboxed target with Sparkle excluded and test every child-process feature under the sandbox.

#### F-21 — CI runs a small slice of the engine's test suite and none of the quality gates

- **Evidence (observed).** `.github/workflows/editor-ci.yml:77` runs `swift test --filter 'WorkbenchSaveTests|TextFileEncodingTests|CompletionAcceptSaveReparseTests'` plus 15 Java suites (`Scripts/ci-java-tests.sh:21-37`). The full Umbra suite runs (`Scripts/ci-umbra-tests.sh:20-22`). SwiftLint and `Scripts/perf-gate.py` appear in no workflow.
- **Why it matters.** The ~5,800-test engine suite is the main safety net for the typing, layout and Unicode paths, and it isn't run on PRs. Several findings above (F-01, F-03, F-09) are the kind of regression it would catch once tests exist.
- **Fix.** Run the full root suite on a GUI runner (as the Umbra suite already does), shard it if needed, and add `perf-gate.py` against `perf-budgets.json` plus SwiftLint.

### Low

#### F-16 — Save errors are generic; no fallback in a read-only folder

- **Evidence (observed).** Every failure maps to `DocumentWriteError.ioFailure` ("The file could not be written.", `DocumentWriter.swift:689`); `readonly.dir.save: save failed: ioFailure … original intact=true` (`probes-correctness.log:126`). errno (ENOSPC vs EACCES vs EROFS) is discarded.
- **Fix.** Carry errno and the failing step into the error and present specific messages; when the directory is not writable but the file is, offer an in-place (non-atomic) write after confirmation, as BBEdit does.

#### F-17 — `NSTextInputClient` geometry bugs

- **Evidence (observed).** `characterIndex(for:)` treats screen coordinates as window coordinates (returned 11 instead of 6) and returns 0 instead of `NSNotFound` outside the text; `attributedSubstring(forProposedRange:)` returns nil for an over-long range instead of clamping (`probes-correctness.log:87,90`).
- **Why it matters.** Affects dictation, the input-method candidate window placement, the dictionary lookup popover and accessibility tools.
- **Fix.** Convert with `window.convertPoint(fromScreen:)` then to view coordinates; return `NSNotFound` on miss; clamp the proposed range and report it through `actualRange`.

#### F-18 — No text drag and drop inside the editor

- **Evidence (observed, static).** No `NSDraggingSource`, `beginDraggingSession`, `draggingEntered` or `registerForDraggedTypes` under `Sources/Penumbra/TextView`.
- **Fix.** Implement drag of the selection (move within, copy with ⌥) and drop of text/file paths, as NSTextView and the reference editors do.

#### F-20 — Line-number contrast below WCAG AA; Increase Contrast ignored

- **Evidence (observed).** `audit/scripts/contrast.py` over `ThemeCatalog.swift`: every syntax color in both default themes passes AA (lowest: type 4.59:1 in Hextech Light), but line numbers are 3.26:1 (Hextech Light) and 3.73:1 (Armada Dark) (`logs/contrast.log`). No `accessibilityDisplayShouldIncreaseContrast` usage.
- **Fix.** Darken/lighten `lineNumber` to ≥ 4.5:1 and provide higher-contrast variants when Increase Contrast is on.

#### F-22 — The next open after closing a large document is delayed (0.25–3.5 s)

- **Evidence (observed).** In the combined perf run:
  - `lines_100k.java` took `load=245.8ms` right after the 10 MB window closed (`logs/perf-release.log:19`); alone it takes 16.8 ms (`logs/perf-release-isolated-java-nowrap.log`).
  - `emoji_combining.txt` took `load=3505.7ms` right after the 1 MB-line window closed (`logs/perf-release.log:33`); alone it takes 12.7 ms (`logs/perf-release-isolated.log`).
  - Every script loads in 12 ms or less in isolation (`logs/load-breakdown.log`).
- **Inferred.** Main-thread work from tearing down the previous document (releasing line controllers and typeset fragments) delays the next main-actor resumption. In Umbra this would show as a pause when closing a big tab and opening another.
- **Fix.** Profile window and tab teardown with large documents; release caches incrementally or off the main thread.

#### F-23 — `main` has a red Umbra test caused by committed audit fixtures

- **Evidence (observed).** `SwiftModelTests.testRepositorySwiftFilesStayWithinTheSyntaxProblemCeiling` fails (`Umbra/Tests/UmbraTests/Swift/SwiftModelTests.swift:405`). It flags `docs/audit/core-editor/evidence/block-comment-string-fixture.swift` and `bracket-navigation-fixture.swift` (`logs/test-umbra-full.log:9570-9572`), both tracked and last changed in `d609d2cd` ("WIP: core-editor audit fixes…"). Nothing under `audit/` was flagged.
- **Why it matters.** The CI Umbra job runs this suite (`Scripts/ci-umbra-tests.sh:20`), so it is red on `main` until fixed, which hides new failures.
- **Fix.** Exclude `docs/` from the repository scan (or rename the fixtures to a non-`.swift` extension).

#### Other low items (observed, details in the scorecard)

No system recents or Quick Look preview, no command-line launcher, no plugin API, no per-command keybinding editor (Medium for keyboard-centric users), no indentation guides, `codesign --deep`, unenforced SwiftLint, and a deprecated `prepareTypeHeirarchy` call (`LanguageServerClient.swift:294`).

---

## 4. Benchmarks

### 4.1 Methodology

- **Build.** `swift build -c release --build-tests` of `audit/probes` (2 min 35 s, `logs/probes-build-release.log`) and the root release build (4 min 10 s, `logs/build-root-release.log`). No Debug numbers are used below.
- **Probe harness** (`audit/probes/Tests/AuditProbes/PerformanceProbes.swift`). A real 900 × 700 `NSWindow` with Umbra's editor defaults: line numbers, folding, minimap, method separators, sticky lines, Metal rendering. Steps:
  1. **Open.** `WorkbenchDocument.load` (Umbra's open path; viewport parse policy), then `setState` and one committed frame. "First frame" includes creating the window and the Metal layer.
  2. **Typing.** 120 keystrokes in the middle of the document, each sent through `NSWindow.sendEvent`. Each sample is the time from the event until `layoutSubtreeIfNeeded` + `displayIfNeeded` + `CATransaction.flush` return, measured with and without one extra run-loop turn. Not included: compositor latency to photons.
  3. **Enter.** 30 presses.
  4. **Scroll.** 240 steps of 30 pt from the top, each committed, then 40 random vertical jumps. Horizontal jumps were added for the wrap-off run. A committed frame is paced by the display: 8.33 ms on this 120 Hz panel is "one frame".
  5. **Memory.** `task_vm_info.phys_footprint`.
- **Wrapping.** The library defaults to wrapping on (`LayoutManager.swift:151`); Umbra defaults to off (`IDEPreferences.swift:1277`). Both were measured for the long-line file.
- **PerfHarness**, the repo's own tool (`.build/release/PerfHarness`), was run on the same fixtures (`logs/perfharness-release.log`).
- **Conditions.** Display awake (`caffeinate -u -d -i -s`), no other build running. Every row comes from a run with only that fixture (`AUDIT_CASE`), because in the first combined run each open was delayed by the previous window's teardown (F-22). The wrap-on 10 MB and 100k numbers from that combined run (`logs/perf-release.log`) are within 1–2 ms of the isolated ones for typing and scrolling.
- **Logs.** `logs/perf-release-isolated-java-nowrap.log`, `logs/perf-release-isolated.log` (emoji and JSON with wrap on), `logs/perf-release-json-nowrap.log`.

Fixtures (`audit/fixtures/generate.py`, deterministic seed):

| File | Size | Lines | Notes |
| --- | --- | --- | --- |
| `large_10mb.java` | 10,486,510 B | 363,515 | Synthetic Java classes |
| `lines_100k.java` | 2,875,787 B | 100,000 | |
| `one_line_1mb.json` | 1,048,632 B | 1 | Minified JSON |
| `emoji_combining.txt` | 2,097,379 B | 8,765 | ZWJ families, flags, skin tones, combining marks, Arabic, Hebrew, CJK, Hangul, zero-width, Devanagari |

### 4.2 Results versus targets (Release, Umbra defaults)

Target: typing under 16 ms; over 50 ms counts as a problem. Smooth scrolling should take one display frame.

| Fixture | Open (load / first frame) | Typing p50 / p95 / max | Enter p50 / p95 | Smooth scroll p95 / max | Jump p95 / max | Footprint after open | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10 MB Java (isolated, wrap off) | 51 ms / 219 ms | 5.85 / 8.37 / 11.53 ms | 8.2 / 9.7 ms | 9.6 / 10.5 ms | 18.0 / 18.2 ms | +58 MB | ✅ Meets target |
| 100k lines (isolated, wrap off) | 17 ms / 198 ms | 6.63 / 10.55 / 14.33 ms | 8.8 / 14.1 ms | 9.8 / 13.7 ms | 17.4 / 18.2 ms | +51 MB | ✅ Meets target |
| 2 MB emoji (isolated) | 13 ms / 217 ms | 4.22 / 5.31 / 5.86 ms | 4.9 / 7.4 ms | 9.2 / 11.4 ms | 15.2 / 24.9 ms | +56.8 MB | ✅ Meets target |
| 1 MB one line, wrap **on** | 10 ms / 200 ms | 25.15 / 25.42 / 25.77 ms | 11.9 / 12.3 ms | 8.6 / **244 ms** | **982 ms / 8,897 ms** | +94 MB | ⚠️ Typing over target; ❌ jump stalls |
| 1 MB one line, wrap **off** (Umbra default) | 8 ms / 210 ms | **42.02 / 42.37 / 42.62 ms** | 11.9 / 12.7 ms | 16.6 / **322 ms** | 46 / **1,201 ms**; horizontal 26.8 / 34.4 ms | +96 MB | ⚠️ Typing at 2.6× target; ❌ jump stalls |

PerfHarness cross-checks (`logs/perfharness-release.log`):

| Measurement | Result | Note |
| --- | --- | --- |
| `keystroke --at middle --metal`, 10 MB | p50 0.46 ms, p95 0.57 ms | Edit + visible update only, no window flush |
| `keystroke-budget --lang java`, 10 MB | until-observer p95 0.56 ms, 0 waits, 0 synchronous highlight lines | |
| `keystroke`, 1 MB one line | p50 9.1 ms, p95 9.5 ms | The edit is cheap; the probe's extra 16–33 ms is layout and draw |
| `open --highlighted --mmap`, 10 MB (eager whole-file parse) | 3.04 s, RSS +634 MB | Library option; Umbra uses viewport parsing |
| `search 'return'`, 10 MB | 200 ms, 25,070 matches | Legacy `SearchController` path |
| `save` after one edit, 10 MB | 70 ms | Atomic, fsynced |
| `goto --percent 90`, 10 MB | 21 ms | |
| `enter-session synthetic --lines 20000` | Enter median 1.7–2.7 ms; scroll page 6.2 ms; paste 5,000 lines 104 ms; Select All Occurrences (6,336) 51 ms | 1 shift visit per Enter, bounded handles |
| Interactive budgets (typing with popup, completion, diagnostics) | All `result=pass`; typing with the completion popup on a large file p95 16.9–18.2 ms | Popup typing is at the edge of the target |

Large edit (Release, `logs/undo10mb-release.log`):

| Operation | Result | Target | Verdict |
| --- | --- | --- | --- |
| Replace whole 10 MB document with "x" | 1,477 ms | — | ⚠️ |
| Undo it | 8,660 ms (9,847 ms in a second run) | Under 1 s | ❌ F-07 |

### 4.3 Builds

| Build | Result | Warnings |
| --- | --- | --- |
| Root, release (`swift build -c release`) | ✅ 4 min 10 s | 49: 1 library deprecation (`LanguageServerClient.swift:294`); 48 in `Tools/PerfHarness` (MainActor isolation) |
| Root, debug with tests (`swift build --build-tests`) | ✅ 1 min 05 s (incremental) | 196 lines; all MainActor-isolation warnings in `Tests/PenumbraTests` (Swift 5 mode) and `PerfHarness` |
| Umbra, debug (`swift build --package-path Umbra`) | ✅ 1 min 40 s (incremental) | 3 distinct: `prepareTypeHeirarchy` deprecation, `accessibilityAttributeValue` deprecation (`IDERecoveryHarness.swift:268`), one SwiftPM "missing creator" note for the MLX bundle |
| `xcodebuild` | Not run | Section 6 |

### 4.4 Tests

| Suite | Command | Result | Time |
| --- | --- | --- | --- |
| Root (libraries) | `caffeinate -u -d -i -s swift test --skip-build` | ✅ 5,819 XCTest executed, **0 failures**, 25 skipped (mostly SourceKit/toolchain-gated: `SwiftSourceKitCeilingTests` 6, `SwiftPreviewPipelineIntegrationTests` 4); 8 swift-testing passed | 15 min 34 s |
| Umbra (CI filter) | `caffeinate -u -d -i -s swift test --package-path Umbra --skip-build --skip 'ExternalACPLiveTests\|IDEConcurrentEditStressTests'` | ❌ 3,637 XCTest executed, **1 failure**, 99 skipped; 42 swift-testing passed | 11 min 50 s |
| Audit probes (correctness, Debug) | `swift test --filter 'EditingProbes\|FileIOProbes'` in `audit/probes` | 26 probes: 14 fail by design (each failure is a finding above), 1 skipped (disk full) | 81 s |

The Umbra failure is pre-existing and unrelated to the audit's files (F-23). Logs: `logs/test-root-full.log`, `logs/test-umbra-full.log`, `logs/probes-correctness.log`, `logs/probes-crash.log`.

Coverage was not measured (section 6).

---

## 5. Prioritized roadmap

### Quick wins (under a day each)

1. **F-02** Make `ReplacementStringParser` total (literal fallback on overflow or unknown group) and add a fuzz test.
2. **F-01** Snap vertical-move targets (and every programmatic selection) to grapheme boundaries; add the probe as a test.
3. **F-03** Apply `detectedLineEndings` in `setState`; normalize inserted text to it; status bar follows.
4. **F-04** Resolve symlinks before the atomic write.
5. **F-05** Writability and lock check before saving; autosave skips locked files.
6. **F-08** Add the missing Cocoa text selectors to `doCommand(by:)` with a kill buffer.
7. **F-09/F-10** End undo groups on selection changes; raise the group cap.
8. **F-17/F-20** Fix `characterIndex(for:)`/`attributedSubstring`; raise line-number contrast.
9. **F-21/F-23** Fix the red `SwiftModelTests` case; add the full root suite, SwiftLint and `perf-gate.py` to CI.

### Medium (days to a couple of weeks)

1. **F-13** Compute outgoing LSP positions from UTF-16 offsets with LSP line rules.
2. **F-14** Cancellation for every LSP request (`withTaskCancellationHandler` + `$/cancelRequest`).
3. **F-12** EditorConfig.
4. **F-11** IME composition at every caret.
5. **F-16** Specific save errors with errno; confirmed in-place fallback.
6. **F-18** Text drag and drop in the editor.
7. Per-command keybinding customization (a keybindings file, then a UI).
8. System recents (`noteNewRecentDocumentURL`), Quick Look for unsupported previews, an `umbra` command-line launcher.

### Architectural

1. **F-06** Viewport-bounded typesetting for very long lines (chunked fragments around the visible range, asynchronous fill, a long-line mode).
2. **F-07** Bulk line-index rebuild (or snapshot swap) for large undo/redo and large pastes.
3. **F-19** Decide the distribution channel; if App Store, a sandboxed target without Sparkle and with security-scoped process spawning.
4. An extension model (even a scripting or command-plugin layer), if competing with VS Code, Nova or Zed matters.

---

## 6. Unverified items

| Item | Why it's unverified |
| --- | --- |
| Disk-full save behavior | The probe needs a RAM disk volume (`AUDIT_FULL_VOLUME`); not mounted in this session. The code maps every error to `ioFailure` (F-16), so the message is at least generic, not wrong. |
| Umbra GUI journeys (status bar showing LF for CRLF files, symlink save from the app, Find panel crash in the app) | No interactive app session was driven; these are inferred from the shared code paths cited in F-02 to F-04. |
| VoiceOver end to end | No AX client could run in this session; the prior audit (CE-27) found the `AXTextArea` but could not exercise VoiceOver either. |
| LSP behavior with a live server (latency effect of F-14, the desync of F-13) | No language server was launched; both findings rest on source reading plus the line-number probe. |
| Code coverage percentage | Running with `--enable-code-coverage` needs a full instrumented rebuild; not done. |
| `xcodebuild` of the Xcode project | Not run; the SwiftPM builds are the CI path (`editor-ci.yml:74,85,157`). |
| Notarization | `build-app.sh` notarizes only with Apple credentials, which were not available. |
| Typing latency to photons | Measurements stop at the committed Core Animation transaction; compositor and display latency are not included. |
| Whether the 3.5 s delay in F-22 can happen in the app | Observed only in the probe sequence; the cause is inferred. |

---

## Appendix A — Project map (Step 1)

**Platforms and UI stack (observed).** Two SwiftPM packages.

- The root package (`Package.swift`, tools 6.0) holds the libraries. It targets macOS 14 and builds in Swift 6 language mode (`Package.swift:10`; the vendored `PenumbraLuna` is Swift 5 mode).
- `Umbra/Package.swift` (tools 6.2) holds the app. It targets macOS 26, also builds in Swift 6 language mode, and depends on the root package by path.
- The editor is AppKit: `TextView` is a clip-view-backed scroll container and `TextInputView` implements `NSTextInputClient`. The app chrome is SwiftUI.

**Text engine (observed).** Penumbra is a fork of Runestone, ported from UIKit to AppKit through a UIKit-compatible shim.

- **Buffer.** `StringView` has two storage modes:
  - Files use a piece tree (`PieceTree.swift`, a red-black tree) over a `MAP_PRIVATE` mmap of a private APFS clone of the file, plus an append-only add buffer. It is guarded by an `NSRecursiveLock`, and background parses read immutable snapshots.
  - Small and untitled buffers use contiguous `NSMutableString` storage, switching to the piece tree at 256 KB.
- **Encoding.** The buffer is UTF-8; other encodings are transcoded at load and save. Public offsets are UTF-16, and tree-sitter is fed UTF-16.
- **Lines.** `LineManager` is a red-black tree (`PackedLineIndex`) with bounded line handles.
- **Layout.** CoreText typesetting (`LineTypesetter`) with a fragment cache.
- **Rendering.** CoreGraphics, or a Metal glyph-atlas renderer, which Umbra enables by default.

**Data flow.**

1. Disk → `DocumentLoader` (mapped, streamed or transcoded; BOM handling; encoding detection with UTF-8, then Windows-1252, then Latin-1) → `TextViewState` (string storage, line index, line-ending detection, tree-sitter parse per policy: eager, deferred or viewport).
2. `TextView.setState` → `LayoutManager`, which lays out visible rows only → `LineController`/`LineTypesetter` → draw (Metal or CG).
3. Each edit goes through `TextInputView.replaceText`, which updates the storage, the line index, the incremental tree-sitter edit, undo and the visible rows. `EditorIntelligence` is notified through `PenumbraEditorAdapter`, and completion and diagnostics are scheduled, not awaited.
4. Save: `TextView.write` → `DocumentWriter` (temp file, fsync, rename, directory fsync) → the buffer re-bases onto a clone of the new file.

**Threading (observed).** `TextView` and `TextInputView` are main-actor. Parses run on background queues over snapshots, with stale results dropped. LSP and indexing run in actors and tasks. Risky primitives counted with `rg` in Penumbra:

| Primitive | Count |
| --- | --- |
| `semaphore.wait` | 11 |
| `.waitUntilCompleted` (Metal) | 5 |
| `nonisolated(unsafe)` | 38 |
| `@unchecked Sendable` | 66 |

**Dependencies (observed).**

- **Libraries:** ChimeHQ LanguageClient 0.8.2, LanguageServerProtocol 0.14.2 and JSONRPC 0.9.2; swift-syntax 603.0.2; FSEventsWrapper, sunflower, swift-glob, Queue, Semaphore and ProcessEnv. Tree-sitter grammars are vendored as targets.
- **App:** those, plus Sparkle 2.10.1, MLX (mlx-swift 0.33, mlx-swift-lm 3.33), SwiftNIO-based Postgres/MySQL/Mongo drivers, DiagramKit, xcode-project-format and a GhosttyVt binary target.

**Languages (observed).**

- **Tree-sitter grammars in the root package:** Bash, C, C++, Diff, GitIgnore, Go, HTTP, Java, Kotlin, Mermaid, Rust, SQL, Swift and TOML.
- **Bundled queries in `PenumbraLanguages`:** CSS, HTML, JavaScript, JSON, Python, TypeScript and YAML. GraphQL and Markdown have their own packs.
- **Semantic intelligence:**
  - Native Java (`JavaIntelligence`, 75k LOC), Swift (`SwiftIntelligence`, using swift-syntax), TypeScript and Spring.
  - LSP for SourceKit, TypeScript and Python, plus user-defined servers (`Umbra/Sources/Umbra/LanguageServers`).

**Size (observed, `rg --files -g '*.swift' | xargs cat | wc -l`).**

| Area | Lines of Swift |
| --- | --- |
| `Sources/Penumbra` | 79,991 |
| `Sources/EditorIntelligence` + LSP | 13,830 |
| `Sources/JavaIntelligence` | 75,017 |
| `Umbra/Sources` | 182,439 |
| `Packages/` | 100,770 |
| `Tests` | 115,702 |
| `Umbra/Tests` | 79,222 |
| Repository total (excluding `.build`, `audit`) | ~710,000 |

**Build, tests and coverage (observed).**

- **Build:** SwiftPM. There is also an Xcode project, and `Scripts/build-app.sh` packages, signs and notarizes the app.
- **Tests:** about 5,820 XCTest functions at the root and about 3,640 in Umbra, plus 61 swift-testing `@Test` functions. Root results are in section 4.4.
- **CI:** GitHub Actions on an `xcode-27` runner (`editor-ci.yml`). It runs the Umbra suite, the AgentKit suite, 15 Java suites and 3 root suites.
- **Coverage:** not measured (section 6).
