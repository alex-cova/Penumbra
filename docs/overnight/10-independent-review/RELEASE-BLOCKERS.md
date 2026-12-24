# Release blockers

Umbra 1.7.11, reviewed at `deef0def` on 2026-12-24. Evidence and full detail are in [REPORT.md](REPORT.md).

**Verdict: not ready for a paid release. Suitable for a limited beta.**

## Defects to fix

| | Problem | Done when | Effort |
|---|---|---|---|
| IR-01 | After PostgreSQL drops a connection, the next statement never ends, and the app refuses to disconnect, close the window or quit | The next statement fails within two seconds, the source shows as disconnected, and Quit always offers a way out. The same is checked for MySQL. | Medium, 2 to 4 days |
| IR-02 | GitHub sign-in is missing from the released app but is still in the menus, in Settings and in the site's source | The released `Info.plist` contains both GitHub keys and one real sign-in works, **or** the entry points and the claim are gone | Small. Registering the GitHub App needs Alex. |
| IR-03 | CI has been red since 24 November, the app suite crashes after 43 cases, and a tag publishes anyway | CI is green with about 4,200 app tests run, and the release job refuses a commit without a green run | Small to medium, plus whatever the full suite reveals |

IR-03 comes first: without it, nobody can tell whether the other fixes broke something.

## Checks that need a person with a Mac

These are not known defects. They are too important to ship without trying.

1. Install the signed app on a clean Mac, then update it to a newer version from inside the app. Look at "Check for Updates…" while you are there (IR-08, suspected).
2. Quit by force with unsaved files open, relaunch, and confirm that they come back.
3. Edit with a Japanese or Chinese input method. R-01 already says some edits are dropped during composition.
4. Use the main flows with VoiceOver.
5. Work in it for a full day on a slower Mac than the M5 Max used for every measurement so far.
6. Reproduce IR-01 in the app: connect, restart the database server, run a query, then try to quit.

## Should not block

IR-04 to IR-07 and IR-09 are worth fixing before charging money, but none prevents a release on its own. IR-07 (say "Apple silicon" in the requirements) takes minutes, so do it now.

## Suggested order

1. Repair CI and gate releases on it (IR-03).
2. Fix the database trap (IR-01, with IR-06).
3. Configure GitHub, or hide it (IR-02).
4. Correct the stated requirements (IR-07).
5. Do the Mac checks above on the resulting signed build.
