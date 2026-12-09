# Implementation roadmap

This plan follows the audit. Each phase has an outcome that can be independently verified.

| Phase | Work | Exit condition |
| --- | --- | --- |
| 1. Stabilize WIP | Separate commits by GitHub, editor/explorer, language/test workflows and evidence. Preserve existing regression assertions and record the two clean baselines. Lock supported Xcode and JDK configurations for replay. | Reviewable series, labeled evidence, both production builds reproducible |
| 2. Eliminate critical regressions | Enforce Publish approval through the Git mutation lane (001). Restore Swift initial breakpoint and stepping (011). Pin fold generation interleaving (002). Preserve Xcode failure details (003). Restore SQLite chart test (004). | No wrong publish destination/commit, real test locations, repeatable debugger stops, stable fold parity, active SQLite regression |
| 3. Complete partial features | Close exclusion persistence (006), finalize GitHub browse/publish smoke, and verify per-build-system run/test/debug and one-failure rerun expectations. | Refusal/error/recovery cases pass on normal entry points and unsupported actions show a reason |
| 4. Improve correctness and performance | Resolve performance gate (005) and detached replacement work (007). Profile typing-to-display, project startup/index, logs and release of closed sessions. | Paired budgets pass, measured UI latency/memory available, cancellation doesn't retain obsolete workspace work |
| 5. Close integration and usability gaps | Run the GUI/AX gate (008), trust/teardown matrix (009), DB containers, live language-server matrix and native/ACP provider smoke. | Documented compatibility, status feedback and system-input flows verified |
| 6. Establish release readiness | Clear diagnostics that undermine harness validity (010). Run supported macOS/Xcode/JDK configurations, signed update/recovery and rolling soak. Reconcile release docs. | Green gates, defensible readiness scores, explicit support and limitations |

## Parallel coding ownership after the audit

| Workstream | Exclusive primary files | Conflict handling |
| --- | --- | --- |
| GitHub publish approval | `Umbra/Sources/Umbra/GitHub/Publish/**`, publish tests; `Packages/GitIntelligence/**` if needed | Coordinate with Git status/remote changes on mutation and remote contracts. Assign one owner for any `IDEGitStatus.swift` changes |
| Fold and renderer correctness | Penumbra Folding/LineController/Core and incremental highlight tests, PerfHarness | Own `TextInputView.swift` and `LineController.swift`. Parallel viewport work should pass through the same owner |
| Swift debugger | `Umbra/Sources/Umbra/Debug/DAPDebugSession.swift`, `LLDBDAPSpike.swift` and DAP tests | Coordinate provider entry point changes with SwiftPM owner and avoid competing edits to the debugger workspace extension |
| Xcode Test Results | `IDEXcodeRunProvider.swift`, `SwiftIntelligence/Xcode/**`, Xcode flow/parser tests | Coordinate shared result types, source URLs and Test Results panel changes with Maven/Gradle owners |
| Database stability | `Umbra/Sources/Umbra/Database/**`, `IDESQLiteSourceTests.swift`, DatabaseKit if necessary | Keep changes to database console/model seams. Submit workspace integration through the Workspace owner |
| Search and exclusions | `IDEWorkspace+FindInFiles.swift`, Finder/palette/exclusion store, EditorIntelligence search/index APIs and tests | Workspace owner merges shared `IDEWorkspace.swift`. Coordinate exclusion invalidation contracts with language support owners |
| Verification and lifecycle | CI scripts, opt-in GUI fixtures, trust/teardown tests and docs | Keep scripts compatible with both integration and feature branches. Coordinate shared service changes through subsystem owners |

Gate 1 precedes merge decisions. Phase 2 workstreams can proceed independently except at the interfaces above. Run paired timing after compilation and functional tests to avoid measurement interference. Close Phase 5 dependencies in disposable projects and isolated accounts.
