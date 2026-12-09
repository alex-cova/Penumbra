# GitHub integration progress

## 2026-11-24

Phases 0 and 1 delivered the source audit and planning documents before implementation. Phase 2 has a service-layer increment under `Umbra/Sources/Umbra/GitHub/`.

| Slice | Current state |
| --- | --- |
| Device authorization | Fixed GitHub device challenge and exchange routes, injected monotonic clock, polling backoff, cancellation checks, token expiry and refresh, and verified identity lookup. |
| Transport | Ephemeral HTTPS, fixed OAuth and REST authorities, redirect refusal, typed status and decoding errors, and a streaming 2 MiB cap. Repository operations are GET only. |
| Credentials and accounts | Security.framework data-protection Keychain implementation and injectable per-account store, two-account restoration, local sign-out, reauthorization identity check, and single-flight refresh. Signed app Keychain access and sign-out during an in-flight refresh still need verification. Reauthorization is the recovery path if GitHub rotates a token pair but the new pair cannot be persisted. |
| Repository discovery and metadata | Strict GitHub.com fetch URL recognition and typed repository metadata GET. Credentials embedded in remote URLs and repository redirects are rejected. Enterprise authorities are outside the current allowlist. Automatic observation of Git remotes, account/remote selection, installation enumeration, and the repository pane remain open. |
| Remaining foundation | Public Client ID and installation slug from an Umbra-owned registration, sign-in settings, workspace lifecycle integration, cache/revalidation, rate-limit recovery, complete cancellation and stale state checks, signed app verification, and accessibility/UI coverage. |
| Subsequent features | Repository browse/clone/publish, PR management, inline code review, Issues, Actions, notifications, releases, AI workflows, and any second provider are pending. |

## Verification

Swift 6.4.2, Xcode 27.2 build 27B52, arm64 macOS. Initial sandboxed SwiftPM invocations could not write the compiler module cache. The approved retry resolved that restriction.

| Run | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| GitIntelligence, fresh build | 6 | 0 | 0 |
| Penumbra focused Git, gutter, workspace teardown and interaction baseline, prebuilt | 190 | 0 | 0 |
| Umbra focused Git, diff, ACP, and editor-cost baseline, prebuilt | 280 | 0 | 1 |
| First transport/device-flow increment in Umbra's test target, fresh build | 7 | 0 | 0 |
| Updated service-layer tests, isolated temporary Swift package using the same sources and tests | 12 | 0 | 0 |
| Umbra full credential-free selection, binary from first increment | 3,304 | 1 | 60 |
| Umbra rebuilt with the current GitHub, Git, diff, and editor-cost selection | 244 | 0 | 1 |

The full selection excluded `ExternalACPLiveTests` and `IDEConcurrentEditStressTests` as CI does. The one failure was `SwiftModelTests.testRepositorySwiftFilesStayWithinTheSyntaxProblemCeiling`, which flagged the existing `Agent/Schedules/IDEAgentSchedulesSheet.swift`. The test scans the working tree and reported no syntax issue in the GitHub additions.

The final focused run comprised 232 XCTest passes and 12 GitHub Swift Testing passes. The new sources passed Swift 6 complete concurrency type checking with warnings treated as errors.

The Umbra baseline and final focused run skipped the large Git refresh benchmark, which requires `UMBRA_GIT_COST_REPO`. Baseline editor-cost fixtures reported zero main-thread buffer copies. The rebuilt app target also reported zero main-thread buffer copies and the same typing parse and export counts. Median typing cost changed from 1.29 to 1.22 ms with the Structure pane hidden and from 1.38 to 1.31 ms with it visible. The isolated 12-test run took 0.152 s, including an oversized-response fixture. These are fixture timings. A paired runtime network and UI performance profile remains open because workspace integration is pending.

