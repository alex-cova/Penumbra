# Independent release review of Umbra 1.7.11

Date: 2026-12-24. Reviewer: Claude, in the "Judge Umbra's release readiness" thread.

## Recommendation

**Do not sell this build, and do not present it as a replacement for an IDE yet.** It is good enough for a limited beta with people who know it is one.

Three things block a commercial release ([RELEASE-BLOCKERS.md](RELEASE-BLOCKERS.md)):

1. When a PostgreSQL server drops the connection, the next statement never finishes, Cancel does nothing, and the app then refuses to disconnect, close the window or quit. The hang was reproduced against a real server; the refusals follow from the source.
2. GitHub sign-in, which the site's source advertises, is switched off in the published 1.7.11 app.
3. Releases ship from a red build. The app's own test suite crashes on CI after 43 of roughly 4,200 cases, and nothing stops a tag from being published.

The three fixes are small to medium. After them, the release still needs someone to use the signed app on a Mac: nothing here was checked in a running window.

The rest of the product is in better shape than those three suggest. I found no mock services, no sample data and no dead settings in the shipped paths. Crash recovery and saving read as careful work.

## Scope and method

| | |
|---|---|
| Starting commit | `deef0defe2b7540b5e38482fb518d9c0cf3ab6c7` (`main`, version 1.7.11; the released code is `15791abb`) |
| Branch | `overnight/10-independent-review`, documents only |
| Assigned scope | Read-only judgement of release readiness. Production source was not changed. |

What I could do from Linux: read source, read CI logs, download and inspect the published 1.7.11 zip, and compile parts of the database package and run them against PostgreSQL 16.

What I could not do: build, launch or look at Umbra. There was no Mac. Each finding says how it was established:

- **Reproduced**: I ran the code and saw it.
- **Confirmed in source** or **in the shipped app**: read directly, with no step left to guess except where stated.
- **Suspected**: needs a Mac to settle.

Severity: P0 loses data or makes the app unusable for most people. P1 blocks a commercial release. P2 should be fixed soon after. P3 is polish. No P0 was found.

## Findings at a glance

| ID | Severity | Finding | Status | Effort |
|---|---|---|---|---|
| IR-01 | P1 | A dropped PostgreSQL connection hangs the next statement and traps the user in the app | Hang reproduced; refusal to quit confirmed in source | Medium |
| IR-02 | P1 | GitHub features are dead ends in the released app | Confirmed in the shipped app | Small |
| IR-03 | P1 | CI has been red since 24 November and releases are not gated on it | Confirmed in CI logs | Small to medium |
| IR-04 | P2 | Agent chat shortcuts collide with editor shortcuts | Collision confirmed in source; which one wins not seen | Small |
| IR-05 | P2 | Local History never records a deleted file | Confirmed in source | Small |
| IR-06 | P2 | Cancelling a SQLite query can be lost, and cannot be retried | Interrupt behaviour reproduced in SQLite; app path confirmed in source | Small |
| IR-07 | P2 | The site's source says "Requires macOS 26" but the app is Apple silicon only | Confirmed in the shipped app | Small |
| IR-08 | P2 | "Check for Updates…" may stay disabled after launch | Suspected | Small |
| IR-09 | P3 | A failed save of a project inspection profile is silent | Confirmed in source | Small |

Smaller items are in [POLISH-BACKLOG.md](POLISH-BACKLOG.md).

---

## IR-01. A dropped PostgreSQL connection hangs the next statement and traps the user (P1)

**Where.** `Packages/DatabaseKit/Sources/DatabaseKit/Postgres/PostgresSession.swift`: `execute`, `simple`, `commit`, `rollback`, `cancelRunning`. `Umbra/Sources/Umbra/Database/IDEDatabaseSupport.swift`: `closeBlocker` (line 1061), `refuseDisconnecting` (1072), `performTransaction`, `cancelRunning` (1718). `Umbra/Sources/Umbra/App/IDEAppDelegate.swift`: `applicationShouldTerminate` (92). `Umbra/Sources/Umbra/Workspace/IDERootView.swift`: `windowShouldClose` (1014).

