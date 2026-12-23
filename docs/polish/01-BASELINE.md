# Baseline

Starting commit `776866ea` on `development`, measured 2026-12-23. Mac: M5 Max, 18 cores, macOS 27.3, Swift 6.4.4, 2560×1440.
Builds and measurements of the starting commit come from a snapshot outside the repository.

## Tests
| Suite | Tests, skips included | Of these skipped | Failed | Time |
|---|---:|---:|---:|---:|
| Libraries (`swift test`) | 6,865 | 33 | 0 | 1,879 s |
| App (`Umbra`, without the two cost suites) | 4,703 | 138 | 0 | 866 s |
| AgentKit | 1,045 | | 0 | |
| AgentKitMLX / AgentKitApple | 83 / 27 | | 0 | |
| DatabaseKit / SubprocessKit / GitIntelligence | 45 / 58 / 8 | | 0 | |

The DatabaseKit figure counts one of its two test bundles; the other (166 tests) was missed when this was recorded.

GitIntelligence ran 8 tests. Skipped tests are **not** counted as passing: they need
live providers, a paid key, Xcode builds, `UMBRA_UI_TESTS=1` or a database server.

One library test takes 896 s alone: `JavaLineWrapperTests.testWrappingEveryFixtureKeepsTheCodeAndIsStable`.
"SWIFT TASK CONTINUATION MISUSE: response(for:)" appeared twice in the library run (F-17).

## Builds and checks
Release build of the app: 0 app warnings. Release PerfHarness: 1 warning, in the vendored Scala scanner.
`check-modal-alerts.sh` **failed** (F-15). Design-token, process-spawning, iOS-carry-over and Xcode project checks passed.
`check-lint.sh` was not run: `swiftlint` is not installed on this Mac.

## Performance
See `04-PERFORMANCE-AUDIT.md`.

## Screens
119 images of the starting commit, dark and light: `02-UI-UX-AUDIT.md`. A selection is in `evidence/`.
