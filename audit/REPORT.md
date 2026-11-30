# Umbra / Penumbra — editor audit against VS Code, Xcode, Sublime Text, Nova, Zed and BBEdit

Audit date: 2026-11-30. Revision under test: `1dda2a6d` ("WIP: core-editor audit fixes, LSP transport, save paths, audit harness"), which is `main`, one commit ahead of `origin/main`.

This pass re-checked the tree after that commit. An earlier draft of this file described the parent (`ea9cdfde`) and listed bugs that `1dda2a6d` then fixed. Those are in [section 3.0](#30-fixed-on-this-revision). Everything below is the current tree.

Machine: Apple M1 Pro, 32 GB, macOS 27.2.1 (`26B131`). No product source file was edited. Probes and this report live under `audit/`.

Conventions:

- **Observed** — run, measured, or read at the cited line on this revision. New logs: `audit/logs/probes-recheck.log`, `probes-lsp-recheck.log`, `unit-recheck.log`, `recheck-release.log`, `contrast-recheck.log`.
- **Inferred** — drawn from observed facts, not itself exercised in the app UI.
- **Unverified** — not checked; listed in section 6.

Probe tests live in `audit/probes` (its own package, depending on the root package by path). They drive a real `TextView` in a real `NSWindow`, with key events sent through `NSWindow.sendEvent`. Fixtures come from `audit/fixtures/generate.py`.

---

## 1. Executive summary

**Verdict.** On ordinary source files this is a fast, carefully built editor, and the data-loss bugs found on the parent — arrow keys splitting emoji, CRLF files gaining bare LFs, saves replacing symlinks, a regex replace string that trapped the process — are fixed and covered by tests. What is left is narrower: the selection setter still accepts a caret between the halves of a surrogate pair, and typing there writes `U+FFFD`; a 1 MB line and the undo of a 10 MB replace still block the main thread for far longer than a frame; and the app is not sandboxed. The product around the engine (Git, debugger, terminal, test runner, agent) is broader than Sublime, Nova or BBEdit.

| Area | Score (0–10) | One-line reason |
| --- | --- | --- |
| A. Core editing | 7 | Everyday editing, Unicode arrows, IME, Emacs bindings, line endings and undo grouping now hold; the selection setter can still split a surrogate, and there is no EditorConfig. |
| B. Code intelligence | 8 | Incremental tree-sitter, versioned LSP sync, UTF-16 positions, and LSP line numbers that ignore U+2028/2029/0085. Completion, hover and navigation cancel; rename and format do not. |
| C. Performance | 7 | Prior isolated runs: typing p95 ≤ 11 ms at 10 MB and 100k lines. Remeasured here: a 1 MB line types at 42 ms and scroll jumps stall 1.2 s; undoing a 10 MB replace takes 11.7 s. |
| D. Reliability | 7 | Atomic, fsynced saves; symlinks are followed; read-only files are refused unless the user confirms; errors name disk-full and permission failures. No in-place fallback when the folder is read-only. |
| E. Platform | 6 | Native AppKit, window tabs, Dark Mode, hardened runtime and notarization. Not `NSDocument`, not sandboxed, no text drag-and-drop, no system recents or Quick Look. |
| F. Accessibility | 6 | AX text area, Reduce Motion and zoom are honored; default syntax colors pass WCAG AA; line numbers do not (3.26:1 and 3.73:1). Increase Contrast is ignored. VoiceOver was not exercised. |
| G. Developer workflow | 8 | Terminal, Git, DAP debugger, run/test, and an AI agent. Keymaps are presets plus one rebindable action. No extension API. |
| H. Code quality | 7 | Clean split between buffer, intelligence and app. Swift 6 language mode. The new regression tests pass (99/99). CI still runs three engine suites, not the ~5,800, and does not run SwiftLint. |

**Top 5 risks**

1. **A caret between surrogate halves still corrupts the character (High, observed).** Assigning the selection to offset 1 in `👨‍👩‍👧` and typing `x` saves `U+FFFD x U+FFFD …`. Arrow keys and a click sample across that glyph no longer land there. The setter does not snap.
2. **Undo of a whole-document replace on 10 MB freezes the main thread for 11.7 s (High, observed).** Replace itself takes 2.0 s. The line index is still updated one line at a time (`LineManager.insert`).
3. **A 1 MB line misses the typing target and stalls on scroll jumps (Medium, observed).** Wrap off (Umbra's default): typing p50 42 ms, vertical jump max 1.2 s, smooth-scroll spike 313 ms. The unwrapped line is capped at 10,000 pt and still typeset from the start.
4. **The app is not sandboxed (Medium, for the stated App Store goal).** `Umbra.entitlements` is an empty dictionary, and the app uses Sparkle plus child processes (terminal, Gradle, git, LSP).
5. **CI does not run the engine suite (Medium, observed).** `.github/workflows/editor-ci.yml` runs three root filters. The bugs fixed in `1dda2a6d` are exactly the kind that suite is for, and they were not caught on `main` until this audit.

---

## 2. Scorecard

Status: **Present**, **Partial**, **Missing**, **Broken**. Severity applies to the gap.

### A. Core editing

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| ←/→ and ⌫ over grapheme clusters | Present | — | `unicode.arrows` / `unicode.backspace`: no inside-cluster stops, no lone surrogates (`probes-recheck.log`). |
| ↑/↓ over grapheme clusters | Present | — | `unicode.vertical: inside-cluster stops=[] of 54`; typing after ↑ keeps the emoji and saves valid UTF-8 (`probes-recheck.log`). Snap: `LineMovementController.swift:39-47`. |
| Caret placed on a raw UTF-16 offset inside a cluster | **Broken** | High | F-01. |
| Mouse hit-testing on a ZWJ family | Present (this sample) | — | `unicode.mouseHit: sampled 141 x positions; inside-cluster hits=[]`. The hit-test itself does not snap (`LineController.swift:903`); see F-01. |
| Standard Mac bindings (⌘←, ⌥←, ⌃N/P/D/H) and Emacs ⌃A/E/K/F/B/T | Present | — | `emacs.failures: []` (`probes-recheck.log`). Selectors: `TextInputView+MouseKeyboard.swift:391-411`. |
| Undo/redo, IME commit as one step, multi-caret undo, caret-move ends the group | Present | — | `ime.japanese`, `undo.caretMove` (text left `hello`), `undo.multicaret` (`probes-recheck.log`). Group cap is 10,000 (`TimedUndoManager.swift:5`); 300 edits all undo. |
| Unicode text, RTL, CJK display | Present | — | `unicode.rtl` moves in logical order. Visual-order movement, as `NSTextView` does through RTL runs, is not implemented. Informational. |
| IME (Japanese, Korean, press-and-hold, dead keys, several carets) | Present | — | `probes-recheck.log`: `ime.japanese`, `ime.korean`, `ime.pressAndHold`, `ime.deadKey`, `ime.multicaret` text `aか\nbか`. |
| IME geometry (`characterIndex(for:)`, `attributedSubstring`) | **Broken** | Low | F-02. |
| Line endings (LF, CRLF, CR) detected and kept on Enter and paste | Present | — | `crlf.enter` bare LFs = 0; `cr.enter` LFs = 0; `crlf.paste` bare LFs = 0. Applied in `TextInputView.swift:1681`. |
| Encodings (UTF-8, BOM, UTF-16 LE/BE, Windows-1252), no trailing newline | Present | — | Eight round-trips byte-identical when unchanged, and they keep BOM, encoding and ending when edited (`probes-recheck.log`). |
| Tabs/spaces, indent width, auto-indent | Present | — | `Sources/Penumbra/CLAUDE.md` (indent on Enter, `detectIndentStrategy`). Not re-exercised as a probe this pass. |
| EditorConfig | **Missing** | Medium | F-03. |
| Multi-cursor, column selection, find/replace (regex), project search | Present | — | Regex replace of `(b)` → `[$1]x` yields `a[b]xc`, including the string that used to trap (`CrashProbes`, 3/3 passed). Project search: `IDEWorkspace+FindInFiles.swift`. |
| Bracket matching, auto-pairs, comments, move/duplicate line, folding | Present | — | Documented and tested in the engine (`Sources/Penumbra/CLAUDE.md`). Not re-probed this pass. |
| Indentation guides | Missing | Low | `rg -i 'indentGuide\|indentationGuide' Sources Umbra/Sources` → no hits. |

### B. Code intelligence

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Syntax highlighting | Present | — | Incremental tree-sitter. Grammar packs in `Package.swift:25-48` plus CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML, GraphQL, Markdown. |
| LSP document versioning and incremental sync | Present | — | `LanguageServerClient.swift` client-owned versions; full sync when the base length disagrees. Not re-read line by line this pass; the file's sync path was not the part `1dda2a6d` rewrote. |
| LSP position encoding | Present | — | Outgoing positions use `textView.lspTextLocation(at:)` (`PenumbraEditorAdapter.swift:191-197`). UTF-16 columns. |
| LSP line numbering vs U+2028/2029/0085 | Present | — | Editor row 4, `lspTextLocation` line 1, which matches LSP's count (`probes-lsp-recheck.log`). `LSPLineNumberingTests` 7/7 passed. |
| LSP request cancellation | Partial | Low | F-04. Completion, hover, definition, references, code actions and semantic tokens cancel. Rename and formatting do not. |
| Outline, go to symbol, fuzzy go to file | Present | — | `IDEMenuShortcuts.swift`; `QuickOpenFileRanker.swift`. Not re-exercised in the UI this pass. |
| Native Java / Swift / TypeScript intelligence | Present | — | `Sources/JavaIntelligence`, `SwiftIntelligence`, `TypeScriptIntelligence`. |

### C. Performance

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Open + first frame, ordinary files | Present | — | Prior isolated release runs: 10 MB 51/219 ms, 100k lines 17/198 ms, emoji 13/217 ms (`perf-release-isolated*.log`). Not remeasured this pass; open path unchanged in `1dda2a6d`. |
| Typing on ordinary files | Present | — | Prior isolated runs: p95 5–11 ms. Under the 16 ms target. |
| Typing on a 1 MB line | Partial | Medium | F-05. Remeasured: p50 42.4 ms, p95 43.2 ms. |
| Scrolling ordinary files | Present | — | Prior runs: smooth p95 ≈ 10 ms, jumps ≤ 21 ms. |
| Scrolling inside a 1 MB line | **Broken** | Medium | F-05. Jump max 1,216 ms; smooth-scroll max 313 ms. |
| Undo of a large edit | **Broken** | High | F-06. 11.7 s. |
| Memory vs file size | Present | — | Prior isolated 10 MB open: +58 MB with viewport parsing. This pass's memory sample is not comparable (the 10 MB undo ran in the same process first). |
| Keystroke work bounded by the viewport | Present | — | Prior `PerfHarness enter-session` (`perfharness-release.log`). Enter path not in this commit's diff. |

### D. Reliability

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Atomic save (temp, fsync, rename, directory fsync) | Present | — | `DocumentWriter.swift:145-206`. |
| Symlinks | Present | — | `symlink.save: link still a symlink=true; target updated=true`. `resolvingSymbolicLink` at `DocumentWriter.swift:109-128`. |
| Read-only files | Present | — | Engine throws `readOnlyFile` (`probes-recheck.log`). The app asks before overwrite (`IDEWorkspace+Saving.swift:154-157`, `askToOverwriteReadOnlyFile` at 235-240). Autosave is not interactive, so it does not overwrite. |
| Read-only folder | Partial | Low | F-07. `permissionDenied`, original intact, no in-place fallback. |
| Disk full | Partial | — | `failure` maps `ENOSPC`/`EDQUOT` to `diskFull` (`DocumentWriter.swift:369-375`). Not exercised (section 6). |
| Autosave and crash recovery | Present | — | Save on focus loss; `Umbra/Sources/Umbra/Recovery/`. Full-app crash was not reproduced this pass. |
| External changes | Present | — | Content-based sync (`IDEOpenDocumentDiskSync.swift`). Not re-probed this pass; that file is not in `1dda2a6d`. |
| Large files and binary files | Present | — | 50 MB degraded / 500 MB read-only (`LargeFilePolicy.swift`). Binary open refused: `invalidEncoding` (`probes-recheck.log`). Umbra routes binaries to the hex editor. |
| `fatalError` on user input | Present (gone from the replace parser) | — | `ReplacementStringParser` has no `fatalError`. The `$999…x` replace survives (`CrashProbes`). Remaining `fatalError`s are `init(coder:)` and internal tree invariants. |
| Swift 6 strict concurrency | Present | — | `.swiftLanguageMode(.v6)` on library and app targets (`Package.swift:10`, `Umbra/Package.swift`). |

### E. Platform

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Document model | Missing (`NSDocument`), custom equivalent Present | Low | No `NSDocument` in `Umbra/Sources`. Workspace, save and recovery are custom. |
| Recents | Partial | Low | App Open Recent exists. `noteNewRecentDocumentURL` is not called (`rg` over the repo: no hits), so Dock/Finder recents are not updated. |
| Window restoration, tabs, full screen, Dark Mode | Present | — | `IDESessionStore.swift`; `IDERootView.swift` tabbing; `ThemeCatalog.swift` light/dark palettes. |
| Services | Present | — | `validRequestor` (`TextInputView+NSTextInputClient.swift:65-70`). |
| Drag and drop of files | Present | — | `IDERootView.swift` (file drop on the window). |
| Drag and drop of text in the editor | **Missing** | Low | F-08. |
| Quick Look, command-line launcher | Missing | Low | No `QLPreview` in `Umbra/Sources`. No `umbra` CLI installer. |
| `open -a` | Present | — | `IDEAppDelegate.swift` `application(_:open:)`. Not launched this pass. |
| Sandbox | **Missing** | Medium | F-09. |
| Hardened runtime, notarization | Present | — | `Scripts/build-app.sh` uses `--options runtime`, `notarytool`, `stapler`. Notarization was not run (no credentials). |

### F. Accessibility

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Font scaling | Present | — | Zoom commands in `IDEAppCommands.swift` / `IDEMenuShortcuts.swift`. |
| Contrast (WCAG AA 4.5:1) | Partial | Low | F-10. |
| Increase Contrast | Missing | Low | No `accessibilityDisplayShouldIncreaseContrast` (`rg`: no hits). |
| Reduce Motion | Present | — | `MotionPreference.swift`. |
| VoiceOver | Partial | — | `NSTextInputClient` and `TextInputView+Accessibility.swift` exist. VoiceOver itself was not run (section 6). |

### G. Developer workflow

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Terminal, Git, build/run, debugger, AI | Present | — | `Umbra/Sources/Umbra/Terminal`, `Git`, `Run`, `Debug` (DAP), `Agent`. Not launched end to end this pass. |
| Extensibility | Missing | Low | No plugin API. LSP servers are configurable (`LanguageServers/`). |
| Settings and keybindings | Partial | Medium | Four keymap presets (`IDEPreferences.swift` keymap section). One rebindable action (Go to File). No per-command keybinding file. |

### H. Code quality

| Item | Status | Severity | Evidence |
| --- | --- | --- | --- |
| Layer separation | Present | — | `EditorIntelligence` does not depend on `Penumbra`. The adapter is `PenumbraEditorAdapter.swift`. |
| Tests for the fixes | Present | — | `unit-recheck.log`: 99 tests, 0 failures (line endings, writer, Emacs, LSP lines, multi-caret IME, replacement parser, undo, vertical caret). |
| Full suite on this commit | Partial | — | Not re-run. The committed logs (`test-root-full.log`, `test-umbra-full.log`) are from the parent, before these fixes. See section 6. |
| CI | Partial | Medium | F-11. |
| Linting | Partial | Low | `.swiftlint.yml` exists. `which swiftlint` → not found. No workflow runs it. |
| Documentation | Present | — | `CLAUDE.md` per area, `docs/PERFORMANCE_RULES.md`, `docs/ADDING_A_LANGUAGE.md`. |
| Dependencies | Present | — | Pinned: LanguageClient 0.8.2, LanguageServerProtocol 0.14.2, JSONRPC 0.9.2, swift-syntax 603.0.2 (`Package.resolved`). |

---

## 3. Detailed findings

### 3.0 Fixed on this revision

Confirmed by re-running the probes and the new unit tests. These were broken on `ea9cdfde` and are not current bugs.

| What was wrong | Evidence it is fixed |
| --- | --- |
| ↑/↓ landed inside a grapheme, and typing wrote `U+FFFD` | `unicode.vertical` has no inside-cluster stops. After ↑, typing `x` saves `78f09f91a8…` (ASCII `x` plus intact UTF-8). `VerticalCaretGraphemeTests` passed. |
| Regex replacement `$999…x` hit `fatalError` | `CrashProbes` 3/3 passed, including `replacementText`. Parser returns the digits as literal text (`ReplacementStringParser.swift:175-178`). |
| CRLF/CR files gained bare LFs on Enter and paste | `textView.lineEndings` is `.crlf` / `.cr` after open. Saved files have 0 bare LFs. `DetectedLineEndingsTests` 5/5 passed. |
| Saving through a symlink replaced the link | Link stays a symlink; the target gains the edit. `DocumentWriterTests` symlink cases passed. |
| Read-only files were overwritten silently | Save throws `readOnlyFile` ("The file is read-only."). The app prompts (`askToOverwriteReadOnlyFile`). |
| ⌃A ⌃E ⌃K ⌃F ⌃B ⌃T did nothing | `emacs.failures: []`. `EmacsKeyBindingTests` 9/9 passed, including a kill ring and grapheme-safe transpose. |
| Moving the caret did not end the typing undo group | After `hello`, two ←, and `X`, one ⌘Z leaves `hello`. |
| Undo history capped at 100 groups | Default is 10,000. 300 separate edits all undo. |
| IME with several carets dropped the others | Composition of `か` at two carets yields `aか\nbか`. `MultiCaretMarkedTextTests` 4/4 passed. |
| LSP positions counted U+2028/2029/0085 as line breaks | `lspTextLocation` line = 1, matching the protocol. The editor's own row is still 4, which is what it draws. `LSPLineNumberingTests` 7/7 passed. |
| LSP requests were never cancelled | `LSPRequestTransport` sends `$/cancelRequest` when the calling task is cancelled. Completion, hover, definition, references, implementation, type definition, code action, signature help, semantic tokens, document symbols and code lens go through `cancellableRequest` (`LanguageServerClient.swift:216-517, 712-724, 816`). |
| Every save error was `ioFailure` | `DocumentWriteError` now has `permissionDenied`, `readOnlyFile`, `readOnlyVolume`, `diskFull` (`DocumentWriter.swift:5-27`). |

### High

#### F-01 — The selection setter accepts a caret between surrogate halves, and the next insert corrupts the character

- **What.** `TextInputView.selection` stores the range it is given (`sanitizedSelection` only adjusts for folds, `TextInputView.swift:2512-2516`). `LineMovementController` snaps arrow-key targets to a grapheme boundary (`LineMovementController.swift:41-46`). Nothing else does. Inserting at offset 1 of `👨‍👩‍👧` replaces the high surrogate and the low surrogate with `U+FFFD`.
- **Why it matters.** The bytes that get saved are replacement characters, not the emoji. Arrow keys no longer do this. Anything that places the caret by a raw UTF-16 offset still can: a go-to-column, a language-server selection, or a future edit command. `closestIndex` asks Core Text for a UTF-16 index and does not snap (`LineController.swift:903`). A click sample across one ZWJ family at y = 8 did not land inside it (141 positions, all on boundaries), so this was not reproduced with the mouse on that glyph.
- **Evidence (observed).** `unicode.interiorCaret: assigned offset 1, caret stayed at 1; after typing x = U+FFFD U+0078 U+FFFD U+200D U+1F469 U+200D U+1F467` (`probes-recheck.log`). Test `testTypingAtAnInteriorCaretCorruptsTheCluster` failed on the assertion that the setter would reject offset 1.
- **Reproduce.** Probe `EditingProbes/testTypingAtAnInteriorCaretCorruptsTheCluster`, or set the caret to UTF-16 offset 1 in `👨‍👩‍👧` and type.
- **Fix.** Snap both ends of every selection to a grapheme boundary in the setter (the same `rangeOfComposedCharacterSequence` the arrow keys use), and snap again at the start of `replaceText` so a stale range cannot split a surrogate. Add the probe as a regression test.

#### F-06 — Undo of a whole-document replace on 10 MB blocks the main thread for 11.7 s

- **What.** Select-all, replace with `x`, undo. The line index is rebuilt by inserting each of the 363,515 lines separately (`LineManager.insert`, `LineManager.swift:379-400`, one `insertLine` per newline).
- **Why it matters.** Select-all-then-type is a common accident, and ⌘Z is the recovery. An 12-second beachball with no progress looks like a hang. The text does come back identical.
- **Evidence (observed).** Release, this commit: `undo.large: replace-all 1974.3ms, undo 11737.7ms, restored identical=true` (`recheck-release.log`). On the parent the same probe was 1,477 ms / 8,660 ms (`undo10mb-release.log`). Both are far over a second. A sample of the parent run (`undo10mb-sample.txt`) showed the main thread inside `LineManager.insert` → red-black rebalance, dominated by retain/release. That loop is unchanged. The higher number this pass was not isolated from other load, so it is not claimed as a regression; it is the measurement on this revision.
- **Reproduce.** `cd audit/probes && swift test -c release --filter EditingProbes/testUndoOfWholeDocumentReplaceOn10MB`.
- **Fix.** When an edit inserts more than a few thousand lines, rebuild that span of the line index in one pass (the same construction `setState` uses) instead of one node per line. A snapshot swap of the piece tree and the line index for very large undo records is the other approach.

### Medium

#### F-03 — No EditorConfig support

- **Evidence (observed).** `rg -il editorconfig Sources Umbra/Sources` → no implementation. `.editorconfig` is only mentioned as an unrecognized file name in `LanguageIdentifierTests.swift`.
- **Why it matters.** Xcode 16, Zed, Nova and BBEdit read `.editorconfig` themselves. VS Code and Sublime do it through a plugin that almost every project expects. Indent style, indent size, end of line, charset, final newline and trailing whitespace from the repo are ignored.
- **Fix.** On open, walk parent directories to `root = true`, parse the file, and apply those keys above the user's defaults. `end_of_line` should set `lineEndings`, which open now honors.

#### F-04 — Rename and formatting are not cancelled

- **What.** The typing-path requests go through `cancellableRequest`, which sends `$/cancelRequest` and stops waiting (`LanguageServerClient.swift:708-719`, `LSPRequestTransport.swift:105-136`). `requestRename` (`:371`) and `requestFormatting` (`:387`, `:396`) still call `server.rename` / `server.formatting` / `server.rangeFormatting`. Those use JSONRPC's continuation, which ignores task cancellation.
- **Why it matters.** A superseded completion no longer piles up, which was the expensive case. A format or rename that the user dismisses still runs to completion on the server. Lower severity than the old "nothing cancels."
- **Evidence (observed, static).** The call sites above. No live language server was started.
- **Fix.** Send rename and both formatting methods through `cancellableRequest` as well.

#### F-05 — A 1 MB line types at 42 ms and scroll jumps stall for over a second

- **What.** With wrapping off (Umbra's default, `IDEPreferences`), the engine still typesets an unwrapped line out to 10,000 pt (`LayoutManager.swift:163-170`). A 1,048,632-byte one-line JSON file uses that cap (`contentSize=(9988.0, 17584.0)`).
- **Why it matters.** Minified JSON, lockfiles and logs are normal. The target is under 16 ms per keystroke; over 50 ms is a problem. 42 ms is between those, and it is steady, not a spike. A jump inside the line is a 1.2 s stall.
- **Evidence (observed, release, this commit, wrap off).** `recheck-release.log`:

  | | p50 | p95 | max |
  | --- | --- | --- | --- |
  | Typing | 42.35 ms | 43.19 ms | 43.84 ms |
  | Enter | 12.05 ms | 12.70 ms | 40.40 ms |
  | Smooth scroll | 9.44 ms | 17.08 ms | 312.97 ms |
  | Vertical jump | 15.97 ms | 47.53 ms | 1,216.40 ms |
  | Horizontal jump | 27.30 ms | 28.61 ms | 35.63 ms |

  Open: load 5.5 ms, first frame 92 ms. The parent run was typing p50 42.02 ms and jump max 1,201 ms (`perf-release-json-nowrap.log`), so this did not move. Wrap-on, measured on the parent only: typing p50 25 ms, jump max 8.9 s (`perf-release-isolated.log`).
- **Reproduce.** `AUDIT_CASE=one_line_1mb.json AUDIT_WRAP=0 swift test -c release --filter PerformanceProbes` in `audit/probes`.
- **Fix.** Typeset a long line in bounded chunks around the viewport instead of from column 0. Cap the work per frame and fill the rest asynchronously. A long-line mode that stops highlighting past N columns is what VS Code does, and it would remove the 10,000 pt typeset.

#### F-09 — The app is not sandboxed

- **Evidence (observed).** `Umbra/Resources/Umbra.entitlements` is an empty `dict`. `Info.plist` has Sparkle keys. The root `CLAUDE.md` says Umbra is intended for the Mac App Store, and that `Penumbra` itself must stay sandbox-safe.
- **Why it matters.** Direct distribution (the way Sublime, Nova and BBEdit ship) does not need the sandbox. An App Store build would: the sandbox, no Sparkle, and security-scoped access for the terminal, Gradle, git and language servers.
- **Fix.** Pick the channel. For the App Store, a separate sandboxed target with Sparkle excluded, and a pass of every child-process feature under the sandbox. The engine already avoids `Process` (that lives in `SubprocessKit`, which the app links).

#### F-11 — CI runs three engine suites

- **Evidence (observed).** `.github/workflows/editor-ci.yml:77` runs `swift test --filter 'WorkbenchSaveTests|TextFileEncodingTests|CompletionAcceptSaveReparseTests'`. Java suites and the Umbra suite run separately (`Scripts/ci-java-tests.sh`, `Scripts/ci-umbra-tests.sh`). SwiftLint and `Scripts/perf-gate.py` are not in any workflow.
- **Why it matters.** The library suite is the net under typing, layout and Unicode. The bugs fixed in `1dda2a6d` lived there, and CI did not run those tests.
- **Fix.** Run the root suite on the same GUI runner the Umbra suite already uses. Shard it if the 15 minutes is too long for one job. Add `perf-gate.py` and SwiftLint.

### Low

#### F-02 — `NSTextInputClient` geometry is wrong

- **Evidence (observed).** `characterIndex(for:)` of a screen point on the character at offset 6 returned 11 (`probes-recheck.log`). The method converts the point from the window (`convert(_:from: nil)`), and the protocol passes screen coordinates (`TextInputView+NSTextInputClient.swift:60-62`). A point far outside the window returned 0, not `NSNotFound`. `attributedSubstring(forProposedRange:)` of `{2, 100}` on `"hello"` returned nil instead of `"llo"` (`:35-40`).
- **Why it matters.** Dictation, the input-method candidate window, the dictionary popover and some accessibility clients use these.
- **Fix.** Convert with `window.convertPoint(fromScreen:)` and then into the view. Return `NSNotFound` on a miss. Clamp the proposed range and write the clamped range through `actualRange`.

#### F-07 — A file in a read-only folder cannot be saved

- **Evidence (observed).** `readonly.dir.save: save failed: permissionDenied — 'You don't have permission to write the file there.'; original intact=true` (`probes-recheck.log`). `testSaveIntoReadOnlyDirectory` failed. The file mode would have allowed a write; the folder does not, so the temp file next to the destination cannot be created.
- **Why it matters.** The destination is safe, and the message is now specific. BBEdit offers a confirmed in-place write when the folder is not writable and the file is. There is no such fallback here.
- **Fix.** On `EACCES` from creating the temp file, if `access(W_OK)` succeeds on the file, offer an in-place write after confirmation. Autosave should keep refusing.

#### F-08 — No text drag and drop inside the editor

- **Evidence (observed, static).** No `NSDraggingSource`, `beginDraggingSession` or `registerForDraggedTypes` under `Sources/Penumbra/TextView`.
- **Fix.** Drag the selection (move, copy with Option) and accept drops of text and file paths, as `NSTextView` does.

#### F-10 — Line-number contrast is below WCAG AA

- **Evidence (observed).** `audit/scripts/contrast.py` on `ThemeCatalog.swift`, this pass (`contrast-recheck.log`):

  | Palette | Line numbers | Lowest syntax color that is text |
  | --- | --- | --- |
  | `defaultLightID` | 3.26:1 | type 4.59:1 |
  | `defaultDarkID` | 3.73:1 | comment 5.58:1 |
  | `hextech-dark` | 5.11:1 | comment 5.00:1 |

  Invisible-character marks are under 3:1 in every palette, which is acceptable for a decoration. Increase Contrast is not consulted.
- **Fix.** Move `lineNumber` to at least 4.5:1 in the light and default-dark palettes, and add a higher-contrast variant when `accessibilityDisplayShouldIncreaseContrast` is on.

#### Other low items

No system recents (`noteNewRecentDocumentURL` never called), no Quick Look, no command-line launcher, no plugin API, no per-command keybinding editor, no indentation guides. `Scripts/build-app.sh` uses `codesign --deep`, which Apple discourages.

The Umbra suite log committed with this revision (`test-umbra-full.log`) shows `SwiftModelTests.testRepositorySwiftFilesStayWithinTheSyntaxProblemCeiling` failing on `docs/audit/core-editor/evidence/block-comment-string-fixture.swift` and `bracket-navigation-fixture.swift`. Those two files are still in the tree (18 and 21 lines). The test was not re-run after `1dda2a6d` (section 6). The allowlist in the test is empty (`SwiftModelTests.swift:362`).

---

## 4. Benchmarks

### 4.1 Methodology

- **This pass, release.** `swift test -c release` of `audit/probes` (build 151 s, `recheck-release.log`). Two tests: the 10 MB undo, then `PerformanceProbes` with `AUDIT_CASE=one_line_1mb.json` and `AUDIT_WRAP=0`.
- **Probe harness** (`PerformanceProbes.swift`). A 900×700 `NSWindow` with line numbers, folding, minimap, method separators, sticky lines and Metal. Open is `WorkbenchDocument.load` plus `setState` and one committed frame. Typing is 120 keystrokes through `NSWindow.sendEvent`, timed until `layoutSubtreeIfNeeded` + `displayIfNeeded` + `CATransaction.flush` return. Scrolling is 240 steps of 30 pt, then 40 random jumps. The display was kept awake (`caffeinate -u -d -i -s`).
- **Earlier release runs** on the parent, before `1dda2a6d`, are cited only for paths that commit did not change (ordinary-file open, typing and scrolling). Logs: `perf-release-isolated.log`, `perf-release-isolated-java-nowrap.log`, `perf-release-json-nowrap.log`, `perfharness-release.log`.
- Measurements stop at the committed Core Animation transaction. Compositor and display latency are not included.

Fixtures (`audit/fixtures/generate.py`):

| File | Size | Lines | Notes |
| --- | --- | --- | --- |
| `large_10mb.java` | 10,486,510 B | 363,515 | Synthetic Java |
| `lines_100k.java` | 2,875,787 B | 100,000 | |
| `one_line_1mb.json` | 1,048,632 B | 1 | Minified JSON |
| `emoji_combining.txt` | 2,097,379 B | 8,765 | ZWJ, flags, skin tones, combining marks, Arabic, Hebrew, CJK |

### 4.2 Results

Target: typing under 16 ms; consistently over 50 ms is a problem. One display frame on this 120 Hz panel is 8.3 ms.

**Remeasured on this revision (release, wrap off):**

| Fixture | Open (load / first frame) | Typing p50 / p95 / max | Jump max | Verdict |
| --- | --- | --- | --- | --- |
| 1 MB one line | 5.5 ms / 92 ms | 42.4 / 43.2 / 43.8 ms | 1,216 ms | Typing over the 16 ms target. Jump stall. |
| 10 MB, replace all then undo | — | replace 1,974 ms, undo 11,738 ms, text identical | — | Main-thread freeze. |

The first-frame number is faster than the parent's 210 ms. The parent's run created the window cold; this one followed the undo test in the same process, so it is not a clean open measurement. Memory in this run (`before=185 MB`) is the same contamination. Use the parent's isolated figures for open and memory.

**Parent, isolated, wrap off (layout path unchanged by `1dda2a6d`):**

| Fixture | Open (load / first frame) | Typing p50 / p95 / max | Smooth scroll p95 / max | Jump p95 / max | Footprint |
| --- | --- | --- | --- | --- | --- |
| 10 MB Java | 51 / 219 ms | 5.85 / 8.37 / 11.53 ms | 9.6 / 10.5 ms | 18.0 / 18.2 ms | +58 MB |
| 100k lines | 17 / 198 ms | 6.63 / 10.55 / 14.33 ms | 9.8 / 13.7 ms | 17.4 / 18.2 ms | +51 MB |
| 2 MB emoji | 13 / 217 ms | 4.22 / 5.31 / 5.86 ms | 9.2 / 11.4 ms | 15.2 / 24.9 ms | +57 MB |
| 1 MB line, wrap on (parent) | 10 / 200 ms | 25.2 / 25.4 / 25.8 ms | 8.6 / 244 ms | 982 / 8,897 ms | +94 MB |

`PerfHarness` on the parent (`perfharness-release.log`): a middle keystroke in the 10 MB file was p50 0.46 ms for the edit alone (no window flush). `enter-session synthetic --lines 20000` was Enter median 1.7–2.7 ms with one line-index shift visit per Enter. Eager whole-file highlighting of the 10 MB file was 3.04 s and +634 MB; Umbra uses viewport parsing, not that path.

### 4.3 Builds and tests this pass

| Run | Result |
| --- | --- |
| Root unit tests for the fixes (`DetectedLineEndingsTests`, `DocumentWriterTests`, `EmacsKeyBindingTests`, `LSPLineNumberingTests`, `MultiCaretMarkedTextTests`, `ReplacementStringParserTests`, `TimedUndoManagerTests`, `VerticalCaretGraphemeTests`) | 99 executed, 0 failures, 1.9 s (`unit-recheck.log`). Build was incremental, 4.7 s. |
| Audit probes, debug, correctness (`EditingProbes`, `FileIOProbes`, `CrashProbes`, skipping the 10 MB undo) | 31 executed, 5 failures, 1 skipped. Four are current findings (F-01 setter, F-02 twice, F-07). The fifth was the LSP probe asserting the editor's row instead of `lspTextLocation`; re-run against the corrected probe, it passed (`probes-lsp-recheck.log`). |
| Audit probes, release, undo + 1 MB line | Both tests passed. The undo test "passes" because the text is restored; the time is the finding. |
| Full root suite, full Umbra suite, `xcodebuild` | Not run this pass. |

Disk-full probe skipped: `AUDIT_FULL_VOLUME` was not set.

---

## 5. Prioritized roadmap

### Quick wins (under a day each)

1. **F-01** Snap every selection, and every replace, to a grapheme boundary. The arrow-key helper already exists.
2. **F-02** Convert `characterIndex(for:)` from screen coordinates; clamp `attributedSubstring`.
3. **F-10** Raise the line-number colors to 4.5:1.
4. **F-04** Route rename and formatting through `cancellableRequest`.
5. **F-11** Exclude `docs/` from `SwiftModelTests`'s repository scan (or stop using `.swift` for fixtures), and add the root suite to CI.
6. **F-07** Confirmed in-place save when the file is writable and the folder is not.

### Medium (days to a couple of weeks)

1. **F-03** EditorConfig (`indent_style`, `indent_size`, `end_of_line`, `charset`, `insert_final_newline`, `trim_trailing_whitespace`).
2. **F-08** Text drag and drop.
3. A keybindings file, then a UI, for per-command rebinding.
4. System recents (`noteNewRecentDocumentURL`), Quick Look, an `umbra` command-line launcher.
5. Increase Contrast variants of the default themes.

### Architectural

1. **F-06** Bulk line-index rebuild, or a snapshot swap, for large undo and large paste.
2. **F-05** Viewport-bounded typesetting of very long lines, and a long-line mode that stops highlighting past N columns.
3. **F-09** Decide the distribution channel. For the App Store, a sandboxed target without Sparkle.
4. An extension point, if competing with VS Code, Nova or Zed on language support matters. Configurable LSP servers already cover part of it.

---

## 6. Unverified

| Item | Why |
| --- | --- |
| Disk-full save | `testSaveOnFullDisk` needs `AUDIT_FULL_VOLUME`. The code maps `ENOSPC` to `diskFull` and unlinks the temp on failure, which was not exercised. |
| Full root suite and full Umbra suite on `1dda2a6d` | The committed logs are from the parent (5,819 root tests, 0 failures; Umbra 3,637 tests, 1 failure). Re-running them is about 15 and 12 minutes. The 99 tests that cover this commit's edits passed. |
| `SwiftModelTests` still red | Not re-run. The two fixture files it failed on are unchanged. |
| Umbra GUI (status bar, the read-only prompt, Find panel) | No interactive app session. The status bar reads `textView.lineEndings`, which now matches the file. The prompt is `askToOverwriteReadOnlyFile`. Both are inferred for the window. |
| VoiceOver | No AX client was driven. The text input client and `TextInputView+Accessibility.swift` are present. |
| LSP with a live server | Cancellation and line numbers were checked in code and in unit tests. No sourcekit-lsp or tsserver process was started, so latency was not measured. |
| Click-to-corrupt on glyphs other than one ZWJ family | The 141-point sample at y = 8 stayed on boundaries. `closestIndex` still does not snap, so other fonts or scripts might differ. |
| Ordinary-file typing, scrolling and memory on this commit | Cited from parent runs. `1dda2a6d` did not change `LayoutManager`, `LineTypesetter` or the viewport parse. It did add Unicode-line-break bookkeeping inside `LineManager.insert`, which is a no-op until `lspLinePosition` has been called. |
| Code coverage | `--enable-code-coverage` was not run. |
| `xcodebuild` of `Umbra.xcodeproj` | Not run. CI uses SwiftPM (`editor-ci.yml`). |
| Notarization | `build-app.sh` notarizes only with Apple credentials, which were not available. |
| Typing latency to photons | Measurements stop at the Core Animation flush. |
| Whether the 0.25–3.5 s delay between closing one large window and opening the next (parent log `perf-release.log`, finding F-22 in the previous draft) still happens | Not remeasured. |

---

## Appendix — Project map

**Platforms and UI (observed).** Two SwiftPM packages. The root package (`Package.swift`, tools 6.0) targets macOS 14 and builds in Swift 6 language mode (`Package.swift:10`; vendored `PenumbraLuna` is Swift 5). `Umbra/Package.swift` targets macOS 26, also Swift 6, and depends on the root package by path. The editor is AppKit: `TextView` is a clip-view-backed scroll view and `TextInputView` implements `NSTextInputClient`. The app chrome is SwiftUI.

**Text engine (observed).** Penumbra is a fork of Runestone, ported from UIKit to AppKit.

- **Buffer.** `StringView` is a piece tree (`PieceTree.swift`) over a `MAP_PRIVATE` mmap of a private APFS clone, plus an add buffer, for file-backed documents. Small and untitled buffers use `NSMutableString` until 256 KB. The buffer is UTF-8. Public offsets are UTF-16. Tree-sitter is fed UTF-16.
- **Lines.** `LineManager` is a red-black tree (`PackedLineIndex`).
- **Layout.** Core Text (`LineTypesetter`), fragment cache, visible rows only.
- **Rendering.** Core Graphics, or a Metal glyph atlas. Umbra turns Metal on.

**Data flow.** Disk → `DocumentLoader` (BOM, then UTF-8, then `TextFileEncoding.guess`) → `TextViewState` (line index, detected line endings, tree-sitter per policy) → `TextView.setState`, which now copies `detectedLineEndings` onto `lineEndings` → layout of visible rows → draw. Edits go through `TextInputView.replaceText`. `PenumbraEditorAdapter` publishes a `Document` snapshot to `EditorIntelligence`. Save: `DocumentWriter` resolves a symlink, refuses a read-only file unless asked, writes a temp, fsyncs, renames, fsyncs the directory.

**Threading (observed).** `TextView` and `TextInputView` are main-actor. Parses run on background queues. LSP and indexing run in actors. `LSPRequestTransport` is the cancellation path for the requests listed in section 3.0.

**Languages (observed).** Tree-sitter packs in the root package: Bash, C, C++, Diff, GitIgnore, Go, HTTP, Java, Kotlin, Mermaid, Rust, SQL, Swift, TOML, plus GraphQL and Markdown. `PenumbraLanguages` adds CSS, HTML, JavaScript, JSON, Python, TypeScript, YAML. Semantic engines: Java (`JavaIntelligence`), Swift (swift-syntax), TypeScript, Spring. LSP for the servers in `Umbra/Sources/Umbra/LanguageServers`.

**Build and tests.** SwiftPM for the libraries and the app. `Scripts/build-app.sh` signs and notarizes. Tests: `Tests/PenumbraTests` and `Umbra/Tests/UmbraTests`. CI: `.github/workflows/editor-ci.yml` on an `xcode-27` runner.
