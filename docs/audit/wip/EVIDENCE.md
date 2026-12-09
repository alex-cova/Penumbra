# Evidence

Current verification artifacts are in `/tmp/umbra-wip-audit/`. The reproduction commands and decisive outputs are recorded in this report set. Historical raw app-window and baseline logs are indexed in [the capability evidence index](../ide-capabilities/EVIDENCE_INDEX.md).

## Git inventory

`git status --porcelain=v1 -uall`

```text
 M Packages/SubprocessKit/CLAUDE.md
 M Packages/SubprocessKit/Sources/SubprocessKit/Subprocess.swift
 M Packages/SubprocessKit/Sources/SubprocessKit/SubprocessRequest.swift
 M Packages/SubprocessKit/Tests/SubprocessKitTests/SpawnTests.swift
 M Sources/EditorIntelligence/CLAUDE.md
 M Sources/EditorIntelligence/Indexing/SourceFileIndex.swift
 M Sources/EditorIntelligence/Languages/LanguageService.swift
 M Sources/EditorIntelligence/Languages/LanguageServiceRegistry.swift
 M Sources/EditorIntelligence/Search/ProjectSearchEngine.swift
 M Sources/EditorIntelligenceLSP/LSPServerCapabilities.swift
 M Sources/EditorIntelligenceLSP/LanguageServerClient.swift
 M Sources/JavaIntelligence/Refactoring/JavaExtractVariable.swift
 M Sources/JavaIntelligence/References/JavaUsageCandidateSource.swift
 M Sources/JavaIntelligence/Scanning/JavaSourceStampScan.swift
 M Sources/JavaIntelligence/Scanning/SourceRoot.swift
 M Sources/JavaIntelligence/Semantics/JavaExpressionTyper.swift
 M Sources/JavaIntelligence/Structural/JavaStructuralSearch.swift
 M Sources/JavaIntelligence/Testing/JUnitXMLReportParser.swift
 M Sources/JavaIntelligence/Testing/JavaTestIndex.swift
 M Sources/Penumbra/EditorIntelligenceAdapter/InlineCompletionController.swift
 M Sources/Penumbra/TextView/CommandPalette/CommandPaletteController.swift
 M Sources/Penumbra/TextView/Core/TextInputView+Accessibility.swift
 M Sources/Penumbra/TextView/Core/TextInputView.swift
 M Sources/Penumbra/TextView/Core/TextView.swift
 M Sources/Penumbra/TextView/Find/FindPanelController.swift
 M Sources/Penumbra/TextView/Find/FindPanelTarget.swift
 M Sources/Penumbra/TextView/Highlight/BracketMatchingController.swift
 M Sources/Penumbra/TextView/Keymap/Keymap+Overrides.swift
 M Sources/Penumbra/TextView/LineController/LineController.swift
 M Sources/SpringIntelligence/SpringEndpointProviders.swift
 M Sources/SpringIntelligence/SpringWorkspaceIndexer.swift
 M Sources/SwiftIntelligence/Inspections/Batch/SwiftInspectionScope.swift
 M Sources/SwiftIntelligence/SwiftAnalysis.swift
 M Sources/SwiftIntelligence/Xcode/XcodeTestCommand.swift
 M Sources/TypeScriptIntelligence/TypeScriptAnalysis.swift
 M Tests/PenumbraTests/CommandPaletteControllerTests.swift
 M Tests/PenumbraTests/EditorAccessibilityTests.swift
 M Tests/PenumbraTests/FindPanelControllerTests.swift
 M Tests/PenumbraTests/InlineCompletionTests.swift
 M Tests/PenumbraTests/JavaIntelligence/JUnitXMLReportParserTests.swift
 M Tests/PenumbraTests/JavaIntelligence/JavaExtractVariableTests.swift
 M Tests/PenumbraTests/JavaIntelligence/JavaMemberRenameTests.swift
 M Tests/PenumbraTests/LSPFakeServerTests.swift
 M Tests/PenumbraTests/StructuralBracketHighlightTests.swift
 M Umbra/CLAUDE.md
 M Umbra/Sources/Umbra/App/IDEMenuShortcuts.swift
 M Umbra/Sources/Umbra/App/IDESharedServices.swift
 M Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift
 M Umbra/Sources/Umbra/Completion/IDEInlineCompletionService.swift
 M Umbra/Sources/Umbra/Debug/DAPDebugSession.swift
 M Umbra/Sources/Umbra/Debug/JavaDebugSession.swift
 M Umbra/Sources/Umbra/Debug/LLDBDAPSpike.swift
 M Umbra/Sources/Umbra/Diagrams/IDESwiftPMDiagram.swift
 M Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift
 M Umbra/Sources/Umbra/Explorer/IDEFileTreeView.swift
 M Umbra/Sources/Umbra/Explorer/IDEFlattenedPackages.swift
 M Umbra/Sources/Umbra/Explorer/IDEPaletteFileIndexer.swift
 M Umbra/Sources/Umbra/Explorer/IDEProjectModel.swift
 M Umbra/Sources/Umbra/Explorer/IDESidebarPanel.swift
 M Umbra/Sources/Umbra/Git/IDEGitStatus+Remote.swift
 M Umbra/Sources/Umbra/Git/IDEGitStatus.swift
 M Umbra/Sources/Umbra/Intelligence/IDEJavaSupport.swift
 M Umbra/Sources/Umbra/LanguageServers/IDELanguageServerHost.swift
 M Umbra/Sources/Umbra/LanguageServers/IDELanguageServerSettings.swift
 M Umbra/Sources/Umbra/Languages/IDEJavaLanguageService.swift
 M Umbra/Sources/Umbra/Languages/IDESwiftLanguageService.swift
 M Umbra/Sources/Umbra/Languages/IDESwiftModule.swift
 M Umbra/Sources/Umbra/Languages/IDESwiftRunProvider.swift
 M Umbra/Sources/Umbra/Languages/IDETypeScriptLanguageService.swift
 M Umbra/Sources/Umbra/Languages/IDEXcodeRunProvider.swift
 M Umbra/Sources/Umbra/Panels/IDEFindInFilesModel.swift
 M Umbra/Sources/Umbra/Panels/IDEProblemsStore.swift
 M Umbra/Sources/Umbra/Panels/IDETerminalHostRegistry.swift
 M Umbra/Sources/Umbra/Panels/IDETerminalPanel.swift
 M Umbra/Sources/Umbra/Panels/IDETestResultsPanel.swift
 M Umbra/Sources/Umbra/Projects/IDEMavenProjectSystem.swift
 M Umbra/Sources/Umbra/Projects/IDESwiftPMProjectSystem.swift
 M Umbra/Sources/Umbra/Projects/IDEXcodeProjectSystem.swift
 M Umbra/Sources/Umbra/Projects/SwiftBuildOutputParser.swift
 M Umbra/Sources/Umbra/Settings/IDEKeybindingFile.swift
 M Umbra/Sources/Umbra/Settings/IDEKeybindingProblemsSection.swift
 M Umbra/Sources/Umbra/Settings/IDEPreferences.swift
 M Umbra/Sources/Umbra/Swift/IDESwiftSupport.swift
 M Umbra/Sources/Umbra/Terminal/GhosttyTerminalView.swift
 M Umbra/Sources/Umbra/TypeScript/IDETypeScriptSupport.swift
 M Umbra/Sources/Umbra/Workspace/IDEBreadcrumbMenu.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace+DebugSession.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace+Debugger.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace+FindInFiles.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace+Run.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace+RunAvailability.swift
 M Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift
 M Umbra/Tests/UmbraTests/DAPDebugSessionTests.swift
 M Umbra/Tests/UmbraTests/IDEFindInFilesUnsavedTests.swift
 M Umbra/Tests/UmbraTests/IDEGitStatusRemoteTests.swift
 M Umbra/Tests/UmbraTests/IDEGradleInstrumentedRerunTests.swift
 M Umbra/Tests/UmbraTests/IDEKeybindingFileTests.swift
 M Umbra/Tests/UmbraTests/IDEMavenProjectSystemTests.swift
 M Umbra/Tests/UmbraTests/IDESQLiteSourceTests.swift
 M Umbra/Tests/UmbraTests/IDESwiftPMProjectSystemTests.swift
 M Umbra/Tests/UmbraTests/IDESwiftRunProviderTests.swift
 M Umbra/Tests/UmbraTests/IDEXcodeTestFlowTests.swift
 M Umbra/Tests/UmbraTests/JavaDebugSessionConsoleTests.swift
 M audit/intellij/fixture-project/debug-sample/PauseHere.java
 M audit/intellij/probe/README.md
 M audit/intellij/probe/run_probe.py
 M docs/audit/ide-capabilities/AUDIT_PROGRESS.md
 M docs/audit/ide-capabilities/CAPABILITY_MATRIX.csv
 M docs/audit/ide-capabilities/CAPABILITY_MATRIX.md
 M docs/audit/ide-capabilities/PHASE_A_FINDINGS.md
?? Sources/EditorIntelligence/Indexing/ExcludedSourceFolders.swift
?? Tests/PenumbraTests/ExcludedSourceFoldersTests.swift
?? Tests/PenumbraTests/SwiftIntelligence/SwiftCompletionQualityTests.swift
?? Tests/PenumbraTests/SwiftIntelligence/SwiftElidedCompletionTests.swift
?? Umbra/Sources/Umbra/Explorer/IDEExcludedFolderStore.swift
?? Umbra/Tests/UmbraTests/IDEExcludedFoldersTests.swift
?? Umbra/Tests/UmbraTests/IDEExplorerSymlinkTests.swift
?? Umbra/Tests/UmbraTests/IDEInlineCompletionServiceTests.swift
?? Umbra/Tests/UmbraTests/IDEPaletteSymlinkTests.swift
?? docs/audit/ide-capabilities/PERFORMANCE_BENCHMARKS.md
?? docs/audit/ide-capabilities/TEST_VERIFICATION.md
?? docs/audit/ide-capabilities/tools/matrix.py
?? docs/audit/wip/REPOSITORY_STATE.md
```

