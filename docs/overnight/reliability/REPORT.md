# Reliability and failure recovery

- **Starting commit:** `deef0de`
- **Branch:** `claude/project-thread-jnnlom` (local commits only, nothing pushed)
- **Scope:** document persistence, workspace recovery, failure handling, cancellation, service lifecycle.
- **State:** finished. Nothing here has been built with Xcode or run on a Mac. Read "What was and was not verified" before merging.

## Summary

The first priority was anything that can lose unsaved work. Nearly all of the saving findings (L, U) could, and so could the cancelled Git updates (G1 to G4) and the AI prompt stash (P3). The rest are hangs, wrong success states, stale results and settings files that were silently replaced.

Most of the losses had one cause: a check and the action it protects were separated by an `await`, and something changed in between.

## Findings, causes and fixes

"Test" says how the failure is covered. *Ran* means that the test ran on Linux against the real source file (see the harness note). *Not run* means that it is written but needs a Mac.

### Saving and opening documents

| ID | Failure | Root cause | Fix | Test |
|---|---|---|---|---|
| L1 | After a save the buffer could point into another program's bytes, showing or saving corrupt text | The piece tree was mapped from the destination after the rename | The mapping is cloned from the staged file before it is published | Writer ran; its use in `TextView` not run |
| L2 | A restored session forgot a file's encoding, and the next save converted it to UTF-8. A file that could not be read came back as an empty tab, and saving that tab erased the file | The splice after a restore dropped the encoding; an unreadable file kept an empty buffer | The encoding is kept; an unreadable tab is `isContentUnavailable` and refuses to save over its file | Ran |
| L3 | Two overlapping saves could leave the older text on disk and mark the tab clean; a rename during a save was undone | No ordering between saves; the URL was assigned after the write | One save at a time per document; the rename is kept | Ran |
| L4 | A file with a name near 255 bytes could be opened but never saved | The staged name was longer than the limit | The staged name is cut | Ran |
| L5 | A reused temporary tab saved the new file in the previous file's encoding | The slot kept the old encoding | The slot takes the new file's | Ran |
| U1 | A change made by another program between the conflict check and the write was overwritten | On-save actions and the write ran after the check | The disk is compared again on the writer's thread just before the replacement; if it differs, nothing is written and the save starts over (three times, then the conflict banner) | Ran |
| U2 | An external change that landed just after a save or load was taken for Umbra's own and overwritten later | The baseline was read after the fact | The baseline must match what was written or loaded | Ran |
| U3 | Text typed while a file was being reloaded was replaced | Edits were checked before the read, not after | Automatic reloads check again, then show the banner | Ran |
| U4 | A file that turned binary emptied its tab | The reload installed whatever came back | The reload throws and the banner is shown | Ran |
| U5 | A tab edited again while a later tab was being saved or asked about closed with those edits lost | Each document was visited once | Closing goes on until every tab is saved or given up | Ran |
| U6 | Opening a file again in a split, or after saving it from an untitled tab, made a second buffer; saving both dropped one's text | Only file-backed buffers were found again | One file has one buffer | Not run |
| U7 | `:e newfile` replaced a file created meanwhile | The name was not checked at save time | A name nobody was asked about must still be free | Ran |
| U8 | One undecodable window dropped every window, and the next save replaced `windows.json`, which can hold the only copy of an untitled tab | All-or-nothing decoding, and "cannot read" treated as "empty" | Windows decode one by one, a damaged file is kept as `windows.damaged.json`, an unreadable one is not replaced | Ran |
| U9 | A failed case-only rename left the file under a hidden name; Cancel on a new item deleted it after something had been written to it; Rename in a tab accepted a slash | Missing rollback and checks | Rollback, emptiness check, shared rename path | Ran, except the rollback, which has no test |
| U10 | A refactoring's delete closed unsaved tabs before knowing that the file could be trashed | Order | Trash first | Not run |
| U11 | Opening another folder in a window offered only to discard; repeated clicks on the close button started a second round of saves | Different code path; no guard | Same question as Close Folder; one round at a time | Not run |

### Language servers, Git

| ID | Failure | Fix | Test |
|---|---|---|---|
| S1 | A server turned off, restarted, or left behind by a project switch while its launch waited started anyway: the wrong project's server, or a second process nothing stopped | Each launch checks after every wait that it is still the newest | Ran |
| S2 | A server that never answered `initialize` took completion and hover away from the native tier | The native tier stays until the server answers | Ran |
| S3 | Files opened while a server started kept diagnostics made without it | They are checked again | Ran |
| G1 | Cancelling an update during the merge killed git between the autostash and its return: the edits were in neither the working tree nor the stash list | An update fetches first; only that part can be cancelled | Ran |
| G2 | A cancelled smart checkout did not put the changes back | The restore runs even when cancelled | Ran |
| G3 | The restore popped the newest stash, which could be someone else's | It pops its own, by commit | Ran |
| G4 | A restore that failed was silent | The error names the stash that holds the changes | Ran |
| G5 | A merge stopped on conflicts was reported as merged | The message says that it stopped and where the changes are | Model ran, message not run |
| G6 | A cancelled clone's late result opened its folder or cleared the next clone's state | Late results are ignored | No test |

