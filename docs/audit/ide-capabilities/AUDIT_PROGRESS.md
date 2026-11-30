# Audit progress

**Current phase: inventory reconciliation and Phase A tracing. Audit incomplete.**

## Completed

- Read the complete supplied audit prompt and previous baseline; retained revision and dirty-tree observations.
- Created initial CSV and Markdown inventories (573 rows, all UNVERIFIED). IDs are assigned within each domain. The initial inventory needs reconciliation: advertised providers and configured language servers have not been enumerated, compound features and cross-cutting acceptance checks need further inspection, and MongoDB applicability has not been confirmed by a product owner. No rows have been excluded as N/A.
- Read root architecture instructions and CI workflow sections. Located editor adapter, Java completion wiring and representative component tests.

## Remaining

- Finish and reconcile inventory; trace and verify Phase A (ED, CI, NV, RF, WS). Then assess B (BS, DB, TS, VC, TM), C (DT, FW, AI, PF, AR), D (UT, EX, PE, UX/accessibility), and E (language matrix, scores, reports and roadmap).
- Run current-source builds and deterministic tests under repository CI safeguards, preserving logs and exit codes; execute production-entry integration and GUI workflows; collect release-mode measurements; audit security and lifecycle behavior.
- Finish all reports required by the prompt and evidence links for each row. Initial placeholders are not findings and do not establish feature absence.

## Evidence and commands

- Original prompt: `/Users/alex/Downloads/UMBRA_IDE_CAPABILITY_AUDIT_PROMPT.md`; prior observations: `BASELINE_INCOMPLETE.md`.
- `git status --short --branch`: main, modified Package.swift, audit directory untracked.
- `cat CLAUDE.md`; `sed -n '50,180p' .github/workflows/editor-ci.yml`; `rg` for editor adapter and Java completion. These are static observations, not evidence of working workflows.
- `python3 /tmp/umbra_inventory.py` generated both matrix formats. Script is a temporary audit artifact; CSV is the durable inventory.
- Prior `swift test --skip-build` was interrupted (130) and is not a passing baseline.

## Blockers and limitations

CPU and memory sysctl query was denied in the earlier sandbox. GUI availability and test prerequisites have not been established; no claim of an environment blocker is made for the outstanding audit. No N/A exclusions approved.

## Deliverables

`CAPABILITY_MATRIX.csv`, `CAPABILITY_MATRIX.md`, this tracker, and prior `BASELINE_INCOMPLETE.md`. All other required reports remain outstanding.

## Focused Phase A test, current source

`swift test --filter 'BlockCommentTextViewTests|BracketNavigationTests|NavigationHistoryTests'` initially exited 1 in the sandbox because Swift could not write `/Users/alex/.cache/clang/ModuleCache`; diagnostic output is in `/tmp/umbra-audit-phase-a-tests.log`. Retried with approved elevated execution: exit 0; debug build completed in 32.27 seconds, followed by 25 selected XCTest cases, 0 failures, 0.223 seconds reported test duration (5 block comment view, 14 bracket navigation, 6 navigation history). The complete successful output was returned in the execution session, not saved to a log. The run gives component-level evidence only; GUI and full acceptance criteria remain unverified. No full baseline suite was run.

## Phase A continued

Traced project search/replace from workspace actions into the search engine, and Java rename from workspace/controller into its provider. Findings and remaining checks are in `PHASE_A_FINDINGS.md`. Phase A remains incomplete.

`swift test --skip-build --filter 'ProjectSearchEngineTests|SearchEverywhereEngineTests|EditorIntelligenceControllerRenameTests|SwiftRefactoringCompileTests|WorkspaceEditTests|TextFileEncodingTests'` ran against the debug test build produced by the preceding current-source focused run. Exit 0; 58 tests, zero failures, 33.824 seconds reported. Full log: `evidence/phase-a-focused.log`. These are component/fixture checks, not GUI acceptance. Test groups overlap the earlier focused run only in their underlying build, not their selected test classes; do not treat them as a complete suite.

The inventory now includes 17 individually configured language servers (EX-020–EX-036), based on the catalog and dedicated Swift, TypeScript and Python configuration sources; presence is E1 only. Total initial rows: 590. Provider variants and inventory reconciliation remain outstanding. A potential unsaved-buffer search gap is documented as an inference with reproduction steps in `PHASE_A_FINDINGS.md`.

A release build was started with `swift build --package-path Umbra -c release --product Umbra > /tmp/umbra-audit-release-build.log 2>&1`; its result must be captured before drawing any build conclusion.

A disposable Swift fixture compiled an unchanged copy of `Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift` and demonstrated that `createFile` follows a symlinked project child and creates a file outside the project. Fixture source and reproduction are saved in `evidence/explorer-symlink-fixture.swift` and `PHASE_A_FINDINGS.md`. The temporary fixture deleted its test directories; GUI reachability and other operations remain unverified.

Release build completed: `swift build --package-path Umbra -c release --product Umbra` exited 0 after 623.32 seconds; full log preserved at `../core-editor/evidence/release-build.log`. Following the user's narrowed request, active work has moved to `../core-editor/`; the broader audit remains incomplete.

2026-11-30: a core-editor recovery fix pass changed recovery code and `WorkbenchDocument` selection state; see `../core-editor/FULL_APP_RECOVERY_VERIFICATION.md` (Recovery fix pass). It does not advance this broader audit's phases, which remain incomplete.
