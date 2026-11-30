# IDE capability audit: preliminary baseline, incomplete

This is not the requested comprehensive audit. No complete capability inventory, per-feature statuses, scores, language matrix, performance results, release assessment, or roadmap has been established. All Section 3 capabilities and cross-cutting gates remain unverified against the requested evidence standard, including those for which source or component tests exist. The prompt does not assign atomic IDs; enumeration and mapping are outstanding across ED, CI, NV, RF, WS, BS, DB, TS, VC, TM, DT, FW, AI, PF, AR, UT, EX and PE. No exclusions have been approved.

## Baseline

- Revision: `8be724cd972073e2cf798d0f8803f2950e6d963f`, branch `main`; `git status --short --branch` showed pre-existing modified `Package.swift`.
- macOS 27.2.1 (26B131), arm64; Xcode 27.2 (27B52), Apple Swift 6.4.2. CPU and memory query was denied by sandbox. `xcodebuild -showsdks` listed macOS 27.2 and iOS, tvOS, watchOS, visionOS and DriverKit 27.2 SDKs, with filesystem event/cache warnings.
- Root `Package.swift` declares Penumbra, EditorIntelligence/LSP, JavaIntelligence, SpringIntelligence, SwiftIntelligence, TypeScriptIntelligence, GitIntelligence, SubprocessKit and other libraries; `Umbra/Package.swift` declares the application, agent/ACP components and UmbraTests. Package declarations do not verify product behavior.
- `.github/workflows/editor-ci.yml` specifies root test builds, selected editor and Java tests, release Umbra build, Umbra tests and fixture ACP UI tests; read its full policy before reproducing. Existing reports are under `docs/audit/`.

## Test observation

`swift test --skip-build` was started against existing build artifacts and intentionally interrupted; exit code 130. Some individual component tests passed in the observed output, but output was truncated and no complete test count or result is available. This is not a baseline pass and the binaries may not match the current source. No full build, Umbra suite, GUI test, live provider test or benchmark was completed. No performance numbers are claimed.

## Remaining work

Enumerate every atomic capability and system/language combination from the supplied prompt, trace source and actual entry points, execute the supported baseline suites and preserve complete logs, run isolated integration fixtures and GUI checks where available, measure performance on documented hardware, and produce all nine requested reports with reconciled evidence and counts. Do not use this preliminary note as a release assessment. Verify the existing dirty change remains intact before and after further work. No production or test source was intentionally changed by this preliminary audit; SwiftPM may update ignored build/cache artifacts during test execution.
