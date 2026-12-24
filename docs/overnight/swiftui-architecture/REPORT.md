# SwiftUI architecture and rendering efficiency

Overnight second pass, 2026-12-24.

- **Starting commit:** `deef0defe2b7540b5e38482fb518d9c0cf3ab6c7`
- **Branch:** `claude/project-thread-c2a0nc` (local commits only, not pushed). A git bundle is in the project files under `overnight/swiftui-architecture/`.
- **Status:** finished in source. **Umbra was not built and no app test was run**: this work was done on Linux, which has no AppKit or SwiftUI. Everything under "Check on a Mac" has to happen before a merge.

## Summary

Typing and caret movement were already well isolated by the earlier polish pass, and the source still supports that. The remaining waste was in the other fast events: streamed answers, build output, debugger output, git refreshes, diagnostics and terminal panel updates. In each case a view around the content read the whole fast-changing value to answer a small question ("is there output?", "how many errors?"). The fix is the same throughout: the view that draws the content reads it, and everything around it reads a small summary that is written only when it differs.

## Assigned scope

View state ownership, observation boundaries, view models, SwiftUI lifecycle and AppKit bridges. Shared visual styles and design tokens were not touched.

## What each fast event did

| Event | Before | Now |
| --- | --- | --- |
| Typing, caret | Isolated by the earlier pass (`IDERootViewInvalidationTests`) | Unchanged |
| File selection | Explorer rows already isolated | Unchanged |
| Indexing progress | Status item only | Unchanged |
| Git refresh | Every visible change row rebuilt twice per saved file | Rows rebuilt only when changes or selection differ |
| Diagnostics | Each reader of a count regrouped and sorted the whole project | Counts kept as reports land; an equal report notifies nobody |
| AI streaming | Changes line, inspector badges, tab tooltips, all of AI Chat and every Markdown block evaluated per flush | Transcript, minimap and the block being written |
| Terminal updates | A tab title rebuilt fonts and redrew every mounted terminal | Fonts rebuilt only when the font changes |
| Build output | Bottom panel, tab strip and menu bar evaluated per batch | Console view only |
| Debuggee output | Debugger toolbar, frames and variables evaluated per line | Console pane only |

These are conclusions from reading the code. The rows with a test or measurement are listed below.

## Findings, root causes and changes

1. **Terminal fonts rebuilt on every panel update.** `GhosttyTerminalView.applyFont` had no equality check and runs from `updateNSView`. It now ignores the same font.
2. **Terminal dismantle was never called.** `dismantleNSView` was an instance method; the protocol requires a static one, so SwiftUI ignored it. It is now static and ends the shell, as the surrounding comments already described. The caret blink timer of a freed terminal also ends itself.
3. **Build output reached the chrome.** Module tabs were built inside the bottom panel's body, and menus, tab strip and console buttons read `console.lines.isEmpty`. Module tabs now have a view of their own and chrome reads `IDEProjectConsoleStatus`. HTTP has `hasResponseLines`.
4. **One change per line.** npm, SwiftPM and Xcode output is appended once per pipe read. Maven started a main-actor task per line; lines now collect in `IDEProjectOutputMailbox` and are delivered together, in order.
5. **Streaming evaluated too much.** `IDEAgentTranscriptChanges` summarises the change cards and latest reply. Edited paths and local server addresses are remembered instead of parsed again. AI Chat's transcript is its own view, and Markdown blocks are `Equatable`.
6. **Problem counts were computed on read.** `IDEProblemsStore` keeps per-file counts and totals using the panel's own grouping, so a badge cannot disagree with the list about duplicates.
7. **The Changes list compared state it never painted** (`refreshState`, `isBusy`). Both were removed from the comparison.
8. **The debugger console was read by the debugger panel's body.** `IDEDebugConsolePane` now serves both debuggers.
9. **The Run menu read disk on every debugger step.** Listing recent profiles walks their folders. It has its own view, refreshed by `IDEProfiledRuns`.
10. **Unstable identity.** Subagent rows in Agent Activity got a new `UUID` per evaluation. They now use a stable id.
11. **Image preview decoded on every pinch or drag event.** The image is decoded once when the sheet appears.
12. **Hovering one of your chat messages** parsed its text and looked up its file links on disk again. The message is now separate from the hover state.
13. **Unused scroll state** in `IDEAgentFollowingScrollView` was written on every scroll and never read. Removed.

Checked with no change needed: Explorer, toolbar editor row, status bar, Run panel, database grid, hex view, flame graph, diff and composer bridges, notification observers and event monitors, periodic timelines, static `ForEach` identities, geometry callbacks, and the Gradle test results model, which already projects its rows off the main path. No preference-key or layout feedback loop was found.

## Measurements

Linux x86_64, release builds of the pure model code only. These are not app timings; compare before with after, not with a Mac.

