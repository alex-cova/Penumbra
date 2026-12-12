# Breaking up `IDEWorkspace`

`IDEWorkspace` (`Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift`) was one 7,560-line `@MainActor @Observable` class plus about 75 extensions. Every feature touched it, so changes collided and a test needed a whole window. The rule now: **a new feature adds a controller behind a host protocol, not another extension** (see `Umbra/CLAUDE.md` ▸ Feature controllers).

## Pattern

```swift
@MainActor @Observable final class IDEThingController { weak var host: (any IDEThingHost)?; … }
@MainActor protocol IDEThingHost: AnyObject { /* only what the controller asks of the window */ }
extension IDEWorkspace: IDEThingHost { /* glue */ }       // Workspace/IDEWorkspace+ThingHost.swift
```

The workspace owns the controller as a `let`; callers use `workspace.thing.…`. No forwarding shims.

## Done

- **Debugger, phase 1** (`Debug/IDEDebuggerController.swift`): the Java and DAP sessions, stepping, Run to Cursor, Smart Step Into, Force Return, Evaluate, execution line, inline values, watches, stream trace, Stop, and the close-project reset. `IDEWorkspace+Debugger.swift` and `+DebugSession.swift` are gone. The rest of the old `+Debugger.swift` became `+JavaGutter`, `+BreakpointActions`, `+Tests` and `+DebugLaunch`.
- **Debugger, phase 2:** breakpoint state moved into `IDEDebuggerController`: the shared `breakpointStore`, the `breakpoints` mirror, `breakpointsMuted`, `selectedBreakpointID`, add / update / enable / remove / mute, sync to a running session, and following edits (`moveBreakpointLines`). `IDEWorkspace+Breakpoints.swift` is gone. The host gets one callback, `refreshBreakpointGutters()`, since painting editors stays window glue. What stays in the window: toggling at the caret, the popover, the context menu and the gutter (they need a text view).
- **Debugger, phase 3:** debug launches (Gradle `run`, Maven goals, classpath main, single file) and `debugTests` moved into `Languages/IDEJavaRunProvider+Debug.swift`. The provider reaches the debugger through `IDEJavaRunHost.debugger`; `startDebugging` and `debugTests` left the host protocol (the provider calls itself). `IDEWorkspace+DebugLaunch.swift` is gone; `debugLastConfiguration` and `rerunDebugSession` (window state: the last configuration, the Test Results tab) are in `IDEWorkspace+JavaRunHost.swift`, and `rerunTests` stays in `+Tests` because it dispatches over every provider.
- **Profiler** (`Profiler/IDEProfilerController.swift`, host `IDEProfilerHost`): the session registry, the editor line hints (annotation column and hot-line tint), baselines, recent profiles, frame opening, and the statics for detecting a recording. Opening a tab (a recording, a live run, a Swift trace) stays in `IDEWorkspace+Profile.swift` as window glue, because it owns the panes; `IDEJavaRunHost` still reaches it through `openProfile` / `beginLiveProfile`.
- **Shared window capabilities** (`Workspace/IDEWindowCapabilities.swift`): `IDEProjectRoot`, `IDEWindowAccess`, `IDEProblemReporting`, `IDEEditorAccess`, `IDEEditorNavigation`. Host protocols compose them; controller tests subclass `FakeEditorWindow`.
- **Document kinds and lifecycle** (`Workspace/IDEDocumentKinds.swift`): `showDocument` asks `documentKindHandlers`, `openDocument` asks `fileOpenInterceptors` and runs `documentOpenedSteps` / `documentSettledSteps`, `closeDocument` runs `paneSessionClosers`, `documentGoneSteps` and `fileClosedSteps`. A new tab kind or open/close side effect is an entry in those lists. Tests: `IDEDocumentKindsTests`, `IDEDocumentLifecycleTests`, `IDECloseDocumentSessionsTests`.
- **Tabs and panes** (`Editor/IDETabsController.swift`, `workspace.tabs`, host `IDETabsHost`): select, close, reorder, move, split, unsplit. `selectTab` and `closeTab` remain forwards on the workspace.
- **Session saving** (`App/IDESessionController.swift`, `workspace.persistence`, host `IDESessionHost`): when and for whom a session is written; `makeSession` / `loadSession` are the glue in `IDEWorkspace+SessionHost.swift`.
- **Sidebars** (`Explorer/IDESidebarController.swift`, `workspace.sidebar`, host `IDESidebarHost`): left sidebar tabs, widths, focus requests, project panel visibility, Hide All Tool Windows.
- **Terminal tabs** (`Terminal/IDETerminalController.swift`, `workspace.terminal`, host `IDETerminalHost`): panel show/hide/expand, shell tabs, splits and layouts, sizes, terminal hosts. Read-only bottom tabs stay in the window.
- **Bottom panel read-through removed:** the eight forwarding properties (`isTerminalVisible`, `terminalTabs`, `selectedBottomTab`…) are gone from `IDEWorkspace`; callers read `workspace.bottomPanel` (`IDEBottomPanelModel`) directly. `IDESidebarHost` asks for the panel model.
- **Bottom tabs** (`Panels/IDEBottomPanelController.swift`, `workspace.bottomTabs`, host `IDEBottomPanelHost`): `show`, `deselect`, `isSelected`, the tool-window stripe toggle and the fall-back to a shell when the project closes. `toolWindowEntries()` moved to `IDEWorkspace+ToolWindows.swift`. `IDETerminalHost.showBottomTab` stays as one host forward to `bottomTabs.show`.
- **Command palette** (`Workspace/IDEPaletteController.swift`, `workspace.palette`, host `IDEPaletteHost`): creating the window's one palette, retargeting it per pane, the overlay, and every `show…` entry point (Go to File, Go to Line, Tool Window, File Structure, Recent Locations…). The ~440 lines of providers, actions and command lists moved unchanged to `IDEWorkspace+Palette.swift` as window glue; a handful of `private` members they use became internal.
- **Find in Files pass:** the in-flight search task moved from `IDEWorkspace.findTask` to `IDEFindInFilesModel.searchTask`; a project change cancels it in the model. `IDEWorkspace+FindInFiles.swift` stays window glue (it needs the editors, git changes and excluded folders).
- Already controllers before this: `IDECoverageController`, `IDEAgentController`, `IDEAIChatController`, `IDEAutosaveController`, `IDEBlameController`.

