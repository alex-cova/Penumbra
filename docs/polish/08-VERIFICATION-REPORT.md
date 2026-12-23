# Verification report

2026-12-23, working tree on top of `776866ea`, M5 Max, macOS 27.3. Skipped tests are not counted as passing.

| Check | Tests | Skipped | Failed | Notes |
|---|---:|---:|---:|---|
| Libraries | 6,883 | 33 | 0 | full run on the final library code |
| App, without the two cost suites | 4,720 | 138 | 1 | F-24, a timing flaw in the test. Fixed and its class passes; the full suite was not run again after that test-only edit |
| Cost suites, alone | 7 | 0 | 0 | |
| Window tests (`UMBRA_UI_TESTS=1`), alone | 63 | 0 | 0 | |
| SubprocessKit | 59 | not counted | 0 | three runs in a row |
| AgentKit / GitIntelligence | 1,045 / 8 | | 0 | after the SubprocessKit change |
| DatabaseKit | 166 + 45 | | 0 | after the SubprocessKit change |
| AgentKitMLX / AgentKitApple | 83 / 27 | | 0 | at the baseline only; not touched since |
| **Agent UI tests (XCUITest)** | 0 of 20 | | | **not run**: macOS asks for the user's password to enable Automation Mode. The Xcode build they use succeeded |

Script checks: design tokens, iOS carry-over, modal alerts, process spawning and Xcode project sync pass. `check-lint.sh` did not run (no `swiftlint`).

## Seen in the running app
Three sessions on release builds: the starting commit (119 photographs), midway (121) and final (121, no failed steps). Dark and light, five window sizes.
The first two sessions were reviewed in contact sheets; of the final session, nine photographs chosen for the last changes were looked at.
Pairs are in `evidence/`; photographs that show a user name, home path or container names were left out.

Not photographed: the changed/deleted file strip, the fold preview's line count and the "Go to Line" text. Tests cover the last two; the strip has none.

## Soak
See `04`. The build measured there predates one later line, which keeps a closed file's project-wide findings (F-22).

## Review of the diff
All library changes, and all app changes except plain colour, font and spacing swaps, were read again at the end. That found the regression described in F-22.
One older assertion changed on purpose: Go to Line now always has a subtitle.
