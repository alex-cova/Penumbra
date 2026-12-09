# Feature matrix: corrections (second pass)

[`../FEATURE_MATRIX.md`](../FEATURE_MATRIX.md) stands for every row not listed here. Those rows were read and
spot-checked, not re-verified one by one. Status words have the meanings defined there.

## Rows that change

| Capability | First pass | Now | Why |
| --- | --- | --- | --- |
| Git stage, unstage, discard | VERIFIED | **BROKEN for symlinks** | SP-01. Regular files remain VERIFIED by the suites |
| Swift DAP initial breakpoint | BROKEN | **VERIFIED** for a `/var` project built from its realpath | SP-03: the red test was a fixture artifact |
| Swift breakpoints changed mid-session, or in a symlinked source folder | not listed | **BROKEN** | SP-03 |
| Xcode assertion source navigation | PARTIAL | **VERIFIED** for the real-toolchain template fixture | SP-13: the test did not wait for the result bundle |
| Incremental fold parity | BROKEN | **PARTIAL** (intermittent, not reproduced here) | SP-08 |
| Editor performance counters | regression | **Not a regression** | SP-12 |
| GitHub publish | PARTIAL | **BROKEN** for a differing push URL | SP-02 |
| Excluded folders | PARTIAL | PARTIAL, plus overwrite of a damaged store | SP-05 |
| SwiftPM test runs | VERIFIED | **PARTIAL** | SP-04: a test that reads stdin hangs |
| Parameterised SQLite chart | broken, skipped | **BROKEN**, deterministic 5 of 5 | SP-06 |

## Rows to add

| Capability | Status | Source | Evidence and remaining work |
| --- | --- | --- | --- |
| Swift test debugging | IMPLEMENTED | `IDESwiftRunProvider.swift` (`xctest -XCTest`) | In the green Umbra suite where fixtures apply; not driven end to end here |
| Swift launch arguments and working directory | PARTIAL (not connected) | `IDESwiftRunProvider.swift:52` | Only the audit probe can set them. SP-18 |
| Language-server diagnostics, push and pull | IMPLEMENTED | `IDEWorkspace.swift:3620`, `LanguageServerClient` | Fake-server suite passes. Fan-out unmeasured, SP-07 |
| Completion in file-backed Swift/TypeScript buffers | IMPLEMENTED | `SwiftAnalysis.swift:57`, `TypeScriptAnalysis.swift:76` | New tests pass. Copy cost unmeasured, SP-14 |

## What looks finished and is not

1. Git actions in Changes: correct for ordinary files, destructive for symlinks.
2. The publish confirmation: it does not control what Git actually pushes to.
3. Swift debugging: launch breakpoints work, later changes in a `/var` or symlinked project do not.
4. Swift launch settings: the model exists and nothing in the UI writes it.
5. Excluded folders: they look saved when the write failed.
