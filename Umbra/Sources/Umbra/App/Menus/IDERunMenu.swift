import AppKit
import Penumbra
import SwiftUI

/// The Run menu: run configurations, profiling and coverage, breakpoints and the debugger. A language adds
/// its own run items (`IDEMenuBarMenu.run`).
struct IDERunMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Button("Run Last Configuration", action: { workspace?.runLastRunConfiguration() })
            .menuShortcut(.runLastConfiguration, in: preset)
            .disabled(workspace?.lastRunConfiguration == nil)
        Button("Debug Last Configuration", action: { workspace?.debugLastConfiguration() })
            .menuShortcut(.debugLastConfiguration, in: preset)
            .disabled(workspace?.lastRunConfiguration == nil)
        Button("Run in Context", action: { workspace?.runInContext(debug: false) })
            .menuShortcut(.runInContext, in: preset)
        Button("Debug in Context", action: { workspace?.runInContext(debug: true) })
            .menuShortcut(.debugInContext, in: preset)
        Divider()
        Button("Run with Coverage", action: { workspace?.runInstrumented(.coverage) })
            .disabled(workspace?.hasOpenProject != true)
        Button("Run Tests with Coverage", action: { workspace?.runTestsInstrumented(.coverage) })
            .disabled(workspace?.hasOpenProject != true)
        Button("Clear Coverage", action: { workspace?.clearCoverage() })
            .disabled(workspace?.coverage.snapshot == nil)
        Button("Profile", action: { workspace?.runInstrumented(.profile) })
            .disabled(workspace?.hasOpenProject != true)
        Button("Profile Tests", action: { workspace?.runTestsInstrumented(.profile) })
            .disabled(workspace?.hasOpenProject != true)
        Toggle("Show Profile Hints in the Editor", isOn: Binding(
            get: { IDEPreferences.shared.javaProfileLineHints },
            set: {
                IDEPreferences.shared.javaProfileLineHints = $0
                workspace?.profileLineHintsPreferenceChanged()
            }
        ))
        Menu("Recent Profiles") {
            let recent = workspace?.recentProfiles() ?? []
            if recent.isEmpty {
                Text("No Profiles Yet")
            } else {
                ForEach(recent) { profile in
                    Button("\(profile.title) · \(profile.detail)") { workspace?.openRecentProfile(profile) }
                }
            }
        }
        .disabled(workspace?.hasOpenProject != true)
        Button("Open Profiler Recording…", systemImage: "flame") { workspace?.chooseProfilerRecording() }
            .disabled(workspace == nil)
        Button("Open Heap Dump…", systemImage: "memorychip") { workspace?.chooseHeapDump() }
            .disabled(workspace == nil)
        IDEMenuContributions(menu: .run, ref: ref)
        Divider()
        Button("Edit Configurations…", action: { workspace?.editRunConfiguration() })
            .disabled(!(workspace?.canEditRunConfiguration ?? false))
        Button("Save Temporary Configuration", action: { workspace?.saveSelectedTemporaryRunConfiguration() })
            .disabled(!(workspace?.hasTemporaryRunConfigurationSelected ?? false))
        Divider()
        Button("Toggle Breakpoint", action: { workspace?.toggleBreakpointAtCaret() })
            .menuShortcut(.toggleBreakpoint, in: preset)
        Button("View Breakpoints…", action: { workspace?.viewBreakpoints() })
            .menuShortcut(.viewBreakpoints, in: preset)
        Toggle("Mute Breakpoints", isOn: Binding(
            get: { workspace?.breakpointsMuted ?? false },
            set: { workspace?.setBreakpointsMuted($0) }
        ))
        .menuShortcut(.muteBreakpoints, in: preset)
        Divider()
        Button("Resume", action: { workspace?.debugResume() })
            .menuShortcut(.debugResume, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Pause", action: { workspace?.debugPause() })
            .menuShortcut(.debugPause, in: preset)
            .disabled(!(workspace?.isDebuggerRunning ?? false))
        Button("Step Over", action: { workspace?.debugStepOver() })
            .menuShortcut(.debugStepOver, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Step Into", action: { workspace?.debugStepInto() })
            .menuShortcut(.debugStepInto, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Step Out", action: { workspace?.debugStepOut() })
            .menuShortcut(.debugStepOut, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Smart Step Into", action: { workspace?.debugSmartStepInto() })
            .menuShortcut(.debugSmartStepInto, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Force Step Into", action: { workspace?.debugForceStepInto() })
            .menuShortcut(.debugForceStepInto, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Run to Cursor", action: { workspace?.debugRunToCursor(force: false) })
            .menuShortcut(.debugRunToCursor, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Force Run to Cursor", action: { workspace?.debugRunToCursor(force: true) })
            .menuShortcut(.debugForceRunToCursor, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Drop Frame", action: { workspace?.debugDropFrame() })
            .menuShortcut(.debugDropFrame, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Force Return…", action: { workspace?.debugForceReturn() })
            .menuShortcut(.debugForceReturn, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Show Execution Point", action: { workspace?.showExecutionPoint() })
            .menuShortcut(.showExecutionPoint, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Trace Current Stream Chain", action: { workspace?.traceCurrentStream() })
            .menuShortcut(.traceStream, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Divider()
        Button("Evaluate Expression…", action: { workspace?.showEvaluateExpression() })
            .menuShortcut(.evaluateExpression, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Button("Quick Evaluate Expression", action: { workspace?.quickEvaluate() })
            .menuShortcut(.quickEvaluate, in: preset)
            .disabled(!(workspace?.isDebuggerStopped ?? false))
        Divider()
        Button("Stop", action: { workspace?.stopDebugging() })
            .menuShortcut(.debugStop, in: preset)
            .disabled(!(workspace?.debugSession.isActive ?? false))
    }
}
