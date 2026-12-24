# Polish backlog

Umbra 1.7.11, reviewed at `deef0def`. Nothing here blocks a release. IR numbers refer to [REPORT.md](REPORT.md).

## Fix soon (P2)

| ID | Item | Effort |
|---|---|---|
| IR-04 | Agent chat shortcuts collide with folding and Surround With | Small |
| IR-05 | Local History never records deleted files | Small |
| IR-06 | A SQLite cancel can be lost and cannot be retried | Small |
| IR-07 | State that Umbra needs Apple silicon | Small |
| IR-08 | "Check for Updates…" may stay disabled (suspected, check on a Mac) | Small |

## Confirmed small defects (P3)

| Item | Where | Correction |
|---|---|---|
| IR-09: a failed save of an inspection profile is silent | `Inspections/IDEWorkspaceInspections.swift` 113, 126, 142 | Report the error |
| A failed write of the Local History index is silent | `LocalHistory/IDELocalHistoryStore.swift`, `rewriteIndex` | Log it and retry on the next event |
| ⌘B is documented as "Toggle sidebar"; it is ⌘0, and ⌘B opens the Markdown preview | `Umbra/README.md`, line 59 | Correct the table |
| Metal is called optional in one README and required in the other | `Umbra/README.md` 3 and 21; `README.md` | Make them agree |
| The heading "Intelligence (no LSP)" is out of date: Umbra can use language servers | `Umbra/README.md`, line 30 | Reword |
| One README asks for Xcode 27, the other for Xcode 26 | `Umbra/README.md` 195; `README.md` 69 | State the version the release job uses, 27 |
| `Umbra/CLAUDE.md` points to two plans that are not in the repository | `EXTERNAL_FILE_CHANGES_PLAN`, `HEX_EDITOR_PLAN` | Restore them or remove the links |

## Code nothing reaches

No caller was found for these in the app. Each needs a decision: connect it or delete it.

| Symbol | Note |
|---|---|
| `IDEWorkspace.copyCreateTable` | A finished "Copy CREATE TABLE" with no menu item. Worth connecting. |
| `IDEWorkspace.cancelGradleSync` | Redundant: the project console already offers cancel. Delete. |
| `IDEProfilerController.deleteRecentProfile` | |
| `IDEWorkspace.openTestResult` | |
| `IDEDatabasePendingEdits.removeInsertion` | |
| `IDEGitWorkspaceController.showChangesInEditor` | |
| `IDETabsController.closeOtherTabs`, `closeTabsToRight`, `closeAllTabs` | Called only by tests; the app uses the `requestClose…` versions. The tests should cover those. |

## Test quality

- `testRestoringADeletedFileBringsItBack` creates by hand the event the app never creates (IR-05).
- `testNoTwoCommandsShareAShortcutWithinAPreset` cannot see shortcuts written directly in menus (IR-04).
- `ACPV2Tests`, line 243, depends on a fixed 300 ms wait.
- Typing-cost, recovery and large-file tests failed now and then on CI in December. Check them once the app suite runs again.
- Run the live database tests somewhere on a schedule. They never run on CI today.

## Design preferences

These are opinions, not defects.

- Add documentation, a shortcut list and Report a Problem to the Help menu. It has only Find Action, Welcome and a GitHub link.
- Show a shortcut, or a hint, on the many Edit, Navigate and Code items that have none.
- The executables take 447 MB on disk, of which Umbra itself is 330 MB. Check for duplicated code between `UmbraACP` and `umbra-agent`, which are the same size.

## Measure before claiming

- Startup time, energy use, long chats, and opening and closing many windows.
- Any figure on a Mac slower than an M5 Max.
- Enter p95 with more than 15 samples.
- The over-budget Enter and scrolling results of 10 December, which were never explained.

## Already known

R-01 to R-09 in `docs/polish/09-REMAINING-ISSUES.md` remain open. I would raise R-01, the edit dropped during input-method composition, above the rest.
