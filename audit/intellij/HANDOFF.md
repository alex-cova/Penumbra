# Handoff: IntelliJ parity 6/10 to 9/10

Read first: `PLAN_6_TO_9.md` (phases, Phase 0 state), `INTELLIJ_PARITY.md` (scores, gaps), `probe/README.md` (how the window probe works), `Sources/JavaIntelligence/CLAUDE.md` and the root `CLAUDE.md`. Branch: `intellij-parity-phases-a-d`. Last commit when this was written: `3ee7fb76`.

Out of scope: the plugin API and settings import (they cap the project-model score at about 7).

## Rules that apply to everything

- **Commit or push only when the user asks.** Parity scores in `INTELLIJ_PARITY.md` are **not** changed without asking; add notes, not scores.
- **Palette hooks** (`@_spi(Audit)` accessors for Search Everywhere and recent files) need the user's go-ahead before anyone builds them.
- The backlog board (`https://github.com/users/alex-cova/projects/2`) is public: class names and plain descriptions only. No personal details in any external request.
- Libraries (`Sources/Penumbra`, `EditorIntelligence`, `JavaIntelligence`) must not depend on Umbra and must stay App Store safe. Nothing under typing, layout or scrolling paths may do work proportional to document size (`docs/PERFORMANCE_RULES.md`).
- Run `swift test` with `caffeinate -u -d -i -s` and the display on. Debug timings prove nothing: measure on Release.

## State

**Done and committed**

| Phase | Result |
| --- | --- |
| 0 | Window probe (`Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift` and `audit/intellij/probe/run_probe.py`). Items 7, 8, 9 and 11 of the plan's Phase 0 list are done; see the plan for the rest |
| 1 | Error-tolerant stored reference graph (partial scope: sound members stored, damaged members resolved on demand, unbalanced braces stay unstored) |
| 2 | Compiler errors in the buffer: the warm javac server feeds keyed diagnostics. 17 key-driven quick fixes in `Sources/JavaIntelligence/CodeActions/JavaCompilerCreateFixes.swift` and `JavaCompilerEditFixes.swift`, dispatched from `JavaCompilerQuickFixes.swift`. All driven through the real Alt+Enter panel on Release, on a plain folder and a one-module Gradle project. Edit to compiler error 356 ms (plain), 372 ms (Gradle). On balatro4j: warm median 455 ms, three fixes applied |
| Misc | The "Gradle sync failed" notification now names the cause (`IDEGradleProjectSystem.syncFailedSummary`) |

**Open inside Phase 2**

- No quick fix for: a wrong argument *type* with the right count; access or abstract errors whose declaration is in another file (a code action edits one document); `cant.resolve` of a field or class (only imports and local variables are offered).
- `Functions.java` in balatro4j reports two `java-syntax` problems (lines 16 and 84) before any edit. Not investigated; could be false positives in the syntax diagnostics.
- Main-thread stalls in the balatro4j run: worst 573 ms, 5 over 200 ms. Not attributed (Phase 9 material).
- The probe's "offered after" numbers near 1.9 to 2.0 s are retry artifacts, not latencies. The time for a marker to clear is unmeasured.

**Not started: Phases 3 to 9** (table in `PLAN_6_TO_9.md`)

| Phase | Work |
| --- | --- |
| 3 Inspection depth | Nullness summaries beyond one cross-file case (package defaults, `@Contract`, provably un-overridden public methods; gap 2); rule changes such as `unreachable-code` on a folded branch |
| 4 Refactoring completeness | Drive the refactoring transaction and undo in the window, fix what it finds (gap 4). Known finding: undo leaves an open background tab renamed and dirty (Phase 0 item 12, cause read from code only: `openBufferText` sees an empty model text for an open tab that is not showing) |
| 5 Navigation and search | Type filters on structural search (gap 5); Search Everywhere and recent files verified (needs the palette-hook go-ahead). Finding: go to definition does nothing with the caret right after an identifier (item 13) |
| 6 Run, test, debug | Gutter run and test, clickable errors in consoles, debugger surfaces. Known gap: a lone `main` cannot be debugged (`JavaRunConfiguration.supportsDebugLaunch` is false for `.singleFile`; `debug-single-file` records it, invert its check when fixed). Remaining debugger panes and Swift/TypeScript debugging are listed in Phase 0 items 2 and 3 |
| 7 Formatter and VCS | Formatter ranges on a broken file, rearrange, shelve (gaps 6, 8, 9) |
| 8 Project model | Whatever is reachable without a plugin API or settings import. One concrete lead: warn when the chosen JDK is newer than the wrapper's Gradle supports (the selection already caps by wrapper version and retries lower; the gap is only when no lower JDK is visible) |
| 9 Responsiveness | Main-thread stalls, typing during indexing, cold start. Start from the 573 ms stall above |

