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
- Already controllers before this: `IDECoverageController`, `IDEAgentController`, `IDEAIChatController`, `IDEAutosaveController`, `IDEBlameController`.

## Next

1. **Debugger, phase 3:** `+DebugLaunch` and `+Tests` (they still read `debugger.breakpointStore` directly) toward `IDEJavaRunProvider` (which already has `javaRun`, Gradle and Maven). `gradleDebugActive` and `debugRunSession` are launch state and belong with it.
2. `quickEvaluatePopover` stays on the window: its SwiftUI content reads `IDEWorkspace`. It moves when the debug views take the controller instead of the workspace.
3. Other candidates, by churn: profiler (`+Profile`), diagrams (`+Diagram`), AI chat and agent glue, Spring (`+Spring`), SwiftUI preview, terminal mode.

## Measuring

`wc -l Umbra/Sources/Umbra/Workspace/IDEWorkspace.swift Umbra/Sources/Umbra/Workspace/IDEWorkspace+*.swift` before and after each step. Baseline before phase 1: `IDEWorkspace.swift` 7,562 lines.

After phase 2: `IDEWorkspace.swift` 7,541 lines.