`git diff --cached --name-status`

```text
(empty)
```

`git diff --name-status origin/development HEAD`

```text
M	Packages/GitIntelligence/Sources/GitIntelligence/GitRepository+Remotes.swift
A	Packages/GitIntelligence/Tests/GitIntelligenceTests/GitRemoteDetailsTests.swift
M	Sources/JavaIntelligence/Navigation/JavaAttachedSources.swift
M	Umbra/Sources/Umbra/App/IDEWelcomeView.swift
M	Umbra/Sources/Umbra/App/Menus/IDEFileMenu.swift
M	Umbra/Sources/Umbra/Git/IDEGitSheetViews.swift
M	Umbra/Sources/Umbra/Git/IDEGitSheets.swift
M	Umbra/Sources/Umbra/Git/IDEGitStatus.swift
M	Umbra/Sources/Umbra/Git/IDEWorkspace+GitSetup.swift
A	Umbra/Sources/Umbra/GitHub/Browse/GitHubAccountHints.swift
A	Umbra/Sources/Umbra/GitHub/Browse/GitHubBrowseTypes.swift
A	Umbra/Sources/Umbra/GitHub/Browse/IDEGitHubBlobFiles.swift
A	Umbra/Sources/Umbra/GitHub/Browse/IDEGitHubBrowseModel.swift
A	Umbra/Sources/Umbra/GitHub/Browse/IDEGitHubBrowseSheet.swift
A	Umbra/Sources/Umbra/GitHub/Browse/IDEWorkspace+GitHubBrowse.swift
A	Umbra/Sources/Umbra/GitHub/GitHubFailure.swift
A	Umbra/Sources/Umbra/GitHub/GitHubInstallation.swift
D	Umbra/Sources/Umbra/GitHub/GitHubMetadataClient.swift
A	Umbra/Sources/Umbra/GitHub/GitHubReadClient.swift
M	Umbra/Sources/Umbra/GitHub/GitHubRemote.swift
A	Umbra/Sources/Umbra/GitHub/GitHubRoute.swift
M	Umbra/Sources/Umbra/GitHub/GitHubTransport.swift
M	Umbra/Sources/Umbra/GitHub/IDEGitHubAccounts.swift
M	Umbra/Sources/Umbra/GitHub/IDEGitHubToolWindow.swift
M	Umbra/Sources/Umbra/GitHub/IDEGitHubWorkspaceModel.swift
A	Umbra/Sources/Umbra/GitHub/Publish/GitHubPublishTypes.swift
A	Umbra/Sources/Umbra/GitHub/Publish/IDEGitHubPublishModel.swift
A	Umbra/Sources/Umbra/GitHub/Publish/IDEGitHubPublishSheet.swift
A	Umbra/Sources/Umbra/GitHub/Publish/IDEGitHubPublishWorkspace.swift
A	Umbra/Sources/Umbra/GitHub/Publish/IDEWorkspace+GitHubPublish.swift
M	Umbra/Sources/Umbra/Workspace/IDEProjectWatcher.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift
M	Umbra/Tests/UmbraTests/GitHub/GitHubAuthorizationTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubBrowseTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubDiscoveryTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubInstallationTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubPublishTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubReadClientTests.swift
A	Umbra/Tests/UmbraTests/GitHub/GitHubTestSupport.swift
A	Umbra/Tests/UmbraTests/GitHub/IDEGitHubPublishWorkspaceTests.swift
M	docs/github/PROGRESS.md
A	docs/github/SMOKE_TEST.md
```