All GitHub cases use scripted Foundation responses and a memory credential store. Live GitHub operations executed 0 tests. Live verification requires an approved Umbra GitHub App registration, installation, and test identities. Signed-app testing requires a verified distribution signature and Keychain access. No Git commits were created.

## Phase 2 native integration

The service foundation was committed as `b85ce12d`. This increment connects it to Settings → GitHub, the GitHub repository sidebar, and the command palette. The device authorization sheet shows the code, opens GitHub in the system browser, and stops polling when dismissed. Account switching is scoped to the workspace. Where several remotes match, the upstream is preferred and the user can select another fetch remote. The sidebar requests metadata only while visible. Root changes, account switches, and close cancel or invalidate window-owned work.

The repository metadata cache is in memory, private to an account and endpoint, and limited to 128 entries with bounded decoded fields. Reads revalidate with ETags. Unauthorized and inaccessible responses invalidate affected cache entries. Rate-limit responses with GitHub’s throttling headers or HTTP 429 establish an account-scoped hold. The next user-initiated read may proceed after the hold expires. App-owned token rotation, once started, may finish after the only window closes so its rotated token pair can be persisted.

The release build receives the public Client ID as `UMBRA_GITHUB_CLIENT_ID` and the installation slug as `UMBRA_GITHUB_APP_SLUG` through Xcode build settings or the environment passed to `Scripts/build-app.sh`. Both build paths write the public configuration into Info.plist. Configure those values for an Umbra-owned, device-flow-enabled GitHub App with expiring user tokens. Local and CI configurations without a Client ID show a disabled setup state. A release smoke test still needs a signed app, installed GitHub App, and authorized test identities. Automatic discovery covers each workspace's local Git remotes. Enumeration of installation repositories, cross-window request coalescing, shared-config events outside a linked worktree's watched Git directory, and the live accessibility and Keychain checks remain open. Refresh in the sidebar rereads the remote configuration on demand.

| Phase 2 verification | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| Umbra Git, diff, editor cost, workspace lifecycle, settings and sidebar XCTest selection | 296 | 0 | 1 |
| GitHub credential-free fixtures, final rerun | 14 | 0 | 0 |
| Umbra FSEvents and project watcher suites | 9 | 0 | 0 |
| GitIntelligence suite | 6 | 0 | 0 |

The combined run's initial workspace-close fixture used a Git command and output that did not match the existing runner. The final GitHub rerun passed after correcting the fixture. It observed URLSession cancel a suspended metadata request and verified no stale metadata was published. The cache fixture verified account isolation, conditional GET and a hold that prevented a second API request. The XCTest skip was the large-repository Git benchmark, which requires `UMBRA_GIT_COST_REPO`.

Editor-cost fixtures still recorded zero main-thread buffer copies with the same parse and export counts. Median typing cost on this run was 1.23 ms with Structure hidden and 1.31 ms with it visible, compared with 1.22 ms and 1.31 ms on the immediately preceding increment. No live GitHub requests or signed-app Keychain checks were performed. The full Umbra suite was last run on the service increment above.


## UmbraEditor registration smoke test

GitHub issued a device challenge for the UmbraEditor public Client ID with expiring-token scope. The automated challenge was discarded without polling or logging either code. That check did not access user or repository data.

An isolated Developer ID signing probe got `errSecMissingEntitlement` from the data-protection Keychain under Umbra's current unprovisioned signing configuration. The credential store now selects the native file-based Keychain for builds without the required entitlements. A Developer ID probe using the production store passed save, load, update, account listing and removal using synthetic credentials under an isolated service name. Provisioned builds continue using the data-protection Keychain.

The shared Xcode scheme returned “Scheme Umbra is not currently configured for the build action.” The existing SwiftPM app packaging script takes the same two public settings as environment variables, allowing the configured debug app to be built through Umbra's distribution path.

