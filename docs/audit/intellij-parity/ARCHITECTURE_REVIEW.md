# Architecture review

`HEAD` 9031fdf6, 2026-12-30. Findings cited as `REF-…`, `DIAG-…` are in `FINDINGS.md`.

## Modules and boundaries

| Layer | Modules | Rule | Holds |
|---|---|---|---|
| Editor engine | `Penumbra` (87k lines) | App Store safe | Yes |
| Editor-agnostic intelligence | `EditorIntelligence` (13k), `EditorIntelligenceLSP` | No dependency on `Penumbra` | Yes |
| Language engines | `JavaIntelligence` (84k), `SwiftIntelligence`, `TypeScriptIntelligence`, `SpringIntelligence` | No dependency on `Penumbra` | Yes |
| Shared services | `SubprocessKit` (only spawner), `GitIntelligence`, `HexKit` | Zero or one dependency | Yes |
| App | `Umbra` (242k) | Links everything | Yes |

The dependency direction is sound and CI checks the parts that matter (`check-process-spawning.sh`, `check-resolved-pins.py`, the Xcode project sync). No circular dependencies between packages.

## Problems with measured or demonstrable impact

### 1. Two sources of truth for Java compile errors (DIAG-006)

The native engine (`JavaInspectionPipeline`) and `javac` (`JavaCompilerDiagnosticsService`) both report compile-shaped errors. `JavaDiagnosticsMerger` only removes exact duplicates, so `javac` saying nothing never removes a native finding. Every gap in the native resolver (Lombok members, processors, Java 25 syntax) reaches the editor as a red error.
Change: `javac` owns compile errors for files it attributed; native findings fill in when it cannot (Task 11). Risk: `javac`'s own blind spots gain weight, so Tasks 9 and 10 fix its inputs first. Verification: the false-error sweep (Task 8).

### 2. Workspace edits are applied file by file (REF-005, REF-006)

`IDEWorkspaceEditApplier` records a failure and continues, and positions are applied without checking the text they were planned from.
Change: preflight every file, then commit, then roll back on failure (Task 3). Risk: Replace in Files relied on per-file tolerance; it keeps its own per-entry check. Verification: applier tests with unwritable, changed and composing files.

### 3. A second applier that does less

`EditorIntelligenceController.applyWorkspaceEdit` has a library fallback (used when no host applier is set) that ignores renames, creations and deletions. Umbra sets a host applier, so users are not affected. Change: none now; keep the fallback for library hosts and document the limit.

### 4. Shared analysis server keyed by module name (DIAG-003)

One server per JDK is shared by all windows, and module ids are `subprojectPath:sourceSet`, so every project's main set is `::main` and one window can replace another's classpath.
Change: include the project root in the module id (Task 9). Verification: two projects configured on one server.

## Size and concentration

Large files: `TextInputView.swift` (6.4k), `IDEAgentConversation.swift` (4.6k), `EditorIntelligenceController.swift` (4.4k), `TextView.swift` (4.4k). `IDEWorkspace` already has a decomposition plan (`docs/IDEWORKSPACE_DECOMPOSITION.md`). None of these has a measured defect attributed to its size in this audit, so no refactoring is proposed for them.

## Error handling

The app has about 1,200 lines with `try?`, `JavaIntelligence` about 340. Most were not reviewed; each fix in this initiative reviews the ones on its path. `ProjectTrustStore.persist` swallows write errors, so a trust decision can silently fail to persist (the user is asked again).