`git diff --name-status HEAD`

```text
M	Packages/SubprocessKit/CLAUDE.md
M	Packages/SubprocessKit/Sources/SubprocessKit/Subprocess.swift
M	Packages/SubprocessKit/Sources/SubprocessKit/SubprocessRequest.swift
M	Packages/SubprocessKit/Tests/SubprocessKitTests/SpawnTests.swift
M	Sources/EditorIntelligence/CLAUDE.md
M	Sources/EditorIntelligence/Indexing/SourceFileIndex.swift
M	Sources/EditorIntelligence/Languages/LanguageService.swift
M	Sources/EditorIntelligence/Languages/LanguageServiceRegistry.swift
M	Sources/EditorIntelligence/Search/ProjectSearchEngine.swift
M	Sources/EditorIntelligenceLSP/LSPServerCapabilities.swift
M	Sources/EditorIntelligenceLSP/LanguageServerClient.swift
M	Sources/JavaIntelligence/Refactoring/JavaExtractVariable.swift
M	Sources/JavaIntelligence/References/JavaUsageCandidateSource.swift
M	Sources/JavaIntelligence/Scanning/JavaSourceStampScan.swift
M	Sources/JavaIntelligence/Scanning/SourceRoot.swift
M	Sources/JavaIntelligence/Semantics/JavaExpressionTyper.swift
M	Sources/JavaIntelligence/Structural/JavaStructuralSearch.swift
M	Sources/JavaIntelligence/Testing/JUnitXMLReportParser.swift
M	Sources/JavaIntelligence/Testing/JavaTestIndex.swift
M	Sources/Penumbra/EditorIntelligenceAdapter/InlineCompletionController.swift
M	Sources/Penumbra/TextView/CommandPalette/CommandPaletteController.swift
M	Sources/Penumbra/TextView/Core/TextInputView+Accessibility.swift
M	Sources/Penumbra/TextView/Core/TextInputView.swift
M	Sources/Penumbra/TextView/Core/TextView.swift
M	Sources/Penumbra/TextView/Find/FindPanelController.swift
M	Sources/Penumbra/TextView/Find/FindPanelTarget.swift
M	Sources/Penumbra/TextView/Highlight/BracketMatchingController.swift
M	Sources/Penumbra/TextView/Keymap/Keymap+Overrides.swift
M	Sources/Penumbra/TextView/LineController/LineController.swift
M	Sources/SpringIntelligence/SpringEndpointProviders.swift
M	Sources/SpringIntelligence/SpringWorkspaceIndexer.swift
M	Sources/SwiftIntelligence/Inspections/Batch/SwiftInspectionScope.swift
M	Sources/SwiftIntelligence/SwiftAnalysis.swift
M	Sources/SwiftIntelligence/Xcode/XcodeTestCommand.swift
M	Sources/TypeScriptIntelligence/TypeScriptAnalysis.swift
M	Tests/PenumbraTests/CommandPaletteControllerTests.swift
M	Tests/PenumbraTests/EditorAccessibilityTests.swift
M	Tests/PenumbraTests/FindPanelControllerTests.swift
M	Tests/PenumbraTests/InlineCompletionTests.swift
M	Tests/PenumbraTests/JavaIntelligence/JUnitXMLReportParserTests.swift
M	Tests/PenumbraTests/JavaIntelligence/JavaExtractVariableTests.swift
M	Tests/PenumbraTests/JavaIntelligence/JavaMemberRenameTests.swift
M	Tests/PenumbraTests/LSPFakeServerTests.swift
M	Tests/PenumbraTests/StructuralBracketHighlightTests.swift
M	Umbra/CLAUDE.md
M	Umbra/Sources/Umbra/App/IDEMenuShortcuts.swift
M	Umbra/Sources/Umbra/App/IDESharedServices.swift
M	Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift
M	Umbra/Sources/Umbra/Completion/IDEInlineCompletionService.swift
M	Umbra/Sources/Umbra/Debug/DAPDebugSession.swift
M	Umbra/Sources/Umbra/Debug/JavaDebugSession.swift
M	Umbra/Sources/Umbra/Debug/LLDBDAPSpike.swift
M	Umbra/Sources/Umbra/Diagrams/IDESwiftPMDiagram.swift
M	Umbra/Sources/Umbra/Explorer/IDEFileOperations.swift
M	Umbra/Sources/Umbra/Explorer/IDEFileTreeView.swift
M	Umbra/Sources/Umbra/Explorer/IDEFlattenedPackages.swift
M	Umbra/Sources/Umbra/Explorer/IDEPaletteFileIndexer.swift
M	Umbra/Sources/Umbra/Explorer/IDEProjectModel.swift
M	Umbra/Sources/Umbra/Explorer/IDESidebarPanel.swift
M	Umbra/Sources/Umbra/Git/IDEGitStatus+Remote.swift
M	Umbra/Sources/Umbra/Git/IDEGitStatus.swift
M	Umbra/Sources/Umbra/Intelligence/IDEJavaSupport.swift
M	Umbra/Sources/Umbra/LanguageServers/IDELanguageServerHost.swift
M	Umbra/Sources/Umbra/LanguageServers/IDELanguageServerSettings.swift
M	Umbra/Sources/Umbra/Languages/IDEJavaLanguageService.swift
M	Umbra/Sources/Umbra/Languages/IDESwiftLanguageService.swift
M	Umbra/Sources/Umbra/Languages/IDESwiftModule.swift
M	Umbra/Sources/Umbra/Languages/IDESwiftRunProvider.swift
M	Umbra/Sources/Umbra/Languages/IDETypeScriptLanguageService.swift
M	Umbra/Sources/Umbra/Languages/IDEXcodeRunProvider.swift
M	Umbra/Sources/Umbra/Panels/IDEFindInFilesModel.swift
M	Umbra/Sources/Umbra/Panels/IDEProblemsStore.swift
M	Umbra/Sources/Umbra/Panels/IDETerminalHostRegistry.swift
M	Umbra/Sources/Umbra/Panels/IDETerminalPanel.swift
M	Umbra/Sources/Umbra/Panels/IDETestResultsPanel.swift
M	Umbra/Sources/Umbra/Projects/IDEMavenProjectSystem.swift
M	Umbra/Sources/Umbra/Projects/IDESwiftPMProjectSystem.swift
M	Umbra/Sources/Umbra/Projects/IDEXcodeProjectSystem.swift
M	Umbra/Sources/Umbra/Projects/SwiftBuildOutputParser.swift
M	Umbra/Sources/Umbra/Settings/IDEKeybindingFile.swift
M	Umbra/Sources/Umbra/Settings/IDEKeybindingProblemsSection.swift
M	Umbra/Sources/Umbra/Settings/IDEPreferences.swift
M	Umbra/Sources/Umbra/Swift/IDESwiftSupport.swift
M	Umbra/Sources/Umbra/Terminal/GhosttyTerminalView.swift
M	Umbra/Sources/Umbra/TypeScript/IDETypeScriptSupport.swift
M	Umbra/Sources/Umbra/Workspace/IDEBreadcrumbMenu.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace+DebugSession.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace+Debugger.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace+FindInFiles.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace+Run.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace+RunAvailability.swift
M	Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift
M	Umbra/Tests/UmbraTests/DAPDebugSessionTests.swift
M	Umbra/Tests/UmbraTests/IDEFindInFilesUnsavedTests.swift
M	Umbra/Tests/UmbraTests/IDEGitStatusRemoteTests.swift
M	Umbra/Tests/UmbraTests/IDEGradleInstrumentedRerunTests.swift
M	Umbra/Tests/UmbraTests/IDEKeybindingFileTests.swift
M	Umbra/Tests/UmbraTests/IDEMavenProjectSystemTests.swift
M	Umbra/Tests/UmbraTests/IDESQLiteSourceTests.swift
M	Umbra/Tests/UmbraTests/IDESwiftPMProjectSystemTests.swift
M	Umbra/Tests/UmbraTests/IDESwiftRunProviderTests.swift
M	Umbra/Tests/UmbraTests/IDEXcodeTestFlowTests.swift
M	Umbra/Tests/UmbraTests/JavaDebugSessionConsoleTests.swift
M	audit/intellij/fixture-project/debug-sample/PauseHere.java
M	audit/intellij/probe/README.md
M	audit/intellij/probe/run_probe.py
M	docs/audit/ide-capabilities/AUDIT_PROGRESS.md
M	docs/audit/ide-capabilities/CAPABILITY_MATRIX.csv
M	docs/audit/ide-capabilities/CAPABILITY_MATRIX.md
M	docs/audit/ide-capabilities/PHASE_A_FINDINGS.md
```

