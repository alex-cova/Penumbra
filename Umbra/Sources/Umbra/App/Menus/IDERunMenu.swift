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
        Button("Run Last Configuration", action: { workspace?.run.runLastRunConfiguration() })
            .menuShortcut(.runLastConfiguration, in: preset)
            .disabled(!(workspace?.run.canRunLast ?? false))
        Button("Debug Last Configuration", action: { workspace?.run.debugLastConfiguration() })
            .menuShortcut(.debugLastConfiguration, in: preset)
            .disabled(!(workspace?.run.canRunLast ?? false))
        Button("Run in Context", action: { workspace?.run.runInContext(debug: false) })
            .menuShortcut(.runInContext, in: preset)
        Button("Debug in Context", action: { workspace?.run.runInContext(debug: true) })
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
                workspace?.profiler.lineHintsPreferenceChanged()
            }
        ))
        Menu("Recent Profiles") { IDERecentProfilesItems(ref: ref) }
            .disabled(workspace?.hasOpenProject != true)
        Button("Open Profiler Recording…", systemImage: "flame") { workspace?.chooseProfilerRecording() }
            .disabled(workspace == nil)
        Button("Open Heap Dump…", systemImage: "memorychip") { workspace?.chooseHeapDump() }
            .disabled(workspace == nil)
        IDEMenuContributions(menu: .run, ref: ref)
        Divider()
        Button("Attach to Process…", action: { workspace?.showAttachToProcess() })
            .disabled(workspace == nil)
        Button("Edit Configurations…", action: { workspace?.run.editRunConfiguration() })
            .disabled(!(workspace?.run.canEditRunConfiguration ?? false))
        Button("Save Temporary Configuration", action: { workspace?.run.saveSelectedTemporaryRunConfiguration() })
            .disabled(!(workspace?.run.hasTemporaryRunConfigurationSelected ?? false))
        Divider()
        Button("Toggle Breakpoint", action: { workspace?.toggleBreakpointAtCaret() })
            .menuShortcut(.toggleBreakpoint, in: preset)
        Button("View Breakpoints…", action: { workspace?.viewBreakpoints() })
            .menuShortcut(.viewBreakpoints, in: preset)
        Toggle("Mute Breakpoints", isOn: Binding(
            get: { workspace?.debugger.breakpointsMuted ?? false },
            set: { workspace?.debugger.setBreakpointsMuted($0) }
        ))
        .menuShortcut(.muteBreakpoints, in: preset)
        Divider()
        Button("Resume", action: { workspace?.debugger.resume() })
            .menuShortcut(.debugResume, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Pause", action: { workspace?.debugger.pause() })
            .menuShortcut(.debugPause, in: preset)
            .disabled(!(workspace?.debugger.isRunning ?? false))
        Button("Step Over", action: { workspace?.debugger.stepOver() })
            .menuShortcut(.debugStepOver, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Step Into", action: { workspace?.debugger.stepInto() })
            .menuShortcut(.debugStepInto, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Step Out", action: { workspace?.debugger.stepOut() })
            .menuShortcut(.debugStepOut, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Smart Step Into", action: { workspace?.debugger.smartStepInto() })
            .menuShortcut(.debugSmartStepInto, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Force Step Into", action: { workspace?.debugger.forceStepInto() })
            .menuShortcut(.debugForceStepInto, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Run to Cursor", action: { workspace?.debugger.runToCursor(force: false) })
            .menuShortcut(.debugRunToCursor, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Force Run to Cursor", action: { workspace?.debugger.runToCursor(force: true) })
            .menuShortcut(.debugForceRunToCursor, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Drop Frame", action: { workspace?.debugger.dropFrame() })
            .menuShortcut(.debugDropFrame, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Force Return…", action: { workspace?.debugger.forceReturn() })
            .menuShortcut(.debugForceReturn, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Show Execution Point", action: { workspace?.debugger.showExecutionPoint() })
            .menuShortcut(.showExecutionPoint, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Trace Current Stream Chain", action: { workspace?.debugger.traceCurrentStream() })
            .menuShortcut(.traceStream, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Divider()
        Button("Evaluate Expression…", action: { workspace?.debugger.showEvaluateExpression() })
            .menuShortcut(.evaluateExpression, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Button("Quick Evaluate Expression", action: { workspace?.debugger.quickEvaluate() })
            .menuShortcut(.quickEvaluate, in: preset)
            .disabled(!(workspace?.debugger.isStopped ?? false))
        Divider()
        Button("Stop", action: { workspace?.debugger.stop() })
            .menuShortcut(.debugStop, in: preset)
            .disabled(!(workspace?.debugger.java.isActive == true || workspace?.debugger.dap.isActive == true))
    }
}

/// Run ▸ Recent Profiles. A view of its own because listing the runs reads their folders: the rest of
/// the menu follows the debugger, and a step must not read the disk again.
private struct IDERecentProfilesItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        // A view builder needs the `let`.
        // swiftlint:disable:next redundant_discardable_let
        let _ = IDEBodyDiagnostics.note("IDERecentProfilesItems")
        let recent = workspace?.profiler.recentProfiles() ?? []
        if recent.isEmpty {
            Text("No Profiles Yet")
        } else {
            ForEach(recent) { profile in
                Button("\(profile.title) · \(profile.detail)") { workspace?.openRecentProfile(profile) }
            }
        }
    }
}
