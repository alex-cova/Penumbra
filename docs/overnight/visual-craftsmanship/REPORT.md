# Visual craftsmanship, second pass

**Status:** the source changes are finished and committed locally. **None of it has been built or seen running.** The work was done
in a Linux container without Xcode, AppKit or SwiftUI. Build the app, run both suites and look at the
screens under "Check on a Mac" before merging.

- **Starting commit:** `deef0defe2b7540b5e38482fb518d9c0cf3ab6c7` (`main`)
- **Branch:** `claude/project-thread-g0mymj`, not pushed
- **Assigned scope:** shared visual components, design tokens, application shell styling, appearance and interaction
  styles. Editor rendering and business logic were out of bounds and are unchanged.
- **Evidence used:** the source, `docs/polish/`, and the photographs in `docs/polish/evidence/`, measured pixel by pixel. No new
  screenshot was taken.

## Findings, root causes and changes

| # | Finding | Root cause | Change |
|---|---|---|---|
| 1 | Selected Settings page, tab or strip item was invisible in some themes (1.00:1 in Umbra Light and Visual Studio Dark) | `tabActive` and `card` were used on surfaces of the same colour | New `panelFill` and `frameFill`, defined per theme for the surface they sit on |
| 2 | Selected rows were almost invisible in Visual Studio Dark (1.15:1) | Rider's selection strength, applied over a lighter panel | Stronger selection there and in Umbra Light |
| 3 | File names coloured by Git status or source root, and errors, fell under 4.5:1 | Icon colours reused as text | Text variants in three themes |
| 4 | Secondary and status text was hard to read on a selected row in every theme | Colours were chosen for the panel only | `ColorToken.row(_:isSelected:)` strengthens a colour only as far as it needs |
| 5 | Disabled icon buttons were close to invisible (a fifth of full strength in the photographs, 8% for the sidebar's +) | `.plain` halves a disabled label and our own 0.4 was multiplied on top, once or twice | `IDEChromeButtonStyle` does not dim, so the token is applied once |
| 6 | Icon buttons had no pressed state | No style handled it | Pressed wash, and one hover wash that works on any surface |
| 7 | Selection stayed blue in a window that is not in front, and the titlebar row never stepped back | Hand-drawn chrome ignored the window state | `IDERowFill` turns grey; the titlebar row dims |
| 8 | Around 40 lists each had a copy of the selection and hover rule; some selected rows used the hover tint | Copy and paste | `IDERowFill` |
| 9 | Warnings in Problems were blue, the colour of information, while the status bar showed yellow | Git's modified colour stood in for "warning" | `warning`, `success` and `error` used by meaning; system red, green and orange removed from status text |
| 10 | Tabs moved sideways when another was selected; the status bar moved with the caret | Weight change; proportional digits | `IDETabTitle` reserves the wider width; digits of one width |
| 11 | Welcome titles started at four positions (x = 483, 485, 486, 487) and one row was taller | `Label` follows each symbol's own size | Fixed icon slot |
| 12 | Notifications without an action were dimmed and their Show More did not work | The whole button was disabled | Enabled, with nothing to run |
| 13 | Status bar items gave no sign they can be clicked; its separators differed | Five hand-written dots | Hover wash and one separator |
| 14 | Commit inspector and ref tree used fixed colours, 2.1 to 3.5:1 on light themes | Literal RGB | Theme colours, and one mapping for status letters |
| 15 | Discard commands looked like any other menu item | No role | `role: .destructive` |
| 16 | Diff toolbar toggles were filled twice; the Explorer rename field changed font; Structure and Type Hierarchy selection was invisible in Umbra Light; modifiers were written ⌘⇧ rather than ⇧⌘ | Various | Fixed |
| 17 | Settings titles are missing in the earlier evidence photographs | The probe passed an empty title. The app itself is fine | Probe uses the real page |

## Measurements

WCAG contrast computed by compiling the theme files before and after. These are calculated from colour values, not
measured on a screen.

| Theme | Selection on panel | Selected tab on panel | Selected Settings page | Lowest status text on panel | Lowest status text on a selected row |
|---|---|---|---|---|---|
| Umbra | 1.71 → 1.71 | 1.21 → 1.21 | 1.37 → 1.32 | 5.29 → 5.29 | 3.09 → 4.58 |
| Visual Studio Dark | 1.15 → 1.31 | 1.25 → 1.25 | 1.00 → 1.25 | 3.10 → 4.60 | 2.70 → 4.50 |
| Umbra Light | 1.19 → 1.26 | 1.00 → 1.22 | 1.22 → 1.22 | 3.19 → 4.97 | 2.67 → 4.57 |
| ReSharper Day | 1.22 → 1.22 | 1.07 → 1.19 | 1.18 → 1.18 | 3.15 → 4.55 | 2.59 → 4.51 |

"Status text" covers muted, error, Git modified and added, and the source, test and resource root colours.

## Local commits

| Commit | Subject |
|---|---|
| `7dddd1b` | Make theme fills and status text visible in all four schemes |
| `6d2a1da` | Give icon buttons a pressed state and readable disabled glyphs |
| `9935d59` | Draw list selection one way and grey it in inactive windows |
| `63a2389` | Steady the status bar and show which items can be clicked |
| `5fc7925` | Align welcome rows and keep informational notifications readable |
| `f692353` | Show real Settings page titles in the audit gallery |
| `0195253` | Use the warning, success and error colours for status |
| `983796d` | Extend row, fill and status colours to the panels that missed them |
| (next) | This report |

## Tests executed

| Check | Result |
|---|---|
| The 6 pure tests of `IDEVisualTokenTests`, compiled on Linux with the real theme files | 6 passed |
| `testAWarningIsNotTheInformationColour` | **not run**, needs the app |
| Type check of the shared primitives (icon button, tab item, row fill, empty state, status item, welcome label, titlebar dimming) against a hand-written stand-in for SwiftUI | no errors; shows the logic is consistent, not that Apple's SwiftUI accepts it |
| Syntax check of every changed Swift file (`swiftc -frontend -parse`) | no errors |
| `check-design-tokens.sh`, `check-modal-alerts.sh`, `sync-umbra-xcodeproj.py --check` | pass |
| `check-ios-carryover.sh` | **fails, and fails the same way without these changes** (`Sources/Penumbra/CLAUDE.md:75`) |
| App build, `UmbraTests`, `PenumbraTests`, UI tests | **not run** |

## Check on a Mac

1. `swift build --package-path Umbra`, then `caffeinate -u -d -i -s swift test --package-path Umbra`.
2. All four themes: Settings sidebar, tool strips, Explorer with a modified file selected, Problems.
3. Disabled toolbar buttons and the sidebar's + with every tab open: visible, clearly disabled.
4. Click another window: selected rows grey, titlebar dimmed. Open a popover or sheet: neither should change.
5. Hold an icon button; Tab to it and confirm the focus ring still shows.
6. Status bar: hover padding must not overlap neighbours or be clipped; module items should look as before.
7. Welcome page rows line up. A notification without an action is readable and Show More opens.
8. Titlebar AI Mode button: its symbol changed to the one the mode uses elsewhere.

## Remaining issues

- R-07 is still open: at the smallest window with the agent open, the bottom panel's toolbar is cut on the right.
- The sidebar's tab strip gives no hint that more icons are scrolled out of view.
- The Explorer's search field repeats `IDESearchField`, and Structure's empty state does not use `IDEEmptyState`.
- Selection in the CSV and hex views is drawn by their own `NSView`s and does not turn grey in an inactive window.
- Teal, indigo, purple and yellow are still system colours where they mark a category (agent, bookmark, browser note, audit severity).
- The worktree badge and the current branch keep their own tint; they mark a state, not a selection.

## Cross-domain recommendations

- **Product experience:** Settings labels mix title case and sentence case. Terms are in `docs/polish/TERMINOLOGY.md`.
- **Keyboard:** shortcuts in tooltips and on the Welcome page are typed by hand and go stale when a user rebinds them. They
  should come from the command registry.
- **Regression prevention:** `check-design-tokens.sh` could reject `? …ColorToken.selection` outside `IDERowFill`. It was not
  changed here because it runs in CI.
- **Code hygiene:** the carry-over check fails on a line of documentation.

## Integration risks

- 100-odd files, most with one to five lines changed. The likeliest conflicts are with the SwiftUI updates and keyboard branches in
  `IDEFileTreeView`, `IDELeftSidebar`, `IDEStatusBarPanel`, `IDERootView`, `IDEToolbarPanel`, `IDEIconButton`, `IDEChromeTabItem`,
  `IDESourceControlPanel`, `IDEWelcomeView` and `IDENotificationsView`.
- `ColorToken.tabActiveInactivePane` was removed and `IDEUIColorScheme` has two new required fields. A branch that uses the first or
  adds a theme will not compile until adjusted.
- A selected row now reads `controlActiveState`, so it redraws when the window changes state. Only selected rows do.
- Some theme colours moved away from Rider's exact values on purpose, to be readable.

## Unverified behaviour

Everything visual. In particular: `controlActiveState` for popovers and sheets, the disabled strength that results, hover padding
in the status bar, focus rings under the new button style, and how the new theme colours feel in use.

## Files modified

`git diff --stat deef0de..` lists them all. New: `IDEColorContrast.swift`, `IDERowFill.swift`, `IDEVisualTokenTests.swift`.
Shared: everything in `DesignSystem/`, `SharedUI/IDEIconButton.swift`, `SharedUI/IDEEmptyState.swift`, and the shell files in
`Workspace/`. The rest are one-line uses of those in feature folders:

- `Agent`: IDEAIChangesTab, IDEAIInspector, IDEAISidebar, IDEAgentSuggestionList, IDEAgentHistorySearch, IDEAgentRewindSheet, IDEACPAdapterStatusView, IDEACPAdaptersSection, IDEAgentBrowserNotesChip, IDEAgentCommandsDrawer, IDEAgentFollowingScrollView, IDEAgentPathCopy, IDEAgentSettingsView, IDEAgentPermissionsSection, IDEAgentSchedulesSheet
- `App`: IDEFirstRunGuideView, IDENotificationsView, IDEStatusToast, IDEWelcomeView
- `Audit`: IDEAuditProbe+Gallery
- `Bookmarks`: IDEBookmarksPanel
- `Coverage`: IDECoveragePanel
- `Database`: IDEDatabaseConnectionSheet, IDEDatabaseMutationPreview, IDEDatabaseSidebar
- `Debug`: IDEBreakpointsPanel, IDEDebugPanel, IDEDebugValueList
- `DesignSystem`: IDEColorContrast, IDEReSharperDayUIColorScheme, IDEUIColorScheme, IDEUmbraLightUIColorScheme, IDEUmbraUIColorScheme, IDEVisualStudioDarkUIColorScheme, IDEAppearance, IDEChromeTabItem
- `Diagrams`: IDEDiagramRootView
- `Diff`: IDEDiffToolbarContent
- `Editor`: IDEEditorTabsBar, IDEEmptyEditorView, IDEGeneratePrompt, IDELargeFileBanner, IDETabDragGhost
- `Explorer`: IDEFileTreeView
- `Git`: IDEChangesPanel, IDEConflictRow, IDEGitBranchPopup, IDEGitCommitComposer, IDEGitCompareView, IDEGitSheetViews, IDEGitStashPanel, IDESourceControlChangeRow, IDESourceControlPanel
- `GitWorkspace`: IDEGitStagingView, IDEGitCommitInspector, IDEGitWorkspaceSidebar
- `HTTP`: IDEHTTPBenchmarkView, IDEHTTPLoadSheet
- `Inspections`: IDEInspectionResultsView, IDEInspectionWidget
- `LanguageServers`: IDEMissingLanguageServerBanner
- `Languages`: IDELanguageModule
- `LocalHistory`: IDELocalHistoryPanel
- `MCPServer`: IDEMCPServerSettingsSection
- `Panels`: FindInFilesPanel, IDEBuildMessageRowView, IDEGradleTestResultsPanel, IDEHierarchyChrome, IDEProblemRowView, IDEProblemsPanel, IDEProblemsStripButton, IDEProblemsTabStrip, IDEStructurePanel, IDETestResultsPanel, IDETypeHierarchyPanel, IDEUsagesPanel
- `Profiler`: IDEProfilerHeader, IDEProfilerLiveView, IDEProfilerView
- `Projects`: IDEGradleSidebarPanel, IDEMavenSidebarPanel, IDENpmProjectSystem, IDEProjectTaskList
- `Run`: IDERunPanel
- `Settings`: IDEPreferencesEditorPane, IDEPreferencesJDKSection, IDEPreferencesSidebarRow, IDEPreferencesStepper
- `SharedUI`: IDEEmptyState, IDEIconButton, IDERowFill
- `Spring`: IDESpringBeanInspector, IDESpringEndpointsView
- `TextTools`: IDEJWTSheet
- `Umbra`: IDEVisualTokenTests
- `Workspace`: IDELeftSidebar, IDERootView, IDEStatusBarPanel, IDETitlebarGlobalActions, IDETitlebarProjectTitle, IDEToolWindows, IDEToolbarPanel, IDEWorkspaceEditPreviewSheet
- `docs`: 05-DESIGN-SYSTEM.md