**Steps.**
1. Connect to a PostgreSQL source and run a query.
2. End the connection from the server side: restart the server, let an idle timeout expire, or run `SELECT pg_terminate_backend(<pid>)` from another client.
3. Run any statement, then press Cancel. Try Disconnect, closing the window, and Quit.

**Evidence.** I compiled the repository's unmodified `PostgresSession.swift` with the repository's pinned driver versions and ran it against PostgreSQL 16 ([output](evidence/postgres-lost-connection-output.txt), [probe](evidence/postgres-lost-connection-probe.swift.txt)).

| Situation | Result |
|---|---|
| Idle connection ended by the server, then `SELECT 1` | Still waiting after 15 s |
| The same, then Cancel | Cancel returns in 4 ms; it has nothing to stop on the server |
| Connection ended during a statement | That statement fails properly; the **next** one is still waiting after 15 s |
| Connection ended with a transaction open, then Rollback | Still waiting after 15 s, and the session still reports an open transaction |
| Network goes silent during `pg_sleep(3)`, then Cancel | Cancel gives up after 10 s; the statement is still waiting after 42 s |
| `close()` in the server-ended cases | Returns at once |

The app layer turns the hang into a trap. While a statement is running, `closeBlocker` returns "Wait for the running database operation or cancel it first." Quit returns `.terminateCancel`, the window refuses to close, and Disconnect is refused, so the one call that would clean up (`close()`) is never reached. `cancelRunning()` sets `isCancelling`, which makes every later Cancel a no-op. An open transaction blocks in the same way even when nothing is running.

**Root cause.** The session never notices that its connection has closed. `TransactionState.lost` exists for this case, but only `close()` sets it. There is no statement timeout or keepalive for PostgreSQL or MySQL, and the quit guard has no override.

**Limits.** The hang was observed on Linux; the driver is the same on macOS but I did not run it there. The refusals to quit were read, not seen. MySQL has the same session design and was not tested.

**User impact.** This is ordinary for anyone who leaves a console open over lunch. The only way out is Force Quit. Recovery copies should protect unsaved editors, but the user does not know that.

**Fix.**
1. Watch the connection's close event. Fail the running statement, mark an open transaction `.lost`, and mark the source disconnected with a Reconnect action.
2. Check for a closed connection before each statement and throw `notConnected`.
3. If Cancel has not worked after a few seconds, close the session.
4. Make quit and close offer "Disconnect and Quit" instead of only refusing.

**Effort.** Medium, two to four days including MySQL.

**Regression test.** End the backend with `pg_terminate_backend`, then require the next `execute` to throw within two seconds and `transaction` to be `.lost`. For the app, use a fake session whose cancel never completes, and require Quit to offer a way out.

## IR-02. GitHub features are dead ends in the released app (P1)

**Where.** `.github/workflows/release-app.yml`, step "Build, sign, and notarize" (line 71). `Scripts/build-app.sh` (104 to 113). `Umbra/Sources/Umbra/GitHub/IDEGitHubAccounts.swift`: `shared` (12 to 21).

**Steps.** Install the published 1.7.11 and choose File ▸ Clone from GitHub…, or open Settings ▸ GitHub.

**Evidence.** The build script writes the GitHub client ID into `Info.plist` only when `UMBRA_GITHUB_CLIENT_ID` is set, and otherwise removes the key. The release workflow passes four signing secrets and never this one. In the 1.7.11 zip I downloaded, `Info.plist` has neither `UmbraGitHubClientID` nor `UmbraGitHubAppSlug`. The service is then nil, and the source answers "GitHub sign-in is not available in this copy of Umbra." I did not look at the screen itself.

`docs/github/PROGRESS.md` says these values must be configured, so the step was known and missed. The site's source (`umbraweb/app/page.tsx`, line 60) advertises "Browse GitHub repositories and open remote files".

**User impact.** A first-time user meets a menu item, a settings page and a tool window that cannot work. Someone who paid because of that line on the site has a fair complaint. Ordinary Git is not affected.

**Fix.** Register the GitHub App, pass both values in the workflow, and make the release fail when they are missing. Until then, hide the entry points and remove the claim.

**Effort.** Small in code. Registering the app needs Alex.

**Regression test.** After bundling, a script reads the built `Info.plist` and fails if either key is missing. This also needs one manual sign-in with the signed build.