### Databases and terminal

| ID | Failure | Fix | Test |
|---|---|---|---|
| D1 | After PostgreSQL or MySQL dropped the connection, the next statement never ended (IR-01 in the independent review) | Sessions watch the socket; the statement ends with `connectionLost` | Ran, live servers |
| D2 | The open transaction was still reported as open, so quit and disconnect were refused | It becomes `.lost`; the app detaches the session and the next run connects again | Session ran, app not run |
| D3 | A cancel that could not reach the server waited forever | After 5 seconds the connection is dropped | Ran, live servers |
| D4 | A cancelled submit was reported as an edit conflict | It is undone and reported as cancelled | Ran, live servers |
| D5 | A failed MySQL statement was treated as ending the transaction | Only a deadlock does | Ran, live servers |
| D6 | A SQLite cancel or close before the first step was lost (IR-06) | It is kept until the step | Ran |
| T1 | Pasting into a program that had stopped reading froze the window | Input is queued and written when there is room | Ran (port) |
| T2, T3 | A closed descriptor or a reaped pid could be reused by the time it was written to or killed | Both are forgotten first | By inspection |

A COMMIT cut short by a lost connection now says that nobody knows whether it happened, instead of claiming either result.

### Settings files

| ID | Failure | Fix | Test |
|---|---|---|---|
| P1 | A damaged `run-configurations.json` read as empty, and the next Run erased every project's configurations | The damaged file is moved to `<name>.damaged.json` first | Ran |
| P2 | The same for AI schedules, saved photo looks, the prompt stash and the worktree list | The same | Stash ran; schedules not run; looks and worktrees have no test |
| P3 | A draft stashed in one window was erased by stashing in another window of the project | Each change starts from the file | Ran |

### Found by reviewing these changes

The first version of U7 also refused a replacement the user had just confirmed in the save panel, so the panel came back for ever. Fixed in `b0052ff`, with a test that failed before.

### Read, no change needed

AI streaming and cancellation, conversation persistence, AI edits over unsaved buffers, the run session, the Gradle, Maven, npm and SwiftPM runners' project-switch guards, multibuffer saving, the debug adapter's timeouts, the SwiftUI preview host, permission files, Local History, and the trust and JDK stores (they fail safe). This was reading, not testing.

## What was and was not verified

**No Mac was available.** The code was compiled with Swift 6.3.1 on Linux, in small packages that link the real source files against stand-ins for AppKit and other Apple frameworks. A pass there says that the logic is right, not that the app builds or behaves.

| Tests (Linux) | Starting code | Now |
|---|---|---|
| `SaveReliabilityTests` | see below | 10 pass |
| `SaveRaceTests` (without the 2 one-buffer tests) | see below | 11 pass |
| `IDESessionFilesTests` / `IDESessionWriteFailureTests`, as a normal user | | 33 / 5 pass |
| `IDEFileOperationsSafetyTests` | | 4 pass |
| `IDELanguageServerHostTests` | 4 new ones fail | 13 pass |
| Git suites, filtered / `GitInterruptionTests` | 5 new ones fail | 67 pass in all |
| `LiveConnectionLossTests` on PostgreSQL 16 and MariaDB 10.11 | all fail or hang | 9 pass |
| Terminal process tests (port) | caller blocked 60.6 s and 2.9 s | new tests pass |
| Damaged run configurations | fails | passes |
| Prompt stash | 2 new ones fail | 4 pass |

The save tests use calls that the starting code does not have, so they cannot be compiled against it. Instead each fix was taken out on its own and the tests run again: L2 (both parts), L3, L4, L5, U1, U2 (both parts), U3, U4, U5 and U7 each made at least one test fail. L1 did not, because the line in `TextView` that uses the mapping is replaced by a stand-in here; the writer's side of it has its own test.

Failures left in those runs, all present in the starting code:
- 10 issues in the wider DatabaseKit run of 184 tests: MariaDB is not MySQL 8, PostGIS is missing, the database name differs, one range-position test, and one that needs a user other than root. That run was made before the last edit to the commit-unconfirmed error; the loss tests were run again after it.
- 2 terminal tests that expect zsh, because the port uses bash.