`git ls-files --others --exclude-standard`

```text
Sources/EditorIntelligence/Indexing/ExcludedSourceFolders.swift
Tests/PenumbraTests/ExcludedSourceFoldersTests.swift
Tests/PenumbraTests/SwiftIntelligence/SwiftCompletionQualityTests.swift
Tests/PenumbraTests/SwiftIntelligence/SwiftElidedCompletionTests.swift
Umbra/Sources/Umbra/Explorer/IDEExcludedFolderStore.swift
Umbra/Tests/UmbraTests/IDEExcludedFoldersTests.swift
Umbra/Tests/UmbraTests/IDEExplorerSymlinkTests.swift
Umbra/Tests/UmbraTests/IDEInlineCompletionServiceTests.swift
Umbra/Tests/UmbraTests/IDEPaletteSymlinkTests.swift
docs/audit/ide-capabilities/PERFORMANCE_BENCHMARKS.md
docs/audit/ide-capabilities/TEST_VERIFICATION.md
docs/audit/ide-capabilities/tools/matrix.py
docs/audit/wip/REPOSITORY_STATE.md
```

`git branch -avv`

```text
  agent-portable-handoffs                                                        baa5fd0e Add undo close, toasts, copy path and queued-message editing to the agent panel
  chunk3-agents                                                                  c9faf356 Document the rest of Chunk 3 in CLAUDE.md and the capability audit.
  chunk4-agents                                                                  0900015b Document Chunk 4 in CLAUDE.md and the capability audit.
  chunk5-agents                                                                  e990551e Fix CommandPalette and Java inspection test regressions.
* development                                                                    2bd98d9d [origin/development: ahead 7] GitHub: publish a local repository
  execute-plan/162a7a7b-base                                                     81fd5d6e fix: audit findings for TextView, find, folding, and EIP
  execute-plan/162a7a7b-pr-1-add-findtextsource-and-windowed-literal-find-over   27641389 fix: make extend-1 surrogate test actually depend on the pad
  execute-plan/162a7a7b-pr-2-windowed-icu-find-with-left-pad-and-transparent-bou 6c2b27cd fix: address review feedback for Windowed ICU find with left pad and transparent bounds
  execute-plan/162a7a7b-pr-3-stop-the-find-panel-from-materializing-file-backed  125e5f2c Stop the find panel from materializing file-backed buffers
  execute-plan/162a7a7b-pr-4-stream-piece-tree-utf-8-to-disk-with-atomic-replace 40844dd2 fix: drop duplicate PieceTreeContentSnapshot.utf8Length
  execute-plan/162a7a7b-pr-5-textviewwrite-workbenchdocumentsave-compact-after-s 55729bc3 planes
  external-file-changes                                                          a3843c24 Convert the viewport parse window on the main thread.
  fix-split-editor                                                               090a9d47 wip: markdown heading scales, markup highlights, and shared fence aliases.
  fix/markdown-preview-metal-present                                             bba44958 Fix blank markdown preview pane (Metal canvas never presented)
  fix/metal-resize-stretch                                                       7f060224 Bump to 1.6.31.
  java-completion                                                                e4fdd5a3 WIP: Gradle sidebar with task runner, GitIntelligence module, and Metal method separators.
  main                                                                           249be098 [origin/main: behind 18] Merge branch 'main' of github.com:alex-cova/Penumbra
  markdown-preview-perf                                                          8cfcb484 WIP: Speed up Markdown preview and Mermaid rendering
  project-wizard-swift                                                           e4371bbd Add a New Project wizard for Swift and an Xcode project system
  swiftui-preview                                                                dcabb77a Preview views of an Xcode project
  wip/fix-markdown-preview-flaky-tests                                           b39f68fe WIP: Fix flaky markdown preview debounce/highlight tests
+ worktree-agent-a0449222016375e72                                               0900015b (/Users/alex/Developer/Penumbra/.claude/worktrees/agent-a0449222016375e72) Document Chunk 4 in CLAUDE.md and the capability audit.
  remotes/origin/HEAD                                                            -> origin/main
  remotes/origin/claude/admiring-bohr-7zsp1q                                     32764d8f Use IconSize.smallGlyph token for conflict icon in file tree
  remotes/origin/claude/metal-rendering-workflow-vlo0fa                          2f09d6f9 Remove the Metal rendering workflow.
  remotes/origin/claude/umbra-data-race-errors-f1vmdj                            59c18545 Skip notarization for nightly builds
  remotes/origin/codex/umbra-quality-ci-and-saves                                df8e3321 Verify serial XCTest results from the Umbra CI log
  remotes/origin/development                                                     5a6e8b62 Java inspections: analyzeNow runs a queued pass at once and awaits a running one
  remotes/origin/fix/lldbdap-handler-capture                                     71d50840 Fix handler capture in LLDBDAPSpike.accept
  remotes/origin/fix/metal-resize-stretch                                        7f060224 Bump to 1.6.31.
  remotes/origin/main                                                            fbc3a5d2 WIP: Luna geometry contract, CSV column selection, Java reference fix
  remotes/origin/release/1.6.15                                                  5bfa257a Bump version to 1.6.15
```