## IR-03. CI is red, and releases do not depend on it (P1)

**Where.** `.github/workflows/release-app.yml` (runs on any version tag). `Scripts/push-version.sh`. `Umbra/Tests/UmbraTests/EditingEndToEndTests.swift`, line 222. `Packages/AgentKit/Tests/AgentKitTests/ACP/ACPV2Tests.swift`, line 243. The ACP UI test `testDiffReview`.

**Steps.** Open the "Umbra CI" runs on `main`. The run for the released commit is 51454692655.

**Evidence.**
- The last green run on `main` was on 2026-11-24. Of the 132 runs I could list, 65 failed.
- **App tests:** the process dies with "Index out of range" after 43 cases started and 25 passed. Earlier runs started about 4,200. The crash is in the test, not the app: synthetic mouse and key events have no effect on the runner, and the test then reads `pieces[2]` of a shorter array. Everything after it goes unrun. The logs for 1.7.9 and 1.7.10 show the same crash.
- **AgentKit:** 1 of 1,045 tests fails, in every failing log I read since 16 December. It expects streamed text after a fixed 300 ms wait, so a slow runner is the likely cause. I could not confirm that.
- **Agent UI tests:** 19 of 20 pass. `testDiffReview` looks for a file row that now sits inside a collapsed group, so the test is probably out of date.
- **Lint** fails too.
- The release workflow has no test step and no dependency on CI. Version 1.7.11 was published from this state.
- Database tests against live servers never run on CI, by design. That is why IR-01 could go unseen.

**User impact.** Indirect but serious. A regression in saving, editing or recovery would reach users through automatic updates with no automated warning.

**Fix.**
1. Assert the array's length before indexing, and find out why the runner ignores synthetic events. Do not skip the test.
2. Replace the fixed wait in the AgentKit test with a wait for the event.
3. Open the group in `testDiffReview`.
4. Make the release job require a green run for the tagged commit.

**Effort.** Small to medium: about a day, plus whatever the full app suite reveals once it runs again.

**Regression test.** Have CI fail when the number of started app tests falls below a floor, so that a crash cannot look like one ordinary failure.

## IR-04. Agent chat shortcuts collide with editor shortcuts (P2)

**Where.** `Umbra/Sources/Umbra/App/Menus/IDEToolsMenu.swift`, lines 15, 18 and 21. `Sources/Penumbra/TextView/Keymap/Keymap.swift`: `bindFoldingChords` (135) and `intelliJ` (220).

