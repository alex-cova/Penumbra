# Release checklist

Work down the list. A step without a log or a number is not done.

## 1. Tests

Display on, idle machine, one suite at a time (`IDEHostEditCostTests` counts parses and fails on a
saturated machine):

```bash
caffeinate -u -d -i -s swift test
caffeinate -u -d -i -s swift test --package-path Umbra
```

0 failures. Compare the skip counts with "Latest evidence"; explain every new skip.

## 2. Performance

Release builds only, on the release commit and on the previous tag (`docs/PERFORMANCE_RULES.md`):

```bash
swift run -c release PerfHarness enter-session synthetic --lines 20000
swift run -c release PerfHarness enter-session synthetic --lines 120000
```

## 3. GUI gate

The `acp-ui-tests` job of `.github/workflows/editor-ci.yml` passes 20/20 with no skips on a
GUI-capable Mac (`docs/CI.md`, "GUI automation on hosted runners").

## 4. Tag

From a clean tree:

```bash
./Scripts/push-version.sh --dry-run
./Scripts/push-version.sh
```

It checks that `VERSION`, `Umbra/Resources/Info.plist` and `website/appcast.xml` agree, runs both
suites, bumps `VERSION` and the plist, tags and pushes. The tag starts
`.github/workflows/release-app.yml`, which builds, signs, notarizes, publishes the GitHub release and
updates the appcast.

## 5. Signing and notarization

To prove it outside CI, run `Scripts/build-app.sh` with `CODESIGN_IDENTITY`, `APPLE_ID`,
`APPLE_NOTARIZATION_PASSWORD` and `APPLE_TEAM_ID` set. Then check the app (for a CI build, the one
unzipped from the GitHub release):

```bash
codesign --verify --deep --strict --verbose=2 dist/Umbra.app
spctl -a -vv dist/Umbra.app          # accepted, source=Notarized Developer ID
xcrun stapler validate dist/Umbra.app
```

Open it on a Mac that has never built the project: a missing resource bundle only shows there.

## 6. Appcast

The workflow commits `website/appcast.xml` to `main` and redeploys Pages. Check that the published feed
lists the new version, and that the previous release offers the update.

## Latest evidence

2026-12-09, `c4822396` plus uncommitted changes (not a release commit; repeat on the tagged one).
Apple silicon, macOS 27.2.

| Check | Result |
|---|---|
| `swift test` | 6575 tests, 30 skipped, 0 failures |
| `swift test --package-path Umbra` | 3881 tests, 110 skipped, 0 failures |
| Window-server classes with `UMBRA_UI_TESTS=1` | 53 tests, 0 skipped, 0 failures (46 of the 110 skips) |
| `testChartAggregation…` repeated | 10/10 |
| `build-app.sh`, unsigned | builds; plist 1.7.1, minimum macOS 26.0; not launched |
| `acp-ui-tests`, local GUI Mac (2026-12-10) | 20/20, 0 skipped; user state unchanged. Not run on the CI runner; agent tripwire and network guard not used |
| Signing, notarization | not run |

The first `acp-ui-tests` runs found three faults, now fixed: the Xcode project copied 11 `CLAUDE.md`
files into one bundle path, its lockfile held six older pins than SwiftPM's (`LanguageServerProtocol`
0.14.1 does not compile), and Return in Settings search opened General for "Agent". The SwiftPM suites
above ran before the Settings fix; only `IDEPreferencesKeyboardTests` was rerun after it.

Performance, `enter-session synthetic`, Release, ms, medians of two runs, parent → change:

| Metric (budget) | 20k lines | 120k lines |
|---|---|---|
| Enter, top, fresh (< 2) | 1.78 → 1.79 | 1.85 → 1.93 |
| Enter, mid-file, walked (< 2) | **2.65 → 2.64** | **2.77 → 2.78** |
| Scroll page (< 6) | **6.12 → 6.07** | **6.17 → 6.20** |
| Live handles (< ~2k) | at most 820 | at most 820 |
| malloc after full scroll (< 200 MB) | 38 MB | 141 MB |

Mid-file Enter and page scroll are over budget. This is not from recent code: `9ea1f5cb` (2026-11-06),
built and run back to back with the current tree, measured the same (mid-file Enter 2.5–2.6 ms, scroll
page 6.1 ms at 20k). The machine was on battery with a load average of 5 to 7; remeasure on mains power
and idle before changing a budget. `keystroke-budget` (20k-line Java): p95 0.3 ms to the observer, no waits.
