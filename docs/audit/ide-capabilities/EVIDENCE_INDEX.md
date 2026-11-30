# Evidence index — incomplete

These source and test locations are leads, not verification of complete user workflows. All inventory IDs remain UNVERIFIED pending production-path assessment. The mappings below are intentionally limited to evidence actually inspected.

- ED-005 (undo), ED-019 (block commenting): prior interrupted test output showed `BlockCommentTextViewTests.testIsOneUndoStepAcrossCarets` passing; the run was interrupted, its artifacts may be stale, and no complete suite result exists.
- ED-007 (bracket matching): `Tests/PenumbraTests/BracketNavigationTests.swift:9` contains targeted tests. The bounded-window case begins at line 66; no GUI verification is implied.
- NV-010 and NV-011 (back/forward): `Tests/PenumbraTests/NavigationHistoryTests.swift:26` tests the history model. UI and persistence remain unverified.
- RF-001 (workspace-wide rename): `Sources/Penumbra/EditorIntelligenceAdapter/EditorIntelligenceController.swift:795` contains rename preview, and line 881 plans rename; provider scope and application need verification.
- CI-001 (context-aware completion): `Umbra/Sources/Umbra/Intelligence/IDEJavaSupport.swift:249` constructs `JavaCompletionProvider`, declared in `Sources/JavaIntelligence/Completion/JavaCompletionProvider.swift:29`. This establishes static wiring only, not correctness or language coverage.
- Project search: `Sources/Penumbra/EditorChrome/WorkspaceSearchPanelView.swift:6` and `Sources/Penumbra/EditorIntelligenceAdapter/EditorIntelligenceController.swift:3286` establish UI and presentation components; engine and end-to-end behavior remain to be traced.

Environment and incomplete earlier run: `BASELINE_INCOMPLETE.md`; current status: `AUDIT_PROGRESS.md`. Evidence for all other IDs remains to be collected.

Current-source focused run: `swift test --filter 'BlockCommentTextViewTests|BracketNavigationTests|NavigationHistoryTests'` completed with 25 tests, zero failures, after a debug build. This elevates the relevant tested components to E2; it does not establish E4 GUI workflows. The initial sandbox attempt failed due to compiler cache permissions (`/tmp/umbra-audit-phase-a-tests.log`).

- ED-015 / ED-016: `PHASE_A_FINDINGS.md` traces the app search and replace flow; `evidence/phase-a-focused.log` records 25 passing ProjectSearchEngineTests, including regex, oversized files and default symlink handling. App replacement was not exercised by these tests.
- NV-006: five `SearchEverywhereEngineTests` passed in the same log; palette interaction remains unverified.
- RF-001: eight `EditorIntelligenceControllerRenameTests` passed in the same log; Java provider wiring and implementation are traced in `PHASE_A_FINDINGS.md`; workspace-wide behavior is not established.
- RF-002 / RF-003 / RF-004: `SwiftRefactoringCompileTests` passed in the same log; inspect individual fixtures and the application path before drawing general language or semantic conclusions.
- Encoding and edit engine checks: 13 `TextFileEncodingTests` and six `WorkspaceEditTests` passed in the same log; they do not establish all application save or multi-file undo workflows.
- ED-015 / ED-016: disk-based candidate selection may miss terms introduced only in unsaved buffers; the inference and a reproduction procedure are documented in `PHASE_A_FINDINGS.md`.
- WS-002: `PHASE_A_FINDINGS.md` documents a reproduced service-level symlink boundary bypass; reproducible fixture: `evidence/explorer-symlink-fixture.swift`; production implementation: `Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift:136`. GUI reachability not verified.