## Next

0. Still in the window: the editor host registry (`hostCache`, `hostedPaneIDs`, `makeHost`, `layoutEpoch`, `tabsByPane`), `showDocument` / `applyState` for text tabs, and `closeDocument`'s tab-bar handling. These build and wire editors and sit on the typing and invalidation paths: measure with `IDERootViewInvalidationTests`, `IDEHostEditCostTests` and `PerfHarness enter-session` first. The `shows*Tab` flags and `isBottomTabAvailable` read every feature and stay with the window; the in-buffer find (`showFind`, which routes to the agent, the terminal, a hex tab or the editor) and the editor overlays are next by size.
1. `quickEvaluatePopover` stays on the window: its SwiftUI content reads `IDEWorkspace`. It moves when the debug views take the controller instead of the workspace.
2. Other candidates, by churn: diagrams (`+Diagram`), AI chat and agent glue, Spring (`+Spring`), SwiftUI preview, terminal mode.

## Measuring

`wc -l Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift Umbra/Sources/Umbra/Workspace/IDEWorkspace+*.swift` before and after each step. Baseline before phase 1: `IDEWorkspace.swift` 7,562 lines.

Line counts of `IDEWorkspace.swift`: 7,562 before phase 1; 7,541 after phase 2; 7,539 after the profiler. `IDEWorkspace+Profile.swift` went from 470 to 239 lines.
Later: 7,492 after the document-kind registries; 7,458 after the lifecycle steps; 7,179 after the tabs controller; 6,951 after the session controller; 6,768 after the sidebar controller.
6,545 after the terminal controller (start of the bottom panel work); 6,362 after the bottom-tabs controller; 5,829 after the palette controller.
