# Phase A — working notes (incomplete)

These are scoped observations, not completion of Phase A or application-level verification. Refer to `CAPABILITY_MATRIX.csv` for statuses.

## Project search and replace (ED-015, ED-016)

`IDEWorkspace.runFindInFiles()` validates the root, query, regex and mask, obtains Git-visible paths, and calls the intelligence controller (`Umbra/Sources/Umbra/Workspace/IDEWorkspace+FindInFiles.swift:42`). The controller owns a `ProjectSearchEngine` (`Sources/Penumbra/EditorIntelligenceAdapter/EditorIntelligenceController.swift:283`); the engine enumerates candidate files and scans them with a default limit of 2,000 results, checking task cancellation (`Sources/EditorIntelligence/Search/ProjectSearchEngine.swift:116`, `:156`). The app uses a generation when storing results, but actual cancellation and stale-result behavior in the GUI need verification.

Replace uses the same search to identify files, obtains open buffer text when available, builds a plan and presents a diff preview, and checks for stale edits before applying (`IDEWorkspace+FindInFiles.swift:86`, `:124`, `:171`, `:177`). The source reports when the result limit is reached and when files cannot be read as UTF-8 (`:150`); therefore an unrestricted replacement is not necessarily exhaustive. Verify mixed encodings, dirty buffers, >2,000 matches, cancellation and undo in a disposable workspace before judging the workflow. `ProjectSearchEngineTests` has 25 passing component cases in the currently running focused test; the suite itself is not yet complete.

## Semantic rename (RF-001)

The workspace dispatches rename (`Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift:1736`); the controller prepares the target, requests a name, asks the provider for a plan, and presents it (`Sources/Penumbra/EditorIntelligenceAdapter/EditorIntelligenceController.swift:846`). Java support constructs `JavaRenameProvider` (`Umbra/Sources/Umbra/Intelligence/IDEJavaSupport.swift:278`). The provider checks for Java and resolves local, type, method and field symbols (`Sources/JavaIntelligence/Refactoring/JavaRenameProvider.swift:40`). This trace does not prove cross-module completeness, conflict handling, open-buffer safety, compile correctness, or GUI undo. Run representative Java and Swift production-path fixtures before classifying the full feature.

## Other Phase A work

ED, CI, NV, RF and WS are not yet fully traced; see the matrix for every remaining ID. The initial inventory itself still requires reconciliation, including advertised language and provider variants.

The candidate search is disk-based: `EditorIntelligenceController.searchProject` directly calls `ProjectSearchEngine.search` (`Sources/Penumbra/EditorIntelligenceAdapter/EditorIntelligenceController.swift:1810`), while replacement reads open-buffer text only after disk search has selected candidate files (`IDEWorkspace+FindInFiles.swift:114`). Consequently a match that exists only in an unsaved buffer may not make that file a candidate; this is a static inference, not a reproduced defect. Verify by opening a file whose saved contents lack a unique term, adding the term without saving, and searching/replacing the term in the project.

`Umbra/Tests/UmbraTests/IDEReplaceInFilesTests.swift:6` describes a stand-in workspace with no open editors; cases at lines 114–175 cover disk replacement, regex, stale plans, selection and an outside-project path. Those tests have not yet been run in this audit and do not resolve the dirty-buffer question.

## Workspace trust (WS-015)

Gradle synchronization has a trust store and a request/decline branch (`Umbra/Sources/Umbra/Projects/IDEGradleProjectSystem.swift:400`). SourceKit server configuration also documents a trust prerequisite (`Umbra/Sources/Umbra/LanguageServers/IDESourceKitServer.swift:7`). These are subsystem-specific controls; they do not establish a single workspace-wide security boundary. Test untrusted project opening, Gradle execution, language-server launch and agent tools separately without changing the user's trust configuration.

## Explorer file operations (WS-002)

`IDEFileOperations` implements create, move, rename, duplicate and trash and checks paths against the project root (`Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift:38`, `:68`, `:86`, `:100`, `:110`, `:136`). The boundary check uses `standardizedFileURL`, not explicit symlink resolution. This warrants a disposable symlink fixture to establish whether a target under a symlinked directory can modify a location outside the root; the source observation alone does not establish an exploitable vulnerability. Also check recovery if the second move of a case-only rename fails after the temporary move (`:72`).