`git log -12 --oneline`

```text
2bd98d9d GitHub: publish a local repository
f0159f0e Docs: GitHub live smoke test and Phase 2/3 progress
467d88bc GitHub: browse installed repositories and clone one
cf256af2 GitHub: keep the selection across config writes and watch a worktree's shared config
0e9b5afb GitHub: typed failures and App installation access in the sidebar
29b68e2f GitHub: typed read routes and one shared, bounded read client
5499cf5e GitHub tests: shared support file under one serialized suite
5a6e8b62 Java inspections: analyzeNow runs a queued pass at once and awaits a running one
5eaeb011 Inlay hints: cancel an invalidated shared request; measure time to first hint
b5b414cb Docs: Enter with Code Vision rows is within budget
1ad97ae3 Code Vision: an edit refreshes lens room on the lines it wrote, not on every loaded line
045dbe75 Docs: inlay hints release-gate results and what is still open
```

## Baseline reproduction

```sh
mkdir -p /tmp/umbra-wip-audit/baseline-head
git archive 2bd98d9d17646884339a0e367b0a103ad559ee8c | tar -x -C /tmp/umbra-wip-audit/baseline-head
cd /tmp/umbra-wip-audit/baseline-head
CI=1 swift build --package-path Umbra --build-tests -j 4
CI=1 swift test --package-path Umbra --skip-build --filter IDESQLiteSourceTests
CI=1 swift build --build-tests -j 6
CI=1 swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
```