**Steps.** With a project open and the IntelliJ keymap, select code and press ⌥⌘T. With two agent chats open and the Sublime keymap, put the caret in a function and press ⌥⌘[.

**Evidence.** ⌥⌘T is both New Agent Chat and IntelliJ's Surround With. ⌥⌘[ and ⌥⌘] are both Previous/Next Agent Chat and fold/unfold in the Sublime, Default and VS Code keymaps, and code-block start/end in IntelliJ. The menu shortcuts are fixed in code, so they ignore the chosen keymap. The repository's own comments say that menu shortcuts are handled before the editor sees the key; I did not watch it happen.

`IDEMenuShortcutsTests.testNoTwoCommandsShareAShortcutWithinAPreset` checks only `IDEMenuCommand`, so it passes while these collide.

**User impact.** Folding stops working by keyboard once a second chat is open, and works again when it closes. An all-day user would find that baffling.

**Fix.** Route the three items through `IDEMenuCommand`, with chords that are free in every preset.

**Effort.** Small.

**Regression test.** Build the real menu, collect every key equivalent, and compare them with each preset's editor bindings.

## IR-05. Local History never records a deleted file (P2)

**Where.** `Umbra/Sources/Umbra/LocalHistory/IDELocalHistoryRecorder.swift`: `recordDeleted` (101) and `record` (82). `Umbra/Sources/Umbra/Explorer/IDEWorkspace+ExplorerOperations.swift`: `trashExplorerItem` (187).

**Steps.** Edit and save a file. Delete it with `rm` in the terminal, or with Move to Trash in the Explorer. Look for the deletion in Local History.

**Evidence.** `recordDeleted` has no callers. `record` returns early for a missing file, and its comment says `recordDeleted` handles that case. Deletions made by refactoring are recorded, so equivalent actions behave differently.

`IDELocalHistoryIntegrationTests.testRestoringADeletedFileBringsItBack` writes the deletion event into the store by hand, so it passes although the app never writes one.

**User impact.** The user turns to Local History after losing a file and finds no deletion to undo. Older saved versions are still stored, and Explorer deletions are in the Trash. A file removed by a script is the bad case.

**Fix.** Call `recordDeleted` from `trashExplorerItem` and from the file watcher's removal path, including files inside a deleted folder.

**Effort.** Small.

**Regression test.** Delete a tracked file through the Explorer action, and another on disk. Expect a deletion event for each, and a working restore.

## IR-06. Cancelling a SQLite query can be lost (P2)

**Where.** `Packages/DatabaseKit/Sources/DatabaseKit/SQLite/SQLiteSession.swift`: `cancelRunning` (288) and `close` (671). `IDEDatabaseSupport.cancelRunning` (1718).

**Steps.** Start a very long query and press Cancel before SQLite has begun its first step. The window is short, so this is occasional.

**Evidence.** In a direct test of SQLite (Python, library 3.55.0), an interrupt sent before the first step was ignored and the query was still running two seconds later. A second interrupt stopped it. In Umbra the second one is never sent, because `isCancelling` blocks it. `close()` waits behind the query because both need the same queue.

`editor-ci.yml` (line 161) skips a test for this and describes the hang. `docs/polish/09` does not list it.

**User impact.** Rare, but it ends in the same trap as IR-01.

**Fix.** Keep a "cancel requested" flag that the session checks before the first step, and repeat the interrupt until the statement ends. Let `close()` interrupt from outside the queue. Then remove the skip.

**Effort.** Small.

**Regression test.** The skipped one, `closingWhileAnInterruptIsInFlightNeverTouchesAFreedHandle`, plus a cancel sent before the first step.

## IR-07. The published requirements omit Apple silicon (P2)

**Where.** `umbraweb/app/page.tsx`, line 194. `README.md`. `Umbra/README.md`.

**Steps.** Download 1.7.11 on an Intel Mac that runs macOS 26.

**Evidence.** The main executable in the 1.7.11 zip is arm64 only. The site's source says "Requires macOS 26". I found no mention of Apple silicon in the site's source or either README. macOS 26 still supports a few Intel Macs. I read the repository, not the live site.

**User impact.** An Intel user downloads 116 MB and gets an app that will not open.

**Fix.** Say "Requires macOS 26 and Apple silicon" everywhere.

**Effort.** Small.

**Regression test.** A release check that compares the built architectures with the stated ones.

## IR-08. "Check for Updates…" may stay disabled (P2, suspected)

**Where.** `Umbra/Sources/Umbra/App/IDEAppUpdater.swift`: `startIfNeeded` and `canCheckForUpdates`. `Umbra/Sources/Umbra/App/Menus/IDEAppCommands.swift`, line 34.

**Steps.** Launch the signed app, wait ten seconds without touching anything, and open the Umbra menu. Separately, open Settings ▸ General within three seconds of launch and look at the update switches.

**Evidence.** The updater is created three seconds after launch. The menu item is disabled while it is missing, and nothing observable changes when it arrives, so the item only updates if something else redraws the menu. The settings page copies the switch values once, so it could show "off" for a setting that is on.

**User impact.** If real, a careful user cannot check for an update by hand. Automatic checks are not affected.

**Fix.** Publish the updater's state through an observable object that Sparkle's `canCheckForUpdates` feeds.

**Effort.** Small.

**Regression test.** With a fake updater that becomes ready late, the command's enabled state must change with no other event.

## IR-09. A failed save of an inspection profile is silent (P3)

**Where.** `Umbra/Sources/Umbra/Inspections/IDEWorkspaceInspections.swift`, lines 113, 126 and 142.

**Steps.** Make the project's profile file read-only, then change an inspection in the project profile.

**Evidence.** All three writes use `try?`, so the change shows in the window and is lost on reopening.

**User impact.** Small, and limited to read-only or full disks.

**Fix.** Report the error and restore the previous value.

**Effort.** Small.

**Regression test.** Write to an unwritable folder, and expect an error and an unchanged profile.

---

## Three points of view

**A developer trying Umbra for the first time.** The first-run guide is short and honest, and Sublime users will feel at home. The likely stumbles are the dead GitHub entries, an Intel Mac, and shortcuts documented wrongly in `Umbra/README.md`. The Help menu offers no manual, shortcut list or way to report a problem.

**An experienced developer, eight hours a day.** This is where Umbra is weakest today. Dropped database connections, folding keys that depend on how many chats are open, and gaps in Local History all appear with long use. Long sessions are also the least measured: `docs/polish/10` says long chats and window churn were not measured, and the soak ran once per build, for minutes. R-01 (an edit dropped during input-method composition) matters daily to people who type Japanese, Chinese or Korean.

**A paying customer replacing an IDE.** Not yet. Java support is broad and the engine is a real strength. But a paying customer expects advertised features to work, updates that passed their tests, and a way to report a problem. VoiceOver is unverified, and the app is English only.

## Previous claims, checked

| Claim | Verdict |
|---|---|
| "No open P0 or P1 is known" (`docs/polish/10`) | No longer true: IR-01 to IR-03. |
| "Recommendation: PRIVATE BETA" (`docs/polish/10`) | Sound, but 1.7.11 went out as a normal public release with an update feed entry the same day. |
| The 20 agent UI tests could not be run (`docs/polish/08`, `10`) | They run on CI. One fails. |
| Signing and notarization "unverified" (`docs/polish/10`) | Partly settled. The 1.7.11 app is signed with a Developer ID, and it contains a file consistent with a notarization ticket. Installing and updating on a clean Mac is still untested. |
| Performance is "within every budget" (`docs/polish/04`) | Plausible on one M5 Max only. The 10 December release checklist recorded mid-file Enter at 2.71 and 2.90 ms and scrolling at 6.22 and 6.37 ms, over budget; the later pass did not reproduce that and did not explain it. Enter p95 rests on 15 samples. Startup, energy and slower Macs were not measured. |
| About 11,600 tests | The count may be right, but on CI the app's share of about 4,200 effectively does not run. |
| Cancelling a statement takes 44 ms (`docs/audit/database/PERFORMANCE_BASELINE.md`) | Not re-measured. It describes a healthy connection only; see IR-01. |

## Checked, and found sound

- **Settings:** a text scan found no preference that is saved but never read. The scan cannot prove that each one has the right effect.
- **Mock or sample data:** none in production paths. Test and audit hooks are compiled out, and the debug strings I searched for are absent from the shipped app.
- **Placeholders:** the few unsupported actions, such as debugging iOS tests, say so plainly.
- **Recovery, save, close and session restore:** read, no defect found. Not exercised by reopening a real project.
- **Clone cancellation and telemetry defaults:** read. Cancelling cleans up, and telemetry is off by default.

## Unverified

Nothing visual was checked: layout, focus, animation, VoiceOver, input methods, several displays. Also untested: installing and updating the signed app, reopening a project after a crash, live AI providers, debugging sessions, MySQL and MongoDB connection loss, and every performance figure.

I did not review agent and MCP cancellation, or the security of agent tool approval, in depth. Do not read their absence here as a pass.

## Changes, commits and tests

- **Changes implemented:** none to the product. **Files added:** the three documents and `evidence/`, all under `docs/overnight/10-independent-review/`.
- **Local commits:** on `overnight/10-independent-review`; see `git log deef0def..`. Nothing was pushed.
- **Tests executed:** the PostgreSQL probe (five scenarios, twice for the main ones) and the SQLite interrupt check. No repository test suite was run by me; test results above come from GitHub Actions logs.
- **Before and after measurements:** not applicable, because nothing was changed.

## For other work areas

- **Reliability:** IR-01, IR-05, IR-06, IR-09.
- **Keyboard:** IR-04.
- **Regression tests:** IR-03, and the two tests named above that pass without covering the real path.
- **Product experience:** IR-02 wording, IR-07, and the README items in the backlog.

**Integration risks.** This branch adds documents only and cannot conflict with code. Line numbers refer to `deef0def` and will drift as other branches land. The other overnight branches were not reviewed. Until IR-03 is fixed, CI cannot tell you whether merging them is safe, so run the app suite on a Mac first.