**Phase 0 leftovers** (plan items 1 to 6, 10, 12 to 15, 17): rows still Unverified, a Release run of the older Debug-only scenarios, and updating `INTELLIJ_PARITY.md` when Phase 0 closes. Each has its reason in the plan.

## How to work

**Library tests:** `caffeinate -u -d -i -s swift test --filter <Suite>` at the root. App tests: `swift test --package-path Umbra --filter <Suite>`. A test belongs in `UmbraTests` only if it imports `Umbra` or an app-only module.

**Probe** (drives the real window; needs the display on):

```
python3 -I audit/intellij/probe/run_probe.py --release --scenario <name> [--no-build] [--fixture <project>] [--timeout <s>]
```

- A Release build takes about 8 minutes. Run long commands in the background; the foreground limit is 600 s.
- `--no-build` reuses the last Release binary, but a change to `IDEAuditProbe.swift` or app code needs a build.
- Scenarios: `quick-fixes`, `quick-fixes-more`, `quick-fixes-rest`, each with a `-gradle` variant, `error-latency` (+ `-gradle`), plus older ones listed in the README. Opt-in scenarios needing `--fixture`: `real-project`, `real-project-errors`, `cold-launch`.
- **Set `JAVA_HOME` to a JDK the project's wrapper supports.** The probe isolates `HOME`, so Umbra sees only `JAVA_HOME`. With JDK 27 and balatro4j's Gradle 9.4.1 the sync fails (`Unsupported class file major version 71`); JDK 25 works. Gradle scenarios also need `gradle` on the path (the script sets it).
- To add a scenario: a `steps_<name>(project)` function, an `evaluate_<name>(report, project, release)` function, an entry in `SCENARIOS` (or `OPT_IN`), and `SCENARIO_PATH` if it needs Gradle. New probe ops go in `IDEAuditProbe.swift` (compiled only with `DEBUG` or `-DUMBRA_AUDIT_PROBE`).
- A run that hangs leaves `probe-hang-<scenario>-release.txt` and `probe-progress-*.json` in `audit/intellij/logs/`. While a run is in progress its disposable root (project copy, home) is under `$TMPDIR/umbra-audit-probe.*`; it is deleted at the end.
- The real project used so far is `/Users/alex/Developer/balatro4j` (3 modules, 15 dependencies).

## Things that already cost time

- **javac phases:** a parse error hides everything; attribution errors arrive together; flow errors (unreachable, uninitialised, never thrown) appear only when attribution is clean, so they need their own files in a test or probe.
- **The warm server's ranges and messages differ from the CLI's:** it reports `already.defined` over the whole declaration and writes `java.lang.String`. Unit-test both shapes.
- **Tree-sitter Java:** a last statement before `}` with a missing `;` parses as an `ERROR` node wrapping one finished expression.
- **Probe numbers from tiny projects are best cases.** Prefer a real-project run before claiming a number.
- **Edit to compiler error** was 650 ms because two 300 ms waits stacked (the adapter's `contentRefreshDebounce` and the compiler service's idle delay). It is now the Autoreparse Delay plus about 56 to 72 ms on small projects, about 155 ms on balatro4j.
- Do not read a "remove" trial in `error-latency` as a latency: the old marker drops with the edit.

## Suggested order

1. Phase 4 (refactoring undo bug is reproduced and has a hypothesis), then Phase 5's go-to-definition finding: both are concrete bugs with a probe that already reproduces them.
2. Phase 2 leftovers (wrong argument type, `cant.resolve` of a field or class) and the two `java-syntax` problems on `Functions.java`.
3. Phase 9 stall attribution, then Phases 3, 6, 7, 8.

Ask the user before: building palette hooks, changing any score, committing or pushing.