**Reproduced service-level boundary bypass (high impact potential; GUI reachability unverified).** A disposable fixture compiled an unchanged copy of `IDEFileOperations.swift` with `evidence/explorer-symlink-fixture.swift`: it created `project/link` pointing to a sibling `outside` directory, called `createFile(in: link, name: "audit-only.txt")`, and observed `Created outside project: true`. Both directories and the file were temporary and removed by the fixture. The check at `IDEFileOperations.swift:136` compares standardized paths without resolving symlinks. Reproduce from the repository root by copying `IDEFileOperations.swift` and the fixture to a fresh temporary directory as `IDEFileOperations.swift` and `main.swift`, then `swiftc -module-cache-path <temp>/cache <temp>/IDEFileOperations.swift <temp>/main.swift -o <temp>/check` and run `<temp>/check`. Test Explorer reachability and other operations independently. Hardening should account for symlink races as well as resolved paths; this audit does not prescribe a complete fix.

## Update 2026-12-07 (revision 2bd98d9d)

- Unsaved-buffer project search (ED-015, ED-016): **resolved**. `IDEWorkspace+FindInFiles.swift` passes the unsaved buffers into both search and replace, and `ProjectSearchEngine` searches that text instead of the disk copy. `IDEFindInFilesUnsavedTests` (2 cases) passed in the baseline Umbra run. The earlier paragraph describing the gap is historical.
- Explorer symlink escape (WS-002): still reproduces (`evidence/baseline/explorer-symlink-rerun.log`).

- WS-002 reachability (2026-12-07): the Explorer tree reads `.isDirectoryKey`, which is false for a symlink (`evidence/baseline/explorer-symlink-kind.log`), so New File/New Folder never target a symlinked folder. Severity is reduced to a defence-in-depth defect. Rename/move from workspace edits still use the unresolved check. The same behaviour means symlinked folders cannot be browsed (WS-001).

## Fixes after the baseline (2026-12-08, uncommitted)

The owner asked for the defects to be fixed, which departs from the audit's no-production-changes rule.

- WS-002: `IDEFileOperations` resolves symlinks before deciding a location is inside the project, and rejects `..`.
- WS-001: symlinked folders browse in the Explorer and breadcrumb menu, loaded only while expanded.
- Tests: `Umbra/Tests/UmbraTests/IDEExplorerSymlinkTests.swift` (9 cases). Full Umbra suite with window-server tests: 3826 XCTest, 0 failures, 59 skipped; 76 Swift Testing passed (`evidence/symlink-fix/umbra-test.log`).
- Still open: Go to File lists a symlinked folder as a file (`IDEPaletteFileIndexer.swift:206`). WS-003 (no user-defined excluded folders) is a missing feature and was not addressed.
- The statements above about symlink behaviour describe the baseline revision.
- Go to File (NV-007), fixed 2026-12-08 (uncommitted): symlinked folders are indexed under the link's path instead of being listed as files (`IDEPaletteSymlinkTests`). Full Umbra suite: 3832 XCTest, 0 failures, 59 skipped; 76 Swift Testing passed (`evidence/symlink-fix/umbra-test-2.log`). This closes the "still open" Go to File item above.
- Excluded folders (WS-003), added 2026-12-08 (uncommitted): Mark as Excluded / Cancel Exclusion, saved per project on this Mac (`IDEExcludedFoldersTests`). Full Umbra suite: 3840 XCTest, 0 failures, 59 skipped; 76 Swift Testing passed (`evidence/excluded/umbra-test.log`). Language indexing and inspections do not read the list, so the row stays PARTIAL. This supersedes the "was not addressed" note above.
- Excluded folders in language indexing (WS-003), 2026-12-08 (uncommitted): the Java, Swift, TypeScript and Spring indexes and batch inspections leave them out. Library suite: 6559 XCTest, 0 failures, 29 skipped, plus 20 Swift Testing. Umbra suite: 3841 XCTest, 0 failures, 59 skipped, plus 76 Swift Testing. This supersedes the note above that indexing does not read the list.
