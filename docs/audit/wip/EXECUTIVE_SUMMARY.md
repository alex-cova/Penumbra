# Umbra WIP engineering assessment

**NOT MERGE READY.** The current snapshot builds in Debug and Release. Both complete credential-free selections are red, and a real Swift debugger breakpoint regression reproduced against an identical clean-HEAD fixture. The root suite observed intermittent incremental fold metadata divergence. Umbra imported a real Xcode assertion failure without its source location. Publishing also has an approval-to-push validation gap identified in source review. This audit left production and test sources in the working tree untouched. The baseline comparisons used copies of the test fixtures in a temporary archive.

## What changed and what works

Umbra is a native macOS IDE with a custom AppKit editor, SwiftUI workspace, Tree-sitter syntax, native Java/Swift/TypeScript intelligence, LSP, build/test/debug tooling, Git, databases, terminal and local/external agent support. The seven local commits primarily deliver GitHub read coordination, installation status, browse/clone and publish. The dirty work adds over a hundred paths of editor and explorer hardening, indexing/search, language and debugger work, and verification harnesses.

Fresh evidence supports core editing, caret/undo, Java fixture intelligence, Git fixtures, SQLite browsing and edits, deterministic ACP, and split/tab interactions. The paired editor run found two counter regressions even though its timing thresholds passed. Confidence is narrower on live GitHub publish, Xcode Test Results navigation, SQLite chart prompts, exclusion failure recovery, real LSP/provider compatibility and whole-app latency.

The clean HEAD archive reproduced the SQLite prompt failure. The WIP bypasses it with an unconditional skip. Clean HEAD also failed the new Xcode assertion-path probe earlier than WIP because it did not import the failed case. The specific missing-location result is reproduced on WIP; the comparable navigation behavior cannot be measured on clean HEAD. Fold failures reproduced intermittently on WIP; three clean HEAD replays passed, which leaves regression attribution unresolved. The Swift debugger terminated before its first expected breakpoint in three WIP runs. The identical fixture passed on clean HEAD. Changing only the breakpoint path to its `/private/var` spelling reproduced the failure there. A dirty-WIP exclusion persistence defect was reproduced using a disposable store.

## Readiness score

Use 20 points per independently observable build/test gate: both Debug builds, both Release builds, the complete root selection green, the complete Umbra selection green and the system GUI gate executed green. Two of five passed. This is a local readiness-gate score and leaves unsupported environments unscored.

| Domain | Weight | Score | Confidence and evidence basis |
| --- | ---: | --- | --- |
| Core editor correctness | 20% | Unscored | High for tested edits, low for supported-input breadth; fold parity flaky |
| Language intelligence | 20% | Unscored | High for Java and fake LSP fixtures; low for full workspace and language parity |
| Performance and memory | 15% | Unscored | Measured editor/log slices, limited process/frame and long-session coverage |
| Architecture and maintainability | 10% | Unscored | High on traced boundaries, insufficient on lifecycle breadth and race attribution |
| Build and test infrastructure | 10% | 40/100 | High for the five local gates. Both build gates pass, both suites and full GUI gate stay red or blocked |
| Developer tools | 10% | Unscored | Strong local Git/SQLite fixtures. Live GitHub, DB and debugger matrix incomplete |
| UI/UX | 5% | Unscored | In-process window evidence; system input, VoiceOver and human workflows open |
| AI and agent integration | 5% | Unscored | Strong deterministic ACP scope; local hardware and live adapters open |
| Security and reliability | 5% | Unscored | Source evidence and some recovery fixtures. Exposure, trust and signed-app recovery unverified across features |

**Overall weighted production readiness is unscored.** The scored 10% contributes 4 of 100 weighted points. The other 90% is unknown, so the computable range is 4–94 and is too broad to express as a readiness percentage.

| Audience | Verdict |
| --- | --- |
| Internal development | Suitable for continued engineering and disposable fixtures |
| Private alpha | Conditional on the five blockers below and a scoped feature set |
| Public beta | Not ready |
| Daily driver | Insufficient evidence across recovery, performance and core workflows |
| Stable commercial release | Not ready |

## Top ten priorities

1. Bind GitHub publish validation to the queued operation's effective push target and exact commit.
2. Restore Swift debugger breakpoint and stepping behavior.
3. Reproduce the fold mismatch deterministically and close incremental/fresh parity.
4. Carry real Xcode failure locations to Test Results navigation.
5. Restore SQLite chart parameter-prompt coverage without an unconditional skip.
6. Close editor budget misses on controlled paired builds and measure screen latency.
7. Preserve exclusions or report persistence failures through the explorer.
8. Run delivered-app keyboard, accessibility and ACP UI gates.
9. Verify deny, cancel and teardown across builds, LSP, terminals and agents.
10. Cancel project-replace planning when the request is superseded.

The next milestone is a stable, reproducible internal integration candidate with demonstrable safe publication, green editor and app suites, and an absolute and paired performance gate. [Findings](FINDINGS.md) · [Test verification](TEST_VERIFICATION.md) · [Roadmap](IMPLEMENTATION_ROADMAP.md)