The configured Debug app was packaged, signed with Developer ID, verified with `codesign --verify --deep --strict`, and launched locally. Both public registration values matched the built Info.plist. The GitHub fixture suite passed 14, failed 0 and skipped 0. The user reported that the manual smoke test succeeded in the configured build. The report did not specify whether a private repository was used or whether credentials were restored after restart.

## 2026-12-07: Phase 2 closed in code, browse and clone

| Slice | Current state |
| --- | --- |
| Reads | Typed routes only. `Link` headers supply just a page number, and `/repositories/{id}/…` links are accepted for `/repos/{owner}/{repo}/…` requests. One app-wide client coalesces identical reads, runs one request per account with 32 queued, and caches at most 16 MiB for revalidation. |
| Failures and access | Typed failures with one recovery action each. The sidebar reports App installation access, and explains a 404 by a missing or narrow installation. |
| Discovery | Config writes keep the chosen remote and unchanged details. A linked worktree's shared `config` is watched. A failed remote read is shown as such. |
| Browse and clone (Phase 3) | File ▸ Clone from GitHub…, the Welcome page, the palette and the sidebar open a picker: account, owner, repository, branch, folders. Files up to 1 MiB open read-only from a `github-blobs` cache. Clone hands a locally built HTTPS or SSH address to the existing clone sheet; no token goes to Git. The cloning account is remembered by repository name. |
| Open | Publish (needs Administration write on the App), live checks in [the smoke test](SMOKE_TEST.md). Browsing needs Contents read on the App. |

| Verification (fixtures only, no live GitHub requests) | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| GitHub suites | 39 | 0 | 0 |
| Clone setup, revision files and related Umbra XCTests | 14 | 0 | 0 |
| Project watcher and FSEvents suites, after the watcher change | 9 | 0 | 0 |
| GitIntelligence | 7 | 0 | 0 |
| Editor cost | 4 | 0 | 0 |
| Full Umbra selection after Phase 2, stopped by the user before finishing | 1,390 | 0 | 6 |

The root package builds. Editor-cost fixtures recorded zero main-thread buffer copies. Typing medians were 1.45–1.50 ms with Structure hidden and 1.59–1.61 ms visible; commit `5a6e8b62`, built and measured on the same machine, gave 1.47 and 1.54 ms. The older 1.23 and 1.31 ms figures are not comparable with this checkout. These are Debug fixture timings. The editor-cost run predates browse and clone, which add nothing to editing paths. A complete full-suite run is still owed.

## 2026-12-07: publish

The user reported that the App now has Administration read and write and Contents read and write. Umbra's API calls use Contents only for reading; the push goes through Git's own credentials.

GitHub sidebar ▸ Publish to GitHub… (also in the palette) creates a repository for the user or an installed organization, adds a remote and pushes the current branch with its upstream. The repository trust question comes before anything is sent. Each press of Publish or Resume approves what is on screen once, for two minutes; a changed account, branch or commit voids it. The push sends the confirmed commit (not the branch name) and only when every address git would push to (`remote get-url --push --all`, so `pushurl` and `url.*.pushInsteadOf` count) names the confirmed repository; the upstream is set afterwards. The creation request is sent once. After a lost response or a taken name, a repository is used only if it is empty and has the chosen owner, name and visibility. A different visibility stops before any push. Completed steps are kept for Resume while the sheet is open. Publishing never commits, rewrites a remote or deletes a repository.

| Verification (fixtures and a local bare repository, no live GitHub requests) | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| GitHub suites | 48 | 0 | 0 |
| Publish workspace, Git status, trust, commit, watcher, clone and editor-cost XCTests | 114 | 0 | 0 |
| GitIntelligence | 8 | 0 | 0 |

Zero main-thread buffer copies. Typing medians were 1.56 and 1.62 ms in this larger run, against the 1.47 and 1.54 ms baseline. A complete full-suite run and the live smoke test are still owed. Unverified live: user-token repository creation, and whether an installation limited to selected repositories can read a repository Umbra just created.
