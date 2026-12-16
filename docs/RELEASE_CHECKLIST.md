# Release checklist

Work down the list. A step without a log or a number is not done.

## 1. Tests

`Scripts/push-version.sh` runs only the happy path (`UmbraHappyPathTests`), and the release workflow
runs no tests. Run the full suites when a release carries more than a small, already-tested change
(or pass `--full-tests` to the script).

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

It checks that `VERSION`, `Umbra/Resources/Info.plist` and `website/appcast.xml` agree, runs the
happy path (both suites with `--full-tests`), bumps `VERSION` and the plist, tags and pushes. The tag starts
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

2026-12-10, `c4edc342` (clean tree; not a release commit, repeat on the tagged one). Apple silicon,
macOS 27.2, mains power.

| Check | Result |
|---|---|
| `swift test` | 6577 tests, 30 skipped, 0 failures |
| `swift test --package-path Umbra` | 3882 tests, 110 skipped, 0 failures |
| Preview integration, `SwiftPreviewPipelineIntegrationTests` | 4 tests, 0 failures |
| Preview integration, Umbra | 102 tests, 1 skipped, **2 tests fail** (5 assertions), same when run alone (`docs/audit/TEST_SKIP_AUDIT.md`) |
| Window-server classes with `UMBRA_UI_TESTS=1` (2026-12-09, earlier tree) | 53 tests, 0 skipped, 0 failures |
| `testChartAggregation…` repeated (2026-12-09) | 10/10 |
| `build-app.sh`, unsigned (2026-12-09) | builds; plist 1.7.1, minimum macOS 26.0; not launched |
| `acp-ui-tests`, local GUI Mac (earlier tree) | 20/20, 0 skipped. Not run on the CI runner; agent tripwire and network guard not used |
| Signing, notarization | not run |

Performance, `enter-session synthetic`, Release, ms, medians of two runs:

| Metric (budget) | 20k lines | 120k lines |
|---|---|---|
| Enter, top, fresh (< 2) | 1.84 | 1.92 |
| Enter, mid-file, walked (< 2) | **2.71** | **2.90** |
| Scroll page (< 6) | **6.22** | **6.37** |
| Live handles (< ~2k) | at most 813 | at most 816 |
| malloc after full scroll (< 200 MB) | 38 MB | 141 MB |

Known overruns: mid-file Enter and page scroll. An idle machine on mains power does not clear them, and
`9ea1f5cb` (2026-11-06) measured about the same on 2026-12-09. These runs were not paired with a parent
build. `keystroke-budget` (2026-12-09, 20k-line Java): p95 0.3 ms to the observer, no waits.
