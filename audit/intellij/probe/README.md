# Window probe

Phase 0 of the IntelliJ parity plan: drive the real Umbra window, not the libraries, so the rows that
`INTELLIJ_PARITY.md` lists as "Unverified" become measured or stay unverified for a stated reason.

```bash
python3 -I audit/intellij/probe/run_probe.py                    # Debug build: behaviour only
python3 -I audit/intellij/probe/run_probe.py --release          # Release build with the probe: timings count
python3 -I audit/intellij/probe/run_probe.py --no-build --scenario background-tab
```

`--release` builds into `Umbra/.build-audit` with `-Xswiftc -DUMBRA_AUDIT_PROBE`, so the shipped release
build is untouched. Logs and JSON reports go to `audit/intellij/logs/probe-*`.

## How it works

- `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift`, compiled only with `DEBUG` or `UMBRA_AUDIT_PROBE`.
  It reads a JSON script (`UMBRA_AUDIT_PROBE_SCRIPT`), runs each step on the main actor and writes a JSON
  report. It refuses to start unless `UMBRA_AUDIT_PROBE_ROOT`, `HOME`, `CFFIXED_USER_HOME` and
  `--session-dir` are inside one disposable folder and the executable is named `UmbraAuditProbe-…`.
- `run_probe.py` copies the fixture into that folder, launches a copy of the binary with a clean
  environment, collects the report, checks it, and deletes the folder and the defaults domain.
- Each scenario is a fresh launch on a fresh copy of the fixture.

## What a step does, and what it does not

| Step | Path taken | Not covered |
| --- | --- | --- |
| `type`, `typeTimed` | `TextView.insertText`, the path after the input method | key events, the input method, key repeat |
| `completion` | `insertText` of the trigger, then the controller's own `CompletionLatencyTrace` up to `panelDraw` | the window server putting the frame on screen |
| `action` | `TextView.perform(EditorActionID)`, what a keymap binding calls | the menu item and the shortcut |
| `rename` | `perform(.rename)` → controller → `IDEWorkspace.applyRefactoring`; the name prompt is answered by wrapping `onRequestRename` | the prompt sheet and the preview sheet |
| `undoRefactoring` | `IDEWorkspace.undoRefactoring`, the Edit menu's action | the menu item and ⌘Z |
| stall monitor | a thread posts to the main queue every 5 ms and times the round trip; gaps of 50 ms or more are recorded with the running step | a slow frame that never blocks the queue |

## Findings so far (Debug build, so only behaviour is reported)

1. **Go to definition does nothing with the caret right after an identifier** (`widget|;`, and `apply|/*…*/(`).
   Inside the identifier it moves in about 50 ms. IntelliJ resolves both.
2. **Undoing a refactoring leaves an open background tab renamed.** When a refactoring edits a file that is
   open in a pane but not showing, `openBufferText` sees an empty model text and the transaction falls back
   to the file on disk. Undo then reports success and the tab stays renamed and dirty (scenario
   `background-tab`, A). If the tab is selected before the undo, the undo is refused (B). Not yet traced
   past reading `sourceText(for:)` and `IDEWorkspace.perform(_:)`.

Rename, one undo and the closed files and the open buffer: restored byte for byte when no background tab is
involved (scenario `main`).

## Not yet driven

Search Everywhere, recent files, the gutter Run control, clickable build errors, inline values and the debug
tool window. Each needs a hook into UI that has no scriptable entry point yet; none is stubbed here.