**Never compiled, only parsed:** `TextView`, `IDEDatabaseSupport`, `IDEGitStatus` and its extensions, `IDEGitCloneModel`, `IDEWorkspace+DocumentOpening`, `+ProjectOpening`, `+SessionHost`, `+LargeFiles`, `IDERootView`, `IDEAgentSchedule`, `PhotoLookStore`, `IDEAgentWorktreeStore`. Expect that a type error is possible here.

**Not run at all:** the full root and Umbra suites, MongoDB suites, MySQL 8, the UI tests, PerfHarness, the thread sanitizer.

## Before and after

- Terminal, pasting into a program that does not read: the caller was blocked for 60.6 s (until the program ended); now the test finishes in 0.2 s.
- Lost database connection: the next statement never returned; now it ends when the socket closes.
- Saving costs more: the destination and the staged file are each hashed once more, off the main thread. Not measured. No typing, layout or scrolling path was changed.

## On a Mac, first

1. Build Umbra, then `caffeinate -u -d -i -s swift test` and the same with `--package-path Umbra`.
2. Paste a large text into `sleep 100` in the terminal, then close the tab.
3. Edit a file, change it from a terminal while saving, and check the conflict question.
4. Quit with several unsaved tabs, one untitled, and reopen.
5. Stop a PostgreSQL server with a transaction open, run a statement, then quit.

## Remaining issues

- `openDocument`: two files opened quickly can finish out of order, and the slower one takes the focus.
- Renaming a file while its conflict banner is up loses the banner and the baseline.
- A tab whose edits were given up at a confirmed quit can come back marked modified.
- One undecodable tab costs its whole window entry. The copy is kept.
- A workspace-wide edit that fails half way is reported, not rolled back.
- Quitting Umbra during a merge still ends git.
- A database connection lost while idle shows only at the next action. MongoDB connection loss was not tested, and MongoDB batches are not rolled back across documents.
- An on-disk change between the last check and the rename itself (microseconds) can still be overwritten; macOS offers no conditional rename.

## For other owners

- **CI:** `editor-ci.yml` line 163 skips `closingWhileAnInterruptIsInFlightNeverTouchesAFreedHandle`. The race it hid is D6. It passed in every run here, so the skip can go once it passes on a Mac.
- **Independent review:** IR-01 and IR-06 are fixed on this branch.
- **Product experience:** new texts to review in `IDEDatabaseSupport` (banners), `DatabaseError`, `DocumentWriteError.contentNotLoaded`, `GitRepository+Stash` and `IDESessionStore`.
- **Performance:** measure saving a file of 100 MB or more. `DiskSnapshot` hashes files fully up to its limit.
- **Regression prevention:** `LiveConnectionLossTests` needs disposable servers, like the other live suites.

## Integration risks

- `TextView.write`, `WorkbenchDocument.save` and `reloadFileBackedDocuments` have new defaulted parameters. Existing callers compile; code that stores them as function values may not.
- `confirmOverwriteIfDiskChanged` is now `overwriteCheck`, and `reloadDocumentFromDisk` returns whether it replaced the buffer. A branch that calls the old name will not build.
- Conflicts are likely in `IDEWorkspace+Saving`, `IDEWorkspace+DocumentOpening`, `IDEDatabaseSupport`, `IDERootView` and `IDEGitStatus`. The awaits and checks there are in a deliberate order: keep it when merging.
- `git pull` is now a fetch followed by a merge or rebase, so hooks and messages are those of the two commands.

## Commits

| Commit | Title |
|---|---|
| `8f53fcf` | Re-base a saved buffer on the staged file, not on whatever is on disk |
| `2e76240` | Keep encoding, edits and renames through restores and overlapping saves |
| `ba1faea` | Save closing files until they are really saved |
| `b12856b` | Never write over, or reload past, a change that lands mid-operation |
| `2dc67d5` | Take the new file's encoding when a temporary tab is reused |
| `0888e22` | Keep damaged session files and the windows that still decode |
| `6a83648` | Do not strand or drop files when a rename or delete fails half way |
| `46e0aa0` | Stop overtaken language-server launches and keep the native tier until the server answers |
| `9939590` | Put uncommitted changes back when a Git update or smart checkout is cut short |
| `8ea4c38` | Ignore a cancelled clone's late result |
| `89b7d92` | End database statements when the connection is gone |
| `50a6054` | Let go of a database connection that ended |
| `ba19bed` | Never block the window on terminal input |
| `6421a6a` | Keep a damaged run configuration, schedule or look file |
| `e60c79e` | Keep drafts stashed in another window, and damaged stash and worktree lists |
| `b0052ff` | Let a new file replace one the save panel asked about |

## Files modified

