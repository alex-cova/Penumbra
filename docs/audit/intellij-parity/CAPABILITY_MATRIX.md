# Capability matrix

Scale: 0 missing, 1 experimental, 2 partial, 3 works for common cases, 4 production-ready, 5 comparable to IntelliJ. No area gets 5 without behavioral comparison with IntelliJ, and none has been run yet.

Evidence levels:

- **Run**: exercised by a test or a run in this initiative.
- **Suite**: covered by tests that passed in the baseline (see `BASELINE.md`), not inspected for depth.
- **Earlier audit**: from `audit/intellij/INTELLIJ_PARITY.md` (revision `14ea19a2`), not re-run.

A score marked "provisional" rests on the suite or the earlier audit only.

| | Area | Score | Evidence | Main limits |
|---|---|---|---|---|
| A | Editor | 3 | Run, suite | 1 MiB lines and 1,000 carets measured in Release (PERFORMANCE_AFTER.md); Java eager parse of a single 1 MiB line stays unready |
| B | Java semantics and diagnostics | 2 | Run | Known false errors (DIAG-004 to DIAG-008); Lombok gaps in the native checker |
| C | Completion | 3 | Run, suite | Declaration keywords, annotation values, case lists and compiling override stubs fixed; parameter info shows up to six overloads; IntelliJ top-5 manual check remains (Task 16) |
| D | Navigation and search | 3 | Run | Streaming Find Usages, kind grouping, lambdas/method refs/library implementations and Search Everywhere/Recent Files probe fixed; top ranks measured in the probe |
| E | Refactoring | 3 | Run | Pull up, push down, extract superclass, move members and rename package added with behavior tests and conservative refusals; Rename and Change Signature still refuse some cases IntelliJ rewrites |
| F | Inspections and quick fixes | 3, provisional | Suite, sweep | Sweeps report zero compile errors on all test projects; warning comparison with IntelliJ Inspect Code is blocked on the user closing IntelliJ (Task 14) |
| G | Debugging | 3, provisional | Suite, earlier audit | Not re-run (Task 20) |
| H | Spring Boot | 3 | Run | Petclinic beans, endpoints and properties checked (`SpringPetclinicTests`); Spring Data repository proxies recognized. Configuration metadata coverage depends on jars on the classpath |
| I | Gradle and build | 3, provisional | Suite, earlier audit | Very large logs not measured |
| J | Git | 3, provisional | Suite, earlier audit | Shelve missing |
| K | Database | 3, provisional | Suite | Live servers not run |
| L | AI agents (ACP) | 3 | Suite, run | ACP local fixture suites pass (99 ACP/LSP/Git workspace tests); live paid agents not run |
| M | Language servers | 2 | Suite, run | LSP suites 91 pass (1 live skipped); live external servers not run |
| N | macOS experience | 3, provisional | Suite | 53 window-server UI tests are opt-in and not run |
| O | Reliability and security | 3 | Run, suite | Deep-tree, trust-boundary and accessibility/keyboard suites pass; halo 0 false errors; VoiceOver manual session with the user remains |

## Per-area notes

### A. Editor
Source: `Sources/Penumbra` (text view, piece tree, Metal renderer), `Sources/PenumbraLanguages`. Tests: `Tests/PenumbraTests/{EditingScenarios,Indentation,Enter,CharacterPairs,TagClosing}`. Earlier measurement: `insertText` p50 0.85 ms and max 4.7 ms on a Release build while Gradle synced.

### B. Java semantics and diagnostics
Source: `Sources/JavaIntelligence/{Diagnostics,AnalysisServer,Syntax,Semantics}`, app `Intelligence/IDEDiagnosticsController.swift`. This initiative fixed processor-generated sources, Lombok classes that are not open, Gradle processor-project outputs and compile options, unreported unchecked files and module-id collisions in the `javac` server. A fresh attributed `javac` result now owns compile errors in the editor and Problems, stale results refresh when dependencies change, and one banner names unresolved dependencies or unbuilt generated code. Native Lombok gaps and library-module imports remain.

### C. Completion
Source: `Sources/JavaIntelligence/Completion`, `Sources/Penumbra/EditorIntelligenceAdapter`. Last recorded quality (gson and jackson-core, one-character prefix): Recall@1 55.6%, Recall@8 93.7%, MRR 0.704. Not re-run here. Missing keywords and override stubs that may not compile are the main gaps.

### D. Navigation and search
Source: `Sources/JavaIntelligence/{Navigation,References,Hierarchy,Structural}`, app `Workspace/IDEPaletteController.swift`. Go to Implementation skips library types, lambdas and method references; Find Usages appears only when the whole search ends.

### E. Refactoring
Source: `Sources/JavaIntelligence/Refactoring`, app `Workspace/IDEWorkspaceEditApplier.swift`. Encapsulate Field, Inline Method, Inline Variable, the extract refactorings, Move Class, Safe Delete and Optimize Imports now pass behavior tests that compile and run the program before and after (see `FINDINGS.md`). Refusals replace several transformations IntelliJ performs with a conflict dialog.

### F. Inspections and quick fixes
Source: `Sources/JavaIntelligence/{Inspections,CodeActions}`. The earlier audit reported no false positives for the two compiler-shaped rules on 168 compiling files.

### G. Debugging
Source: app `Debug`, `Tools/JavaDebugAdapter`. Earlier audit: conditional, field, method and exception breakpoints, evaluate, Smart Step Into and attach passed.

### H. Spring Boot
Source: `Sources/SpringIntelligence`, app `Spring`. Tests: `Tests/PenumbraTests/SpringIntelligence`.

### I. Gradle and build
Source: `Sources/JavaIntelligence/{Gradle,Maven}`, app `Projects`, `Run`, `Languages`. Earlier audit: build errors in Problems open at the right line and column.

### J. Git
Source: `Packages/GitIntelligence`, app `Git`, `GitWorkspace`, `Diff`, `LocalHistory`. Earlier audit: hunk staging and Local History restore measured.

### K. Database
Source: `Packages/DatabaseKit`, app `Database`.

### L. AI agents
Source: `Packages/AgentKit*`, app `Agent`, `MCPServer`. CI never runs paid agents.

### M. Language servers
Source: `Sources/EditorIntelligenceLSP`, app `LanguageServers`.

### N. macOS experience
Source: app `DesignSystem`, `Settings`, `Explorer`, `Workspace`.

### O. Reliability and security
Source: `Packages/SubprocessKit`, app `Projects/IDEProjectTrustGate.swift`, `Recovery`. Repository Git config is already neutralized and non-UTF-8 diff saves are refused. Deeply nested Java no longer overflows analysis or editor tree walks (`REL-001` to `REL-003`; `JavaDeepChainTests`, `JavaStackTests`, `DeepTreeWalkTests`).