The audit compared the WIP’s real Xcode and DAP assertions by copying each WIP test file to the matching path in the temporary archive after executing the corresponding original test. It used no uncommitted production source in that baseline. The later DAP path probe left all assertions and the source compile invocation intact and changed only the test input, in the copied fixture:

```swift
lineBreakpoints: [source.path.hasPrefix("/var/") ? "/private" + source.path : source.path: [7]]
```

Exact command from that archive:

```sh
env UMBRA_LLDB_DAP=1 swift test --package-path Umbra -j 4 --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
```

## Decisive outputs

| Logs relative to `/tmp/umbra-wip-audit` | Evidence |
| --- | --- |
| `root-tests.log:3713`, `root-highlight-2.log` | Burst incremental fold state contains one extra occurrence each of 277...279, 278...279, 281...282, 284...287 and 285...287. Fresh state contains the same ranges without the extra occurrences. |
| `umbra-tests.log:9521-9522`, `xcode-repeat.log:6-7` | Failed test result source URL and line were nil, expected `FlowAppTests.swift` and line 3. |
| `baseline-xcode-probe.log` | Clean production sources with the new assertion fixture reported `xcodebuild failed; see the Xcode console` and did not populate a failed row. |
| `baseline-sqlite.log:27` | `XCTUnwrap failed: expected non-nil value of type "IDEDatabaseParameterPrompt"`. |
| `umbra-lldb.log`, `umbra-lldb-repeat-*.log`, `baseline-lldb-same.log`, `baseline-lldb-path-probe.log` | The same fixture passes on clean production sources. With WIP or path-only variation the app session ends before the requested stop, `state=terminated frames=[]`, followed by a DAP wait error. |
| `app-probe-editor-basics.log`, `app-probe-excluded-folder.log`, `app-probe-project-replace.log`, `app-probe-xcode-failure.log` | 22 production-window harness assertions passed. Xcode reported one failed method and selected the assertion at line 4. |
| `results/umbra.log` and Swift Testing xUnit files in `results/` | Full Umbra credential-free run and ACP verification. |
| `editor-perf.json`, `editor-perf-check.log`, `gradle-perf-retry.log`, `gradle-selection.log` | Initial absolute budget failures and verified streaming, RSS and selection measurements. |