| Work | Before | After |
| --- | --- | --- |
| Reader evaluations over 500 output batches | 502 | 3 |
| 8,000 lines into a full log, 40 per read | 46.5 ms | 1.5 ms |
| Transcript rows per flush, 60 / 300 entries | 0.868 / 4.070 ms | 0.050 / 0.279 ms |
| Minimap per flush, 60 / 300 entries | 0.164 / 0.828 ms | 0.015 / 0.080 ms |
| New summary per flush, 60 / 300 entries | none | 0.008 / 0.015 ms |
| Reading both problem counts, 200 files with 5 each | 14.4 ms | about 1.3 µs |
| Storing one editor report | 5.3 µs | 29.5 µs |

The last row is a real cost: counting moved from every read to the write.

## Tests executed

**Run on Linux, all passing.** The real source and test files were compiled in scratch packages. Synchronous main-actor tests were converted to `async`, which Linux XCTest needs, and AppKit-side types were replaced by small stand-ins.

- `IDEProjectConsoleStatusTests`: 5 (stand-in Gradle system)
- `IDEAgentTranscriptChangesTests` and `IDEAgentTranscriptRowsTests`: 27
- `IDEAIInspectorTests`: 7 changed-files tests and 2 server-finder tests
- `IDEProblemsStoreTests`: 9, including 400 random steps compared with the list (stand-ins for `GradleProblem` and `IDEResolutionStatus`)
- 3,000 random transcripts gave the same rows and summaries in old and new code

Every changed Swift file passes `swiftc -parse` (Swift 6.3). That checks syntax, not types.

**Written but never run:**

- `GhosttyTerminalViewRenderTests.testApplyingTheSameFontAgainKeepsTheBuiltFonts`
- `IDERetentionGuardTests.testEveryDismantleIsTheStaticOneSwiftUICalls`
- `IDERootViewInvalidationTests.testBuildOutputDoesNotReEvaluateTheBottomPanel`
- `IDEDebugPanelOutputTests`
- `IDEGitChangesListMeasurementTests.testARefreshThatFindsTheSameChangesDoesNotRebuildChangeRows`
- the additions to `IDEAgentStreamingCostTests` and `IDEAIChatTests`

## Check on a Mac

1. `swift build --package-path Umbra`, then the full Umbra suite with the display on, then `UMBRA_UI_TESTS=1` for the body-count tests.
2. **Terminal lifetime (highest risk).** Start a long command. Hide and show the panel, switch window modes, split and move tabs, then toggle Terminal mode. The command must survive all of these and end when its tab closes. The code keeps the panel mounted throughout, but this is the first time dismantling really ends a shell.
3. Stream a long answer with code blocks and file links. Text, links on completion, the Changes line and the inspector badges must keep up.
4. Run Gradle, Maven, npm and SwiftPM builds. Output order, elapsed time, Copy Output and the menu items must be right.
5. Debug a program that prints. The Console tab's unread dot must appear and clear.
6. Compare error and warning counts in the status bar, tab strip and Problems panel after edits, a build and a clear.
7. Open an attached image: it should appear without a blank flash, and zoom and pan as before.
8. Record the SwiftUI instrument for streaming, a build and typing, to replace the source-level claims above with measured ones.

## Remaining issues

- The Plan tab (`IDEAIPlanTab.planEntry`) and Agent Activity (`recent`) still read all entries while open during streaming.
- `IDEAgentWorkGroupView` receives a new binding on each flush.
- Dragging the bottom panel's height evaluates the root view on each tick.
- The Changes panel's own body still follows the refresh state; its rows no longer do.
- The once-per-launch cleanup of old profiles does not refresh the Recent Profiles menu.
- `IDEDatabaseValueInspector` decodes an image value in its body. It is evaluated rarely.

None looked worth a wider change without Instruments data.

## Cross-domain recommendations

- **Performance and memory:** if storing diagnostics shows up in a profile, count a file once per report instead of once per source.
- **Reliability:** use the terminal check above in any work on shell or workspace recovery.
- **Regression prevention:** run the `UMBRA_UI_TESTS=1` tests on a machine with a display; without it the body-count budgets are not enforced.

## Integration risks

- `git merge-tree` against the `visual-craftsmanship` (`479c8b3`) and `product-experience` (`1b90ded`) bundles reported no text conflicts. The other branches had no bundle to test. Nothing was merged.
- Any branch that adds an `IDEChangesFileList` call must drop `refreshState` and `isBusy`.
- `IDEProblemsStore.counts(for:)` now returns a struct with the same field names instead of a tuple.
- A new project system that streams output should store a `consoleStatus`, as the five existing ones do. The protocol default is correct but follows every line.

## Local commits

- `e6f38e2` Stop rebuilding terminal fonts on every panel update
- `2476fbc` Keep build output out of the bottom panel, tab strip and menus
- `0c717ea` Draw only what changed while an agent's answer streams
- `8d2e508` Stop redrawing lists, badges and menus for changes they do not show
- `fbe0ba9` Decode a previewed image once and keep hover off message parsing
- `d4c01f5` Deliver Maven's output in batches instead of one task per line

