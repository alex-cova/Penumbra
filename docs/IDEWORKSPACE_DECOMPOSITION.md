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
- Already controllers before this: `IDECoverageController`, `IDEAgentController`, `IDEAIChatController`, `IDEAutosaveController`, `IDEBlameController`.

## Next

1. `quickEvaluatePopover` stays on the window: its SwiftUI content reads `IDEWorkspace`. It moves when the debug views take the controller instead of the workspace.
2. Other candidates, by churn: diagrams (`+Diagram`), AI chat and agent glue, Spring (`+Spring`), SwiftUI preview, terminal mode.

## Measuring

`wc -l Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift Umbra/Sources/Umbra/Workspace/IDEWorkspace+*.swift` before and after each step. Baseline before phase 1: `IDEWorkspace.swift` 7,562 lines.

Line counts of `IDEWorkspace.swift`: 7,562 before phase 1; 7,541 after phase 2; 7,539 after the profiler. `IDEWorkspace+Profile.swift` went from 470 to 239 lines.
