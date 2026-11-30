# Full-app recovery verification

Objective: verify dirty-buffer recovery after an abrupt termination, external changes, conflict handling, interrupted writes, permission failure and a full disk, in the real application, without touching user data.

**Result (2026-11-29, final run 21:13–21:15):** `Scripts/recovery-harness.sh` passed 27 of 27 checks against the Debug app built from revision `8be724cd` plus the working tree (binary SHA-256 prefix `28eba2e843c9d879`). [Harness log](evidence/full-app-recovery/harness.log), per-launch reports `evidence/full-app-recovery/*.json`, [app output](evidence/full-app-recovery/app-stdout.log).

## What was fixed

Before: a dirty file-backed buffer (the default for ordinary text files) restored as the disk text, and session writes swallowed errors ([probe](evidence/app-workspace-recovery-probe.swift), [log](evidence/app-workspace-recovery-probe.log), [write probe](evidence/session-write-failure-probe.swift)).

- **Recovery journal** (`Umbra/Sources/Umbra/Recovery/`). Each window copies every dirty text buffer, file-backed or untitled, to `<session dir>/Recovery/<window id>/` one idle second after typing. The copy is a piece-tree snapshot taken on the main actor, and building the string, hashing and writing all happen off it. Buffers over 4M UTF-16 units are copied at most every 10 s; over 32M units they are not copied, and the user is told once. Each entry is a UTF-8 body plus a manifest (URL, encoding, selection, the disk snapshot the buffer last matched, size and SHA-256). The body is written first, then the manifest is replaced atomically, then the old body is deleted. A body without a manifest is removed when the folder is read; a copy whose hash does not match is refused and left on disk.
- **Restore.** After the session's tabs reload from disk, each copy goes back into its tab. A file-backed tab stays file-backed, and the file keeps its encoding. A copy with no tab opens as a new tab; the launch's first window also takes copies from windows that have no stored session. The disk snapshot recorded with the edits becomes the external-change baseline, so a file that changed or was deleted since then gets the Reload · Keep Mine · Compare (or deleted) banner. The original file is never written.
- **Cleanup.** A copy is removed once its buffer is no longer dirty (saved, reverted, reloaded, closed). The window's folder is removed after a confirmed quit or a confirmed window close. A crash or kill leaves it.
- **Failure reporting.** A failed recovery write posts one error notification per run of failures ("Umbra couldn't back up unsaved changes", with the reason: permission or a full disk) and keeps the last valid copy; a later success says so. Session writes (`IDESessionFiles`) now throw `IDESessionWriteError`, and `IDESessionWriteReporter` posts once per run of failures; `app.json` is retried. After each successful recovery pass the window also saves its session, so the tabs the copies belong to are on disk too. Without this, the first harness run showed every relaunch bringing copies back as new tabs: no session had been written before the kill.

## Harness and isolation

`Scripts/recovery-harness.sh` builds the Debug app, copies the binary to `UmbraRecoveryHarness-<random>` next to it, and creates a root with `mktemp -d /tmp/umbra-recovery-harness.XXXXXX`. Every launch runs under `env -i` with:

- `HOME` and `CFFIXED_USER_HOME` set to `<root>/home`. Application Support, Caches, trust files and local history resolve there; each report records the paths it saw.
- `--session-dir <root>/session-N`, which holds the session and recovery files. Normal session persistence is on (`isSessionPersistenceEnabled: true` in every report). `--acp-ui-test` is not used.
- The renamed binary, which gets its own `UserDefaults` domain (an unbundled executable's domain is its process name). Changing `HOME` alone does not isolate preferences: a probe showed `cfprefsd` still writes under the real `~/Library/Preferences`. So this domain's plist does land in the real Preferences folder, under the harness name only. The script deletes it (`defaults delete`), and after the run there were no `UmbraRecoveryHarness*` domains left.
- `TMPDIR` set to `<root>/tmp`.

`IDERecoveryHarness` (DEBUG only, `UMBRA_RECOVERY_HARNESS_STEP`) refuses to start unless every one of those points inside the root (`IDERecoveryHarnessIsolationTests`). It edits through `TextView.insertText`, the text-input path a keystroke takes after the input method, and writes JSON reports. The script ends each process with `kill -9`. Cleanup only removes a root matching `/private/tmp/umbra-recovery-harness.?*`, plus the binary copy.

## Scenarios and outcomes (final run)

1. **Kill before save, relaunch.** Edited `sample.txt` (file-backed) to `edited ünï 👩🏽‍💻`, edited `latin.txt` (ISO Latin 1), and typed into an untitled buffer. All three were dirty and their copies were on disk before SIGKILL; `sample.txt` on disk was still `before`. After relaunch: all three restored into their stored tabs with the exact text, the `[2,3]` selection, and the non-UTF-8 encoding; nothing invalid; a "Recovered unsaved changes in 3 files" notification; the file on disk still unchanged.
2. **External change while Umbra was not running.** `sample.txt` was rewritten to `theirs` before relaunch. Result: conflict detected, the buffer keeps the edits, the banner shows `changedOnDisk`, and the disk keeps `theirs`. Both versions are preserved. Reload and Keep Mine are covered by `IDERecoveryWorkspaceTests`.
3. **Unwritable folders.** The recovery and session folders were made read-only three seconds into the launch, then `latin.txt` was edited. Result: an error notification with the permission reason; the buffer holds the new edit; after the kill the three copies verify (size and hash) and still hold the pre-failure text. Relaunching with the folders writable again restores that last valid copy. The edit made while the folders were unwritable is lost, which is what the notification warned of.
4. **Disk full.** The session folder was on a 2 MB HFS+ image filled to 0 free blocks (`df` in the log). Result: error notification "The disk is full."
5. **Kills during recovery writes.** Eight launches each edited a 4 MB file-backed buffer and were killed 2.5–4.9 s in, around its first copy. The surviving copy verifies (1 valid, 0 invalid), and a relaunch restores an edited state with nothing invalid.

## Limitations

- **Input.** Edits are applied with `TextView.insertText` (and `selectedRange`), not synthesized key events. System Events UI scripting is disabled here (`UI elements enabled` → `false`), and the process is not trusted for accessibility (`AXIsProcessTrusted` → `false`). The text then goes through the same delegate, dirty-marking, journal and session paths as typing.
- **Session-write failure in the full app.** In scenario 3 the recovery write failed first, so no session write was attempted. The session-write error path is verified by component tests only: `IDESessionWriteFailureTests` covers an unwritable folder, a parent that can't be created, out-of-space classification, the reporter's once-per-run behaviour and the `app.json` retry.
- **Copy interval.** Recovery copies follow typing by about one second (ten seconds for buffers over 4M units). A kill inside that window loses the edits since the last copy.
- **Crash observed during the run.** In an earlier run, two of eight rapid relaunches crashed by themselves with SIGBUS inside CoreGraphics while AppKit drew an SF Symbol image (`NSSymbolImageRep draw` → `RGBAf16_mark_inner`). The crash reports are in `~/Library/Logs/DiagnosticReports/UmbraRecoveryHarness-*.ips`. No recovery code was on the stack, and the final run had none; the crash is recorded, not explained.
- **Not covered.** A process outliving its window and multi-window kills (only one window per launch was exercised), and Release builds.

## Reproduce

```bash
caffeinate -u -d -i -s Scripts/recovery-harness.sh            # writes docs/audit/core-editor/evidence/full-app-recovery/
caffeinate -u -d -i -s swift test --package-path Umbra --filter 'IDERecovery|IDESessionWriteFailureTests|IDESessionFilesTests'
```