- `Packages/DatabaseKit/CLAUDE.md`
- `Packages/DatabaseKit/Sources/DatabaseKit/AbandonableWait.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/DatabaseConnection.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/MySQL/MySQLSession.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/Postgres/PostgresSession.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/SQLEditing.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/SQLSession.swift`
- `Packages/DatabaseKit/Sources/DatabaseKit/SQLite/SQLiteSession.swift`
- `Packages/DatabaseKit/Tests/DatabaseKitTests/LiveConnectionLossTests.swift`
- `Packages/DatabaseKit/Tests/DatabaseKitTests/SQLiteSessionTests.swift`
- `Packages/GitIntelligence/Sources/GitIntelligence/GitRepository+Remotes.swift`
- `Packages/GitIntelligence/Sources/GitIntelligence/GitRepository+Stash.swift`
- `Packages/GitIntelligence/Sources/GitIntelligence/Models/GitRemoteModels.swift`
- `Sources/JavaIntelligence/Launch/JavaRunConfiguration.swift`
- `Sources/Penumbra/Library/DocumentWriter.swift`
- `Sources/Penumbra/TextView/Core/TextView.swift`
- `Sources/Penumbra/Workbench/CLAUDE.md`
- `Sources/Penumbra/Workbench/EditorPane.swift`
- `Sources/Penumbra/Workbench/EditorWorkbench.swift`
- `Sources/Penumbra/Workbench/WorkbenchDocument.swift`
- `Tests/PenumbraTests/GitInterruptionTests.swift`
- `Tests/PenumbraTests/JavaIntelligence/JavaRunConfigurationListTests.swift`
- `Tests/PenumbraTests/SaveReliabilityTests.swift`
- `Umbra/CLAUDE.md`
- `Umbra/Sources/Umbra/Agent/Composer/IDEAgentPromptStash.swift`
- `Umbra/Sources/Umbra/Agent/IDEAgentWorktreeStore.swift`
- `Umbra/Sources/Umbra/Agent/Schedules/IDEAgentSchedule.swift`
- `Umbra/Sources/Umbra/App/IDESessionStore.swift`
- `Umbra/Sources/Umbra/Database/CLAUDE.md`
- `Umbra/Sources/Umbra/Database/IDEDatabaseSupport.swift`
- `Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift`
- `Umbra/Sources/Umbra/Explorer/IDEWorkspace+ExplorerOperations.swift`
- `Umbra/Sources/Umbra/FileWatching/DiskSnapshot.swift`
- `Umbra/Sources/Umbra/FileWatching/IDEOpenDocumentDiskSync.swift`
- `Umbra/Sources/Umbra/FileWatching/IDEWorkspace+ExternalChanges.swift`
- `Umbra/Sources/Umbra/Git/CLAUDE.md`
- `Umbra/Sources/Umbra/Git/IDEGitCloneModel.swift`
- `Umbra/Sources/Umbra/Git/IDEGitStatus+Operations.swift`
- `Umbra/Sources/Umbra/Git/IDEGitStatus.swift`
- `Umbra/Sources/Umbra/Git/IDEWorkspace+GitActions.swift`
- `Umbra/Sources/Umbra/HexEditor/IDEWorkspace+Hex.swift`
- `Umbra/Sources/Umbra/LanguageServers/IDELanguageServerHost.swift`
- `Umbra/Sources/Umbra/PhotoEditor/PhotoLookStore.swift`
- `Umbra/Sources/Umbra/Recovery/IDEWorkspace+Recovery.swift`
- `Umbra/Sources/Umbra/Saving/CLAUDE.md`
- `Umbra/Sources/Umbra/Saving/IDESaveCommitCheck.swift`
- `Umbra/Sources/Umbra/Saving/IDEStoreFile.swift`
- `Umbra/Sources/Umbra/Saving/IDEWorkspace+Closing.swift`
- `Umbra/Sources/Umbra/Saving/IDEWorkspace+Saving.swift`
- `Umbra/Sources/Umbra/Terminal/GhosttyPtyProcess.swift`
- `Umbra/Sources/Umbra/Workspace/IDERootView.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+DocumentOpening.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+LargeFiles.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+ProjectOpening.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+SessionHost.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspaceEditApplier.swift`
- `Umbra/Tests/UmbraTests/GhosttyPtyProcessTests.swift`
- `Umbra/Tests/UmbraTests/IDEAgentScheduleTests.swift`
- `Umbra/Tests/UmbraTests/IDEAgentStashAndPreviewTests.swift`
- `Umbra/Tests/UmbraTests/IDEFileOperationsSafetyTests.swift`
- `Umbra/Tests/UmbraTests/IDELanguageServerHostTests.swift`
- `Umbra/Tests/UmbraTests/IDESessionFilesTests.swift`
- `Umbra/Tests/UmbraTests/SaveRaceTests.swift`