## Excluded-folder write-failure fixture

Compile `Sources/JavaIntelligence/Storage/FileChangeStamp.swift` as a minimal JavaIntelligence module and link the unchanged `Umbra/Sources/Umbra/Explorer/IDEExcludedFolderStore.swift` with this `main.swift`. Both commands are captured in the execution ledger. The only writes are to a temporary directory.

```swift
import Foundation

let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let file = root.appendingPathComponent("regular-file")
try Data().write(to: file)
let storeURL = file.appendingPathComponent("excluded-folders.json")
let project = root.appendingPathComponent("project")
let store = IDEExcludedFolderStore(storeURL: storeURL)
store.setExcluded(true, folder: project.appendingPathComponent("generated"), project: project)
print(store.folders(project: project).contains("generated"))
print(FileManager.default.fileExists(atPath: storeURL.path))
print(IDEExcludedFolderStore(storeURL: storeURL).folders(project: project).contains("generated"))
```

Observed values `true, false, false`. No test or production file was changed in the working directory.

## Evidence boundaries

Local refs, not newly fetched remote state. The root full suite and Umbra credential-free suite were run from freshly built test products. The isolated clean archive was freshly built for targeted comparisons. The integration branch remote ref supplied the committed Git diff only. Raw logs under the temporary directory can age out. The exact commands and decisive observations in this report retain the comparison even if that occurs. [Test ledger](TEST_VERIFICATION.md) · [Performance methodology](PERFORMANCE_AUDIT.md)

## Workspace preservation

Initial and latest tracked binary diff SHA-256 match, `7ebdbe7d28cbd2e03efed5eb7997a688b616b499cfe4de7c612d2f6e0ac6d469`. The staged diff was empty. All 122 original status entries match when the ten new report paths are omitted. Outputs from all verification runs and the archive builds live in the audit temporary directory or ignored SwiftPM build folders. No branch or index operations were performed.

## Execution ledger

Fields are run, exit status, elapsed wall seconds and command. XCTest and Swift Testing case counts appear in [Test verification](TEST_VERIFICATION.md). The same working directory is used unless the run is labeled baseline or is a temporary fixture. Benchmark logs include non-test exit codes.