This report is committed after them.

## Files modified

- `Umbra/CLAUDE.md`
- `Umbra/Sources/Umbra/Agent/AIMode/CLAUDE.md`
- `Umbra/Sources/Umbra/Agent/AIMode/Chat/IDEAIChatConversation.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/Chat/IDEAIChatView.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAIBrowser.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAIBrowserTab.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAIChangedFiles.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAIChangesTab.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAICodeView.swift`
- `Umbra/Sources/Umbra/Agent/AIMode/IDEAIInspector.swift`
- `Umbra/Sources/Umbra/Agent/IDEAgentController.swift`
- `Umbra/Sources/Umbra/Agent/IDEAgentConversation.swift`
- `Umbra/Sources/Umbra/Agent/IDEAgentPanel.swift`
- `Umbra/Sources/Umbra/Agent/IDEAgentTabPreview.swift`
- `Umbra/Sources/Umbra/Agent/Markdown/IDEAgentMarkdownView.swift`
- `Umbra/Sources/Umbra/Agent/Panel/CLAUDE.md`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentActivityView.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentChangesPill.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentFollowingScrollView.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentImagePreview.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentTranscriptChanges.swift` (new)
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentTranscriptFind.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentTranscriptPane.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentTranscriptRows.swift`
- `Umbra/Sources/Umbra/Agent/Panel/IDEAgentTranscriptViews.swift`
- `Umbra/Sources/Umbra/App/Menus/IDERunMenu.swift`
- `Umbra/Sources/Umbra/Debug/IDEDebugConsolePane.swift` (new)
- `Umbra/Sources/Umbra/Debug/IDEDebugPanel.swift`
- `Umbra/Sources/Umbra/Debug/IDESwiftDebugPane.swift`
- `Umbra/Sources/Umbra/Git/IDEChangesFileList.swift`
- `Umbra/Sources/Umbra/Git/IDEChangesPanel.swift`
- `Umbra/Sources/Umbra/GitWorkspace/IDEGitStagingView.swift`
- `Umbra/Sources/Umbra/HTTP/IDEHTTPSupport.swift`
- `Umbra/Sources/Umbra/Languages/IDEHTTPModule.swift`
- `Umbra/Sources/Umbra/Languages/IDEJavaModule.swift`
- `Umbra/Sources/Umbra/Languages/IDEJavaRunProvider+Instrumentation.swift`
- `Umbra/Sources/Umbra/Panels/IDEProblemsStore.swift`
- `Umbra/Sources/Umbra/Panels/IDETerminalPanel.swift`
- `Umbra/Sources/Umbra/Panels/IDETerminalTabsBar.swift`
- `Umbra/Sources/Umbra/Profiler/IDEProfilerController.swift`
- `Umbra/Sources/Umbra/Projects/CLAUDE.md`
- `Umbra/Sources/Umbra/Projects/IDEGradleProjectSystem.swift`
- `Umbra/Sources/Umbra/Projects/IDEMavenProjectSystem.swift`
- `Umbra/Sources/Umbra/Projects/IDENpmProjectSystem.swift`
- `Umbra/Sources/Umbra/Projects/IDEProjectConsoleControls.swift`
- `Umbra/Sources/Umbra/Projects/IDEProjectConsoleLog.swift`
- `Umbra/Sources/Umbra/Projects/IDEProjectConsoleStatus.swift` (new)
- `Umbra/Sources/Umbra/Projects/IDEProjectOutputMailbox.swift` (new)
- `Umbra/Sources/Umbra/Projects/IDEProjectSystem.swift`
- `Umbra/Sources/Umbra/Projects/IDESwiftPMProjectSystem.swift`
- `Umbra/Sources/Umbra/Projects/IDEXcodeProjectSystem.swift`
- `Umbra/Sources/Umbra/Terminal/GhosttyTerminalView.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+BottomPanelHost.swift`
- `Umbra/Tests/UmbraTests/GhosttyTerminalViewRenderTests.swift`
- `Umbra/Tests/UmbraTests/IDEAIChatTests.swift`
- `Umbra/Tests/UmbraTests/IDEAIInspectorTests.swift`
- `Umbra/Tests/UmbraTests/IDEAgentStreamingCostTests.swift`
- `Umbra/Tests/UmbraTests/IDEAgentTranscriptChangesTests.swift` (new)
- `Umbra/Tests/UmbraTests/IDEDebugPanelOutputTests.swift` (new)
- `Umbra/Tests/UmbraTests/IDEGitChangesListMeasurementTests.swift`
- `Umbra/Tests/UmbraTests/IDEProblemsStoreTests.swift`
- `Umbra/Tests/UmbraTests/IDEProjectConsoleStatusTests.swift` (new)
- `Umbra/Tests/UmbraTests/IDERetentionGuardTests.swift`
- `Umbra/Tests/UmbraTests/IDERootViewInvalidationTests.swift`