```text
gui-preflight	1	0.5	bash Scripts/ci-gui-preflight.sh
root-debug	1	1.0	swift build --build-tests
umbra-debug	1	1.0	swift build --package-path Umbra --build-tests
root-release	1	1.0	swift build -c release --product PerfHarness
umbra-release	1	1.0	swift build --package-path Umbra -c release --product Umbra
root-debug	0	10.2	swift build --build-tests
paid-guard	0	0.0	bash Scripts/refuse-paid-test-variables.sh
stamp-module	0	2.4	swiftc -module-cache-path cache -emit-library -emit-module -module-name JavaIntelligence FileChangeStamp.swift
exclusion-compile	0	2.2	swiftc -swift-version 6 -module-cache-path cache -I . -L . -lJavaIntelligence IDEExcludedFolderStore.swift main.swift -o probe
exclusion-fixture	0	0.8	./probe
gradle-perf	1	9.1	python3 -I Scripts/gradle-log-benchmark.py --sizes 0 100 500
umbra-debug	0	105.7	swift build --package-path Umbra --build-tests
umbra-paid-guard	0	0.0	bash Scripts/refuse-paid-test-variables.sh
baseline-umbra-build	0	752.5	swift build --package-path Umbra --build-tests -j 4
baseline-sqlite	1	21.3	swift test --package-path Umbra --skip-build --filter IDESQLiteSourceTests
umbra-tests	1	918.4	bash Scripts/ci-umbra-tests.sh
sqlite-repeat	0	4.4	swift test --package-path Umbra --skip-build --filter IDESQLiteSourceTests
root-tests	1	1127.4	swift test --skip-build
root-release	0	293.8	swift build -c release --product PerfHarness
umbra-release	0	660.8	swift build --package-path Umbra -c release --product Umbra
hardware	0	0.0	/usr/sbin/sysctl -n hw.model machdep.cpu.brand_string hw.memsize hw.ncpu
root-highlight-1	0	15.2	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
root-highlight-2	1	12.7	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
baseline-xcode	0	29.7	swift test --package-path Umbra --skip-build --filter testRealTemplateTestsPassWithTheRealToolchain
root-highlight-3	0	12.1	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
xcode-repeat	1	43.2	swift test --package-path Umbra --skip-build --filter testRealTemplateTestsPassWithTheRealToolchain
subprocess-tests	0	9.2	swift test --package-path Packages/SubprocessKit
java-ci	0	58.1	bash Scripts/ci-java-tests.sh
umbra-window	0	84.0	env UMBRA_UI_TESTS=1 swift test --package-path Umbra --skip-build --filter 'IDEEditorSplitLayoutTests|IDEEditorSplitMirrorTests|IDETabDragInteractionTests|IDEHostedWindowRetentionTests'
umbra-stress	0	11.7	swift test --package-path Umbra --skip-build --filter IDEConcurrentEditStressTests
baseline-root-build	0	121.5	swift build --build-tests -j 6
baseline-highlight	0	13.9	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
editor-perf	0	233.9	python3 -I Scripts/perf-gate.py run --repeats 3 --harness .build/release/PerfHarness --out /tmp/umbra-wip-audit/editor-perf.json
editor-perf-check	1	0.1	python3 -I Scripts/perf-gate.py check /tmp/umbra-wip-audit/editor-perf.json
gradle-perf-retry	1	30.3	python3 -I Scripts/gradle-log-benchmark.py --sizes 0 100 500
baseline-highlight-2	0	13.9	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
package-GitIntelligence	0	8.7	swift test --package-path Packages/GitIntelligence
baseline-highlight-3	0	11.9	swift test --skip-build --filter testMovingASwiftUIBlockLeavesNoStaleColours
package-DatabaseKit	0	52.4	swift test --package-path Packages/DatabaseKit
package-AgentKit	0	17.5	swift test --package-path Packages/AgentKit
baseline-xcode-probe	1	183.1	swift test --package-path Umbra -j 4 --filter testRealTemplateTestsPassWithTheRealToolchain
package-AgentKitApple	0	9.1	swift test --package-path Packages/AgentKitApple
package-AgentKitMLX	0	37.2	swift test --package-path Packages/AgentKitMLX
gradle-selection	0	18.7	python3 -I Scripts/gradle-log-benchmark.py --mode selection --sizes 1 100 500
umbra-window-rest	0	87.3	env UMBRA_UI_TESTS=1 swift test --package-path Umbra --skip-build --filter 'IDEGradleLogSelectionHostedTests|IDERootViewInvalidationTests|IDEDatabaseUXTests|IDEDatabaseGridFrameTimingTests|IDEExplorerRenderCostTests|IDEViewFocusTests|IDEGradleTestResultsPerformanceTests'
baseline-perf-build	0	264.1	swift build -c release --product PerfHarness -j 8
umbra-lldb	1	37.0	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter 'DAPDebugSessionTests|LLDBDAPSpikeTests'
java-parity	0	6.2	env JAVA_PARITY=1 swift test --skip-build --filter JavaParityCorpusTests
bundle	0	118.6	env CODESIGN_IDENTITY= APPLE_ID= APPLE_NOTARIZATION_PASSWORD= APPLE_TEAM_ID= UMBRA_GITHUB_CLIENT_ID= UMBRA_GITHUB_APP_SLUG= DIST_DIR=/tmp/umbra-wip-audit/dist bash Scripts/build-app.sh
large-file	0	31.2	env LARGE_FILE_MEASURE_MB=520 swift test --skip-build --filter LargeFileModeTests/testMeasureOpen
umbra-lldb-repeat-1	1	17.7	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
umbra-lldb-repeat-2	1	3.8	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
baseline-lldb-1	0	5.0	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
baseline-lldb-2	0	3.7	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --skip-build --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
baseline-lldb-same	0	50.0	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra -j 4 --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
app-debug-product	0	151.6	swift build --package-path Umbra --product Umbra
live-lsp	0	104.9	env PENUMBRA_LIVE_LSP=1 swift test --skip-build --filter LSPLiveServerTests
bundle-layout	0	163.3	env UMBRA_PACKAGED_APP=/tmp/umbra-wip-audit/dist/Umbra.app swift test --package-path Umbra --skip-build --filter testThePackagedAppHasTheJarsWhereTheLookupLooks
app-probe-editor-basics	0	23.1	python3 -I audit/intellij/probe/run_probe.py --no-build --scenario editor-basics --timeout 100 --out /tmp/umbra-wip-audit/probe-editor-basics
app-probe-excluded-folder	0	5.5	python3 -I audit/intellij/probe/run_probe.py --no-build --scenario excluded-folder --timeout 100 --out /tmp/umbra-wip-audit/probe-excluded-folder
app-probe-project-replace	0	7.5	python3 -I audit/intellij/probe/run_probe.py --no-build --scenario project-replace --timeout 100 --out /tmp/umbra-wip-audit/probe-project-replace
app-probe-xcode-failure	0	30.1	python3 -I audit/intellij/probe/run_probe.py --no-build --scenario xcode-failure --timeout 100 --out /tmp/umbra-wip-audit/probe-xcode-failure
baseline-lldb-path-probe	1	43.6	env UMBRA_LLDB_DAP=1 swift test --package-path Umbra -j 4 --filter DAPDebugSessionTests/testBreakpointStopVariablesStepAndEvaluate
paired-head	0	212.4	python3 -I Scripts/perf-gate.py run --repeats 3 --harness .build/release/PerfHarness --out /tmp/umbra-wip-audit/paired-head.json
paired-wip	0	211.1	python3 -I Scripts/perf-gate.py run --repeats 3 --harness .build/release/PerfHarness --out /tmp/umbra-wip-audit/paired-wip.json
paired-check	1	0.1	python3 -I Scripts/perf-gate.py check /tmp/umbra-wip-audit/paired-wip.json --parent /tmp/umbra-wip-audit/paired-head.json
inlay-cycles	0	129.5	.build/release/PerfHarness inlay-cycles synthetic --lines 20000 --cycles 50
root-release-all	0	33.5	swift build -c release
```
