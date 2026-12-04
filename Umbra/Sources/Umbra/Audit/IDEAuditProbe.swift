import AppKit
import EditorIntelligence
import Foundation
import Observation
import Penumbra

#if DEBUG || UMBRA_AUDIT_PROBE

/// Drives the real window for `audit/intellij` (phase 0 of the IntelliJ parity plan): opens a
/// disposable copy of a project, types and invokes editor actions through the same `TextView` paths a
/// keystroke or menu item takes, and writes what happened, with timings, to a JSON report.
///
/// It is compiled only into Debug builds and into builds made with `-Xswiftc -DUMBRA_AUDIT_PROBE`
/// (the audit's release run), never into the shipped app, and it refuses to start unless every user
/// store points into its disposable root (same rule as `IDERecoveryHarness`): `UMBRA_AUDIT_PROBE_ROOT`,
/// `HOME`, `CFFIXED_USER_HOME`, `--session-dir`, and an executable named `UmbraAuditProbe…`.
///
/// What it does not do: synthesize key events (System Events scripting is not available), so a menu
/// or shortcut is replaced by `TextView.perform(_:)`, and a prompt is answered by wrapping the
/// controller's own callback (`onRequestRename`). Each report entry says which path it took.
///
/// `scripts/audit-probe.sh` builds, copies the fixture, launches and collects the report.
/// Counts how often each named group of reads is invalidated, to find what wakes a view that re-evaluates with
/// nothing visible changing. Each entry re-arms itself after it fires; `groups` are the reads one `body` makes.
@MainActor
final class ObservationFireCounter {
    private(set) var fires: [String: Int] = [:]

    func watch(_ name: String, _ read: @escaping @MainActor () -> Void) {
        withObservationTracking(read, onChange: { [weak self] in
            Task { @MainActor in
                self?.fires[name, default: 0] += 1
                self?.watch(name, read)
            }
        })
    }

    func installForWorkspace(_ workspace: IDEWorkspace) {
        watch("sidebar.selectedSidebarTab") { _ = workspace.selectedSidebarTab }
        watch("sidebar.closedSidebarTabs") { _ = workspace.closedSidebarTabs }
        for descriptor in IDESidebarTabs.all {
            watch("sidebar.available.\(descriptor.tab.rawValue)") { _ = descriptor.isAvailable(workspace) }
        }
        watch("sidebar.activeSidebarTab") { _ = workspace.activeSidebarTab }
        watch("bottom.selectedBottomTab") { _ = workspace.selectedBottomTab }
        watch("bottom.expanded") { _ = workspace.isBottomPanelExpanded }
        watch("bottom.languageModuleBottomTabs") { _ = workspace.languageModuleBottomTabs().map(\.tab) }
        watch("bottom.showsRunTab") { _ = workspace.showsRunTab }
        watch("bottom.showsSourceControlTab") { _ = workspace.showsSourceControlTab }
        watch("git.workspaceGitStatusProperty") { _ = workspace.gitStatus }
        watch("git.isChromeVisible") { _ = workspace.gitStatus.isChromeVisible }
        watch("git.refreshState") { _ = workspace.gitStatus.refreshState }
        watch("bottom.gradleBusy") { _ = workspace.gradle.isBusy }
        watch("bottom.gradleSyncState") { _ = workspace.gradle.syncState }
        watch("bottom.gradleConsoleLines") { _ = workspace.gradle.console.lines.count }
        watch("bottom.isTerminalVisible") { _ = workspace.isTerminalVisible }
        watch("bottom.terminalHeight") { _ = workspace.terminalHeight }
    }
}

@MainActor
enum IDEAuditProbe {
    static weak var syncMonitor: MainThreadStallMonitor?

    struct Script: Decodable {
        var captureSyncStacks: Bool?
        var report: String
        var steps: [Step]
    }

    struct Step: Decodable {
        var op: String
        var label: String?
        var path: String?
        var paths: [String]?
        /// `select` / `type` / `completion`: the caret goes to just after the first occurrence of this text.
        var after: String?
        var before: String?
        var text: String?
        var action: String?
        var name: String?
        var seconds: Double?
        var expect: [String]?
        var count: Int?
        /// Moves the resolved caret by this many UTF-16 units (negative: left).
        var delta: Int?
    }

    nonisolated static var scriptPath: String? { ProcessInfo.processInfo.environment["UMBRA_AUDIT_PROBE_SCRIPT"] }

    static func installIfRequested() {
        guard let scriptPath else { return }
        if let problem = isolationProblem() {
            FileHandle.standardError.write(Data("UmbraAuditProbe refused to start: \(problem)\n".utf8))
            exit(64)
        }
        IDEWorkspace.suppressesFirstRunGuide = true
        Task { @MainActor in await run(scriptPath: scriptPath) }
    }

    nonisolated static func isolationProblem(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments,
        processName: String = ProcessInfo.processInfo.processName
    ) -> String? {
        guard let root = environment["UMBRA_AUDIT_PROBE_ROOT"], root.hasPrefix("/"), root.count > 8 else {
            return "UMBRA_AUDIT_PROBE_ROOT must be an absolute disposable folder"
        }
        func canonical(_ path: String) -> String {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            for prefix in ["/private/tmp", "/private/var", "/private/etc"] where standardized == prefix || standardized.hasPrefix(prefix + "/") {
                return String(standardized.dropFirst("/private".count))
            }
            return standardized
        }
        let rootPath = canonical(root)
        func inside(_ path: String?) -> Bool {
            guard let path else { return false }
            let standardized = canonical(path)
            return standardized == rootPath || standardized.hasPrefix(rootPath + "/")
        }
        guard inside(environment["HOME"]), inside(environment["CFFIXED_USER_HOME"]) else {
            return "HOME and CFFIXED_USER_HOME must be inside the probe root"
        }
        guard let session = IDESessionFiles.sessionDirectoryOverride(arguments: arguments), inside(session.path) else {
            return "--session-dir must be inside the probe root"
        }
        guard processName.hasPrefix("UmbraAuditProbe") else {
            return "the executable must be a copy named UmbraAuditProbe… (its own UserDefaults domain)"
        }
        return nil
    }

    // MARK: - Run

    private static func run(scriptPath: String) async {
        guard let data = FileManager.default.contents(atPath: scriptPath),
              let script = try? JSONDecoder().decode(Script.self, from: data) else {
            FileHandle.standardError.write(Data("UmbraAuditProbe: unreadable script \(scriptPath)\n".utf8))
            exit(65)
        }
        let workspace = await firstWorkspace()
        await workspace.sessionRestoreTask?.value
        CompletionLatencyTrace.setEnabled(true)
        let stalls = MainThreadStallMonitor()
        if script.captureSyncStacks == true {
            syncMonitor = stalls
            stalls.enableSyncCapture()
        }
        stalls.installRunLoopObserver()
        stalls.start()
        let observed = ObservationFireCounter()
        observed.installForWorkspace(workspace)

        var results: [[String: Any]] = []
        let started = DispatchTime.now().uptimeNanoseconds
        for (index, step) in script.steps.enumerated() {
            let label = step.label ?? "\(index):\(step.op)"
            stalls.currentLabel = label
            // Where the run is, for a script that hangs: the runner reads this when no report arrives.
            let progress: [String: Any] = ["running": label, "done": results.map { $0["label"] ?? "" }, "observed": observed.fires]
            if let json = try? JSONSerialization.data(withJSONObject: progress) {
                try? json.write(to: URL(fileURLWithPath: script.report + ".progress"), options: .atomic)
            }
            let began = DispatchTime.now().uptimeNanoseconds
            let bodiesBefore = IDEBodyDiagnostics.counts
            var entry: [String: Any]
            do {
                entry = try await perform(step, in: workspace, stalls: stalls)
            } catch {
                entry = ["ok": false, "error": "\(error)"]
            }
            entry["label"] = label
            entry["op"] = step.op
            entry["ms"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            // SwiftUI `body` evaluations this step caused, by view (the views that call `IDEBodyDiagnostics.note`).
            var bodyDeltas: [String: Int] = [:]
            for (view, count) in IDEBodyDiagnostics.counts where count > (bodiesBefore[view] ?? 0) {
                bodyDeltas[view] = count - (bodiesBefore[view] ?? 0)
            }
            if !bodyDeltas.isEmpty { entry["bodies"] = bodyDeltas }
            results.append(entry)
        }
        stalls.stop()
        let report: [String: Any] = [
            "pid": Int(getpid()),
            "processName": ProcessInfo.processInfo.processName,
            "totalMs": Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6,
            "stalls": stalls.summary(),
            "observed": observed.fires,
            "steps": results,
            "ready": true,
        ]
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: URL(fileURLWithPath: script.report), options: .atomic)
        }
        // The script ends the process.
    }

    private struct ProbeError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    private static func perform(_ step: Step, in workspace: IDEWorkspace, stalls: MainThreadStallMonitor) async throws -> [String: Any] {
        switch step.op {
        case "wait":
            try? await Task.sleep(for: .seconds(step.seconds ?? 1))
            return ["ok": true]

        case "openFolder":
            guard let path = step.path else { throw ProbeError("openFolder needs path") }
            workspace.openProjectFolder(URL(fileURLWithPath: path))
            return ["ok": true, "title": workspace.window?.title ?? ""]

        case "waitIndexed":
            // Ready means a class of the project (`name`, qualified) resolves in the index. `canProveAbsence`
            // also needs a complete classpath, which only a trusted Gradle sync gives, so it is reported
            // beside the result and never waited on.
            guard let name = step.name else { throw ProbeError("waitIndexed needs name (a qualified class)") }
            let index = workspace.javaSupport.javaIndex
            let deadline = Date().addingTimeInterval(step.seconds ?? 60)
            var ready = false
            while Date() < deadline {
                if await index.classStub(qualifiedName: name) != nil { ready = true; break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return ["ok": ready, "classResolved": ready, "hasPlatformClasses": await index.hasPlatformClasses,
                    "canProveAbsence": await index.canProveAbsence]

        case "open":
            guard let path = step.path else { throw ProbeError("open needs path") }
            let outer = stalls.currentLabel
            let began = DispatchTime.now().uptimeNanoseconds
            stalls.currentLabel = outer + "/openDocument"
            await workspace.openDocument(from: URL(fileURLWithPath: path))
            let opened = DispatchTime.now().uptimeNanoseconds
            stalls.currentLabel = outer + "/host"
            let host = workspace.host(for: workspace.workbench.activePaneID)
            let hosted = DispatchTime.now().uptimeNanoseconds
            stalls.currentLabel = outer + "/waitLoaded"
            await waitUntil { host.loadedDocumentID != nil && host.textView.documentLength > 0 }
            stalls.currentLabel = outer
            var entry = location(in: workspace)
            entry["openDocumentMs"] = Double(opened - began) / 1e6
            entry["hostMs"] = Double(hosted - opened) / 1e6
            entry["waitLoadedMs"] = Double(DispatchTime.now().uptimeNanoseconds - hosted) / 1e6
            return entry

        case "select":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            guard let offset = offset(of: step, in: host.textView) else { throw ProbeError("text not found: \(step.after ?? step.before ?? "?")") }
            host.textView.selectedRange = NSRange(location: offset, length: 0)
            return location(in: workspace)

        case "type":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            if step.after != nil || step.before != nil {
                guard let offset = offset(of: step, in: host.textView) else { throw ProbeError("text not found") }
                host.textView.selectedRange = NSRange(location: offset, length: 0)
            }
            for character in step.text ?? "" { host.textView.insertText(String(character)) }
            return location(in: workspace)

        case "backspace":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            let caret = host.textView.selectedRange.location
            let count = min(step.count ?? 1, caret)
            host.textView.selectedRange = NSRange(location: caret - count, length: count)
            host.textView.insertText("")
            return location(in: workspace)

        case "typeTimed":
            // Each character through `insertText`, timing the synchronous call; `seconds` is the pause between
            // characters. Layout is flushed later on the main queue, which the stall monitor covers.
            let host = workspace.host(for: workspace.workbench.activePaneID)
            if step.after != nil || step.before != nil {
                guard let offset = offset(of: step, in: host.textView) else { throw ProbeError("text not found") }
                host.textView.selectedRange = NSRange(location: offset, length: 0)
            }
            var costs: [Double] = []
            for character in step.text ?? "" {
                let began = DispatchTime.now().uptimeNanoseconds
                host.textView.insertText(String(character))
                costs.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
                try? await Task.sleep(for: .seconds(step.seconds ?? 0.02))
            }
            costs.sort()
            func percentile(_ p: Double) -> Double { costs.isEmpty ? 0 : costs[min(costs.count - 1, Int(Double(costs.count) * p))] }
            return ["ok": true, "characters": costs.count, "insertTextP50Ms": percentile(0.5), "insertTextP95Ms": percentile(0.95),
                    "insertTextMaxMs": costs.last ?? 0, "path": "TextView.insertText (synchronous cost only)"]

        case "completion":
            return await completion(step, in: workspace)

        case "action":
            guard let action = step.action else { throw ProbeError("action needs action") }
            let host = workspace.host(for: workspace.workbench.activePaneID)
            let began = DispatchTime.now().uptimeNanoseconds
            let start = location(in: workspace)
            let handled = host.textView.perform(EditorActionID(action))
            let deadline = Date().addingTimeInterval(step.seconds ?? 0.6)
            var moved = false
            while Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
                let now = location(in: workspace)
                if (now["file"] as? String) != (start["file"] as? String) || (now["caret"] as? Int) != (start["caret"] as? Int) { moved = true; break }
            }
            var entry = location(in: workspace)
            entry["moved"] = moved
            entry["movedAfterMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            entry["handled"] = handled
            entry["path"] = "TextView.perform(\(action))"
            return entry

        case "rename":
            return await rename(step, in: workspace)

        case "quickFix":
            return await quickFix(step, in: workspace)

        case "editAndWait":
            return await editAndWait(step, in: workspace)

        case "undoRefactoring":
            let undone = await workspace.undoRefactoring()
            try? await Task.sleep(for: .milliseconds(300))
            return ["ok": undone, "path": "IDEWorkspace.undoRefactoring (the Edit menu item's action)"]

        case "readFiles":
            // `text` is what a refactoring sees (the open buffer, else the disk); `disk` is the file itself.
            var files: [String: Any] = [:]
            for path in step.paths ?? [] {
                let url = URL(fileURLWithPath: path)
                let disk = try? String(contentsOfFile: path, encoding: .utf8)
                let buffer = workspace.openBufferText(for: url)
                files[path] = [
                    "exists": disk != nil || buffer != nil,
                    "open": buffer != nil,
                    "text": buffer ?? disk ?? "",
                    "disk": disk ?? "",
                ] as [String: Any]
            }
            return ["ok": true, "files": files]

        case "showTab":
            // Selects an open tab (what a click on it does) and reads the editor's text.
            guard let path = step.path else { throw ProbeError("showTab needs path") }
            let target = URL(fileURLWithPath: path).standardizedFileURL.path
            guard let document = workspace.workbench.allDocuments().first(where: { $0.url?.standardizedFileURL.path == target }),
                  let pane = workspace.workbench.panes.first(where: { $0.documents.contains { $0 === document } }) else {
                return ["ok": false, "error": "no open tab for \(path)"]
            }
            workspace.selectTab(document.id, in: pane.id)
            let host = workspace.host(for: pane.id)
            await waitUntil { host.loadedDocumentID == document.id }
            try? await Task.sleep(for: .milliseconds(300))
            return ["ok": true, "text": host.textView.text, "dirty": document.isDirty]

        case "documents":
            // Every document in the workbench, loaded in a pane or not: path, dirty flag, whether a pane holds it,
            // and the text a refactoring would read (`sourceText`) beside what the disk has.
            let docs: [[String: Any]] = workspace.workbench.allDocuments().compactMap { document in
                guard document.contentKind == .text else { return nil }
                let path = document.url?.standardizedFileURL.path
                let text = workspace.sourceText(for: document)
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { $0.contains("apply") || $0.contains("transform") }.map(String.init)
                let inPane = workspace.workbench.panes.contains { $0.documents.contains { $0 === document } }
                return ["path": path ?? "(untitled)", "dirty": document.isDirty, "inPane": inPane, "textLength": text.utf16.count,
                        "matchingLines": lines]
            }
            return ["ok": true, "documents": docs]

        case "bufferText":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            return ["ok": true, "text": host.textView.text, "path": host.textView.documentURL?.path ?? ""]

        case "blockMain":
            // Known answer for the stall monitors: the main thread is busy for exactly `seconds`.
            let until = DispatchTime.now().uptimeNanoseconds + UInt64((step.seconds ?? 0.3) * 1e9)
            while DispatchTime.now().uptimeNanoseconds < until { }
            return ["ok": true, "path": "spin on the main thread"]

        case "burnCPU":
            // Control: every core busy for `seconds` while the main thread idles. A monitor that reports a
            // stall here is measuring scheduling delay, not main-thread work.
            let cores = ProcessInfo.processInfo.activeProcessorCount
            let until = DispatchTime.now().uptimeNanoseconds + UInt64((step.seconds ?? 1.0) * 1e9)
            for _ in 0..<cores {
                let thread = Thread {
                    var x = 0.0
                    while DispatchTime.now().uptimeNanoseconds < until { x += 1; if x > 1e12 { x = 0 } }
                }
                thread.qualityOfService = step.name == "background" ? .background : .userInitiated
                thread.start()
            }
            try? await Task.sleep(for: .seconds((step.seconds ?? 1.0) + 0.3))
            return ["ok": true, "cores": cores]

        case "gutterClick":
            return await gutterClick(step, in: workspace)

        case "problems":
            // What the Problems panel lists (`IDEProblemsStore.files`, all sources), waiting for at least `count` rows.
            let deadline = Date().addingTimeInterval(step.seconds ?? 10)
            let errorsOnly = step.name == "error"
            func rows() -> [[String: Any]] {
                workspace.problems.files.flatMap { file in
                    file.rows.filter { !errorsOnly || $0.diagnostic.severity == .error }.map { row in
                        ["file": row.url.lastPathComponent, "path": row.url.path,
                         "line": row.diagnostic.range.start.line + 1, "column": row.diagnostic.range.start.column,
                         "severity": "\(row.diagnostic.severity)", "source": row.diagnostic.source ?? "",
                         "message": row.diagnostic.message] as [String: Any]
                    }
                }
            }
            while Date() < deadline, rows().count < (step.count ?? 1) { try? await Task.sleep(for: .milliseconds(50)) }
            return ["ok": true, "rows": rows()]

        case "clickProblem":
            // The Problems panel's row click: `IDEWorkspace.openProblem(_:)` with the row at `count`, in the order listed.
            let all = workspace.problems.files.flatMap(\.rows)
            let wanted = all.filter {
                (step.path == nil || $0.url.lastPathComponent == step.path)
                    && (step.name == nil || $0.diagnostic.message.hasPrefix(step.name ?? ""))
            }
            guard let row = wanted.dropFirst(step.count ?? 0).first else { return ["ok": false, "error": "no such problem row", "rows": all.count] }
            // A row whose file does not exist makes the app show a modal error alert, which blocks everything:
            // report it as the finding it is rather than clicking.
            guard FileManager.default.fileExists(atPath: row.url.path) else {
                return ["ok": false, "error": "the row's file does not exist", "rowPath": row.url.path,
                        "rowMessage": row.diagnostic.message, "rowLine": row.diagnostic.range.start.line + 1,
                        "rowSource": row.diagnostic.source ?? ""]
            }
            workspace.openProblem(row)
            try? await Task.sleep(for: .seconds(step.seconds ?? 1.0))
            var entry = location(in: workspace)
            entry["expectedFile"] = row.url.lastPathComponent
            entry["expectedLine"] = row.diagnostic.range.start.line + 1
            entry["expectedColumn"] = row.diagnostic.range.start.column
            entry["message"] = row.diagnostic.message
            entry["path"] = "IDEWorkspace.openProblem (what IDEProblemListView calls on a row click)"
            return entry

        case "clickConsoleLink":
            var entry = clickConsoleLink(file: step.path, count: step.count ?? 0, in: workspace)
            try? await Task.sleep(for: .seconds(step.seconds ?? 1.0))
            entry.merge(location(in: workspace)) { current, _ in current }
            return entry

        case "waitSheet":
            let deadline = Date().addingTimeInterval(step.seconds ?? 10)
            while Date() < deadline, workspace.window?.attachedSheet == nil { try? await Task.sleep(for: .milliseconds(50)) }
            return runState(in: workspace).merging(["ok": workspace.window?.attachedSheet != nil]) { a, _ in a }

        case "buildGradle":
            // The toolbar's Build Project button (`IDEGradleProjectSystem.toolbarItems`): `buildGradleProject()`.
            let began = DispatchTime.now().uptimeNanoseconds
            workspace.buildGradleProject()
            try? await Task.sleep(for: .milliseconds(300))
            let deadline = Date().addingTimeInterval(step.seconds ?? 120)
            while Date() < deadline, workspace.gradle.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            var state = runState(in: workspace)
            state["buildMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            state["stillBusy"] = workspace.gradle.isBusy
            state["gradleConsoleFull"] = String(workspace.gradle.console.lines.map(\.text).joined(separator: "\n").suffix(3000))
            state["ok"] = true
            return state

        case "waitDebugStop":
            // Until the session is stopped (`want` = "stopped") or ended (`want` = "ended"), then what it shows.
            let wantStop = step.name != "ended"
            let began = DispatchTime.now().uptimeNanoseconds
            let deadline = Date().addingTimeInterval(step.seconds ?? 30)
            func reached() -> Bool {
                if wantStop { return workspace.debugSession.isStopped }
                if case .terminated = workspace.debugSession.state { return true }
                return !workspace.debugSession.isActive
            }
            while Date() < deadline, !reached() { try? await Task.sleep(for: .milliseconds(10)) }
            var state = debugState(in: workspace)
            state["waitedMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            state["reached"] = reached()
            // The editor repaints on the main queue after the stop; give it a turn, then read it again.
            try? await Task.sleep(for: .milliseconds(400))
            state.merge(debugState(in: workspace)) { _, new in new }
            state["ok"] = true
            return state

        case "debugStep":
            // The Debug panel's toolbar buttons call these on the session.
            let session = workspace.debugSession
            let line = session.stackFrames.first?.line
            switch step.action {
            case "stepOver": session.stepOver()
            case "stepInto": session.stepInto()
            case "stepOut": session.stepOut()
            case "resume": session.resume()
            default: return ["ok": false, "error": "unknown step action"]
            }
            let began = DispatchTime.now().uptimeNanoseconds
            // Leave the stop, then wait for the next one.
            let deadline = Date().addingTimeInterval(step.seconds ?? 15)
            while Date() < deadline, session.isStopped, session.stackFrames.first?.line == line { try? await Task.sleep(for: .milliseconds(5)) }
            while Date() < deadline, !session.isStopped, session.isActive { try? await Task.sleep(for: .milliseconds(5)) }
            var state = debugState(in: workspace)
            state["stepMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            try? await Task.sleep(for: .milliseconds(400))
            state.merge(debugState(in: workspace)) { _, new in new }
            state["ok"] = true
            return state

        case "debugEvaluate":
            let began = DispatchTime.now().uptimeNanoseconds
            let result = await workspace.debugSession.evaluate(step.text ?? "", record: false)
            var state: [String: Any] = ["ok": true, "expression": step.text ?? ""]
            switch result {
            case .value(let value): state["value"] = value.value; state["type"] = value.type
            case .failure(let message): state["failure"] = message
            }
            state["evaluateMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            return state

        case "stopDebug":
            workspace.stopDebugging()
            try? await Task.sleep(for: .milliseconds(800))
            var state = debugState(in: workspace)
            state["ok"] = true
            return state

        case "dismissSheet":
            // Answers the alert sheet with its second button (Cancel / Don't Trust), as a person would.
            guard let window = workspace.window, let sheet = window.attachedSheet else { return ["ok": false, "error": "no sheet"] }
            var buttons: [NSButton] = []
            func collect(_ view: NSView) {
                if let button = view as? NSButton { buttons.append(button) }
                view.subviews.forEach(collect)
            }
            if let content = sheet.contentView { collect(content) }
            if let cancel = buttons.first(where: { $0.title == (step.name ?? "Don't Trust") }) {
                cancel.performClick(nil)
            } else {
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
            for _ in 0..<60 where window.attachedSheet != nil { try? await Task.sleep(for: .milliseconds(50)) }
            return ["ok": window.attachedSheet == nil]

        case "runState":
            return runState(in: workspace)

        case "stopRuns":
            workspace.runs.stopAll()
            try? await Task.sleep(for: .milliseconds(500))
            return runState(in: workspace)

        case "waitGradleSynced":
            // The Gradle sync the trust sheet started: waits until it is no longer awaiting or running, then
            // reports how it ended and what the index can prove (`canProveAbsence` needs the synced classpath).
            let began = DispatchTime.now().uptimeNanoseconds
            let deadline = Date().addingTimeInterval(step.seconds ?? 300)
            while Date() < deadline {
                let state = workspace.gradle.syncState
                if case .syncing = state {} else if case .awaitingTrust = state {} else { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let index = workspace.javaSupport.javaIndex
            // The index may still be building after the sync: wait for the classpath to be complete.
            let proveDeadline = Date().addingTimeInterval(step.seconds.map { min($0, 120) } ?? 120)
            while Date() < proveDeadline, !(await index.canProveAbsence) { try? await Task.sleep(for: .milliseconds(100)) }
            return ["ok": true, "syncState": String(describing: workspace.gradle.syncState),
                    "syncMs": Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6,
                    "canProveAbsence": await index.canProveAbsence, "hasPlatformClasses": await index.hasPlatformClasses,
                    "console": String(workspace.gradle.console.lines.map(\.text).joined(separator: "\n").suffix(6000))]

        case "stallMark":
            return ["ok": true, "stalls": stalls.summary()]

        default:
            throw ProbeError("unknown op \(step.op)")
        }
    }

    // MARK: - Completion

    /// Types `text` after a marker through `insertText` (the keystroke path), then waits for the popup's
    /// first draw and reports the controller's own timeline (`CompletionLatencyTrace`).
    private static func completion(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let offset = offset(of: step, in: host.textView) else { return ["ok": false, "error": "marker not found"] }
        host.textView.selectedRange = NSRange(location: offset, length: 0)
        host.intelligenceController?.dismissCompletion()
        CompletionLatencyTrace.reset()
        let triggered = DispatchTime.now().uptimeNanoseconds
        var typed = step.text ?? "."
        let invokeExplicit = typed.isEmpty
        if invokeExplicit {
            _ = host.textView.perform(EditorActionID("triggerCompletion"))
        } else {
            for character in typed { host.textView.insertText(String(character)) }
        }
        typed = invokeExplicit ? "(triggerCompletion)" : typed
        let deadline = Date().addingTimeInterval(step.seconds ?? 5)
        var drawn: CompletionLatencyTrace.Event?
        while Date() < deadline {
            if let event = CompletionLatencyTrace.events().first(where: { $0.name == "panelDraw" }) { drawn = event; break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let events = CompletionLatencyTrace.events()
        let origin = events.map(\.nanoseconds).min() ?? triggered
        let timeline = events.map { ["event": $0.name, "ms": Double($0.nanoseconds &- origin) / 1e6, "detail": $0.detail] as [String: Any] }
        let presented = events.first(where: { $0.name == "presented" })
        let items = host.intelligenceController?.visibleCompletionItems.map(\.label) ?? []
        var entry: [String: Any] = [
            "ok": drawn != nil,
            "trigger": typed,
            "path": "TextView.insertText / perform(triggerCompletion), then CompletionLatencyTrace panelDraw",
            "timeline": timeline,
            "items": items,
            "itemCount": items.count,
        ]
        if let drawn { entry["triggerToPanelDrawMs"] = Double(drawn.nanoseconds &- triggered) / 1e6 }
        if let presented { entry["triggerToPresentedMs"] = Double(presented.nanoseconds &- triggered) / 1e6 }
        if let expect = step.expect { entry["expectedPresent"] = expect.allSatisfy { name in items.contains { $0.hasPrefix(name) } } }
        host.intelligenceController?.dismissCompletion()
        return entry
    }

    // MARK: - Gutter

    private static func findView(named name: String, in root: NSView) -> NSView? {
        if String(describing: type(of: root)) == name { return root }
        for child in root.subviews { if let found = findView(named: name, in: child) { return found } }
        return nil
    }

    /// A left mouse-down through the window's own event dispatch on the line-marker column, at the middle of
    /// `line`'s text row. The gutter hit-tests it, the workspace builds the Run / Debug menu, and the probe
    /// takes the menu (`IDERunGutterMenu.auditPresenter`) instead of letting it block, then chooses the item
    /// whose title starts with `name` (`performActionForItem`, which fires what choosing it would).
    private static func gutterClick(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let textView = host.textView
        guard let window = textView.window else { return ["ok": false, "error": "the editor is not in a window"] }
        guard let offset = offset(of: step, in: textView), let place = textView.textLocation(at: offset) else {
            return ["ok": false, "error": "marker not found"]
        }
        let isLineNumber = step.action == "lineNumber"
        let columnName = isLineNumber ? "LineNumberView" : "GutterLineMarkerView"
        guard let markerView = findView(named: columnName, in: textView) else {
            return ["ok": false, "error": "no \(columnName) in the editor"]
        }
        let line = place.lineNumber + 1
        let rect = textView.caretRectInViewport(at: offset - place.column)
        let columnInTextView = markerView.convert(markerView.bounds, to: textView)
        let inWindow = textView.convert(CGPoint(x: columnInTextView.midX, y: rect.midY), to: nil)
        let hit = window.contentView?.superview?.hitTest(inWindow)
        func mouse(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else { return ["ok": false, "error": "no event"] }

        var menu: NSMenu?
        IDERunGutterMenu.auditPresenter = { menu = $0 }
        defer { IDERunGutterMenu.auditPresenter = nil }
        // A click on a window of an inactive app only activates it; make it key first and say whether that worked.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<50 where !(window.isKeyWindow && NSApp.isActive) { try? await Task.sleep(for: .milliseconds(20)) }
        let keyBefore = window.isKeyWindow
        let activeBefore = NSApp.isActive
        let began = DispatchTime.now().uptimeNanoseconds
        var delivery = "NSWindow.sendEvent"
        window.sendEvent(down)
        window.sendEvent(up)
        if menu == nil, !isLineNumber || !keyBefore, !keyBefore, let hit {
            // The window cannot become key here (no window server focus): deliver the same event to the view the
            // window would have hit. The hit test and the view's handler are still the real ones.
            delivery = "hit view's mouseDown (window not key)"
            hit.mouseDown(with: down)
            hit.mouseUp(with: up)
        }
        let markerFrame = markerView.convert(markerView.bounds, to: nil)
        var entry: [String: Any] = [
            "line": line,
            "markerFrameInWindow": "\(markerFrame)",
            "clickPointInWindow": "\(inWindow)",
            "caretRectInViewport": "\(rect)",
            "decorationsOnTextView": textView.gutterDecorations.map { "\($0.line):\($0.placement)" },
            "hitView": hit.map { String(describing: type(of: $0)) } ?? "nil",
            "windowWasKey": keyBefore, "appWasActive": activeBefore,
        ]
        entry["path"] = "\(delivery) with a left mouse-down on the line-marker column; the pop-up is taken by the probe"
        if isLineNumber {
            // A plain click on a line number toggles a breakpoint (`javaGutterLineClicked`); no menu.
            try? await Task.sleep(for: .milliseconds(200))
            if workspace.breakpoints.filter({ $0.kind == .line }).isEmpty, !keyBefore {
                // The app is not active, so the window ignores the click. Call the handler the gutter would
                // have called (`gutterLineClickHandler`), with the same event; the report says so.
                entry["path"] = "TextView.gutterLineClickHandler (the window was not key, so the mouse event was not handled)"
                _ = textView.gutterLineClickHandler?(GutterLineClick(line: line, isSecondary: false, event: down))
                try? await Task.sleep(for: .milliseconds(200))
            }
            entry["breakpointLines"] = workspace.breakpoints.filter { $0.kind == .line }.map(\.line)
            entry["ok"] = true
            return entry
        }
        guard let menu else {
            entry["ok"] = false
            entry["error"] = "the click opened no menu"
            return entry
        }
        entry["clickToMenuMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        entry["menuItems"] = titles
        guard let wanted = step.name, let index = menu.items.firstIndex(where: { $0.title.hasPrefix(wanted) }) else {
            entry["ok"] = step.name == nil
            return entry
        }
        let sessionsBefore = workspace.runs.sessions.count
        let chosen = DispatchTime.now().uptimeNanoseconds
        menu.performActionForItem(at: index)
        entry["chose"] = menu.items[index].title
        let deadline = Date().addingTimeInterval(step.seconds ?? 10)
        while Date() < deadline {
            if workspace.runs.sessions.count > sessionsBefore, let session = workspace.runs.selected, !session.isActive || session.isRunning { break }
            if workspace.window?.attachedSheet != nil || workspace.debugSession.isStopped { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        entry["menuToSessionMs"] = Double(DispatchTime.now().uptimeNanoseconds - chosen) / 1e6
        entry["ok"] = true
        entry.merge(runState(in: workspace)) { _, new in new }
        return entry
    }

    /// What the Debug tool window and the editor show: the session, its frames and variables, the execution-line
    /// band and the inline values in the editors, and whether the Debug tab is the one selected.
    private static func debugState(in workspace: IDEWorkspace) -> [String: Any] {
        let session = workspace.debugSession
        var state: [String: Any] = ["debugActive": session.isActive, "debugStopped": session.isStopped]
        switch session.state {
        case .idle: state["debugState"] = "idle"
        case .launching: state["debugState"] = "launching"
        case .running: state["debugState"] = "running"
        case .stopped(let file, let line, let reason): state["debugState"] = "stopped"; state["stopFile"] = file.lastPathComponent
            state["stopLine"] = line; state["stopReason"] = reason
        case .terminated: state["debugState"] = "terminated"
        case .failed(let message): state["debugState"] = "failed"; state["debugFailure"] = message
        }
        state["frames"] = session.stackFrames.map { "\($0.className).\($0.name):\($0.line)" }
        state["variables"] = session.variables.map { "\($0.name ?? "?") (\($0.type)) = \($0.value)" }
        state["debugTabSelected"] = workspace.isBottomTabSelected(.debug)
        var bands: [[String: Any]] = []
        var hints: [[String: Any]] = []
        for pane in workspace.workbench.panes {
            guard let textView = workspace.hostCache.peek(pane.id)?.textView else { continue }
            for band in textView.lineBackgrounds { bands.append(["line": band.line, "count": band.lineCount, "pane": "\(pane.id)".suffix(4).description]) }
            for hint in textView.supplementaryInlayHints {
                let line = (textView.textLocation(at: hint.utf16Offset)?.lineNumber ?? -1) + 1
                hints.append(["line": line, "label": hint.label])
            }
        }
        state["executionBands"] = bands
        state["inlineValues"] = hints
        state["debugConsole"] = String(session.console.chunks.map(\.text).joined().suffix(400))
        state["breakpointVerification"] = session.breakpointVerification.mapValues { $0 }.map { "\($0.key.uuidString.prefix(8)): \($0.value)" }
        return state
    }

    private static func runState(in workspace: IDEWorkspace) -> [String: Any] {
        let sessions = workspace.runs.sessions
        var state: [String: Any] = ["sessionCount": sessions.count]
        if let session = workspace.runs.selected {
            state["sessionStatus"] = session.statusText
            state["sessionActive"] = session.isActive
            state["sessionTitle"] = session.title
            state["sessionCommand"] = session.commandLine ?? ""
            state["sessionLog"] = String(session.log.plainText.prefix(1200))
        }
        // Why a launch did not start: the run problem goes to the Gradle console as a note and the draft opens.
        if let draft = workspace.runConfigurationDraft {
            state["draftOpened"] = draft.displayName
            state["draftProblems"] = workspace.javaRun.validationProblems(for: draft).map(\.message)
        }
        state["gradleConsoleTail"] = String(workspace.gradle.console.lines.map(\.text).joined(separator: "\n").suffix(600))
        if let sheet = workspace.window?.attachedSheet {
            var texts: [String] = []
            func collect(_ view: NSView) {
                if let field = view as? NSTextField, !field.stringValue.isEmpty { texts.append(field.stringValue) }
                if let button = view as? NSButton, !button.title.isEmpty { texts.append("[\(button.title)]") }
                view.subviews.forEach(collect)
            }
            if let content = sheet.contentView { collect(content) }
            state["sheet"] = texts
        }
        state["notifications"] = workspace.notifications.items.suffix(5).map { "\($0.title) \($0.detail ?? "")" }
        return state
    }

    // MARK: - Rename and undo

    /// One edit through `TextView.insertText` (at `after`/`before`, replacing `count` units when given), then the time until the
    /// editor's own diagnostic markers change the way the step expects: a `javac` diagnostic whose message starts with `name`
    /// appears, or, with no `name`, no `javac` diagnostic is left. The clock starts when `insertText` returns.
    private static func editAndWait(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let offset = offset(of: step, in: host.textView) else { return ["ok": false, "error": "text not found"] }
        host.textView.selectedRange = NSRange(location: offset, length: step.count ?? 0)
        host.textView.insertText(step.text ?? "")
        let began = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(step.seconds ?? 20)
        func javac() -> [TextViewDiagnostic] { host.textView.diagnostics.filter { $0.source == "javac" } }
        func done() -> Bool {
            if let name = step.name { return javac().contains { $0.message.hasPrefix(name) } }
            return javac().isEmpty
        }
        var firstAny: Double?
        while !done(), Date() < deadline {
            if firstAny == nil, !host.textView.diagnostics.isEmpty { firstAny = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6 }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
        return ["ok": done(), "latencyMs": ms, "firstAnyDiagnosticMs": firstAny ?? -1,
                "javacMessages": javac().map { String($0.message.prefix(50)) },
                "path": "TextView.insertText, then TextView.diagnostics polled every 2 ms"]
    }

    /// Alt+Enter at the caret: opens the context-actions panel through `TextView.perform(.showContextActions)` (retrying
    /// until the wanted action is offered or `seconds` run out, because the compiler's errors arrive after the edit),
    /// lists its rows, and, when `name` is given, picks that row and runs the panel's own selection callback.
    private static func quickFix(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let controller = host.intelligenceController else { return ["ok": false, "error": "no intelligence controller"] }
        let view = controller.codeActionView
        let deadline = Date().addingTimeInterval(step.seconds ?? 15)
        let began = DispatchTime.now().uptimeNanoseconds
        var titles: [String] = []
        var firstOfferedMs: Double?
        while true {
            view.isHidden = true
            _ = host.textView.perform(.showContextActions)
            let panelDeadline = Date().addingTimeInterval(1.5)
            while view.isHidden, Date() < panelDeadline { try? await Task.sleep(for: .milliseconds(25)) }
            titles = []
            if !view.isHidden {
                view.selectRow(0)
                for _ in 0..<60 {
                    guard let title = view.selectedAction?.title, !titles.contains(title) else { break }
                    titles.append(title)
                    view.moveSelection(by: 1)
                }
            }
            if let wanted = step.name, titles.contains(wanted) { firstOfferedMs = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6 }
            if step.name == nil || firstOfferedMs != nil || Date() >= deadline { break }
            try? await Task.sleep(for: .milliseconds(400))
        }
        guard let wanted = step.name else { return ["ok": true, "titles": titles] }
        guard let row = titles.firstIndex(of: wanted) else {
            view.isHidden = true
            return ["ok": false, "error": "action not offered", "titles": titles,
                    "problems": workspace.problems.files.flatMap(\.rows).map { "\($0.url.lastPathComponent):\($0.diagnostic.range.start.line + 1):\($0.diagnostic.range.start.column) \($0.diagnostic.source ?? "")/\($0.diagnostic.code ?? "-"): \($0.diagnostic.message.prefix(60))" }]
        }
        let textBefore = host.textView.text
        view.selectRow(row)
        guard let action = view.selectedAction else { return ["ok": false, "error": "row has no action", "titles": titles] }
        view.onSelectAction?(action)
        try? await Task.sleep(for: .milliseconds(300))
        view.isHidden = true
        return ["ok": true, "titles": titles, "applied": wanted, "offeredAfterMs": firstOfferedMs ?? -1,
                "changed": host.textView.text != textBefore, "text": host.textView.text]
    }

    /// Runs the window's own rename: the controller prepares it and plans it, the probe answers the name
    /// prompt (by wrapping `onRequestRename`) and the preview sheet (`onPresentWorkspaceEditPlan` applies),
    /// and the edit goes through `IDEWorkspace.applyRefactoring`, which records the undo transaction.
    private static func rename(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let controller = host.intelligenceController, let newName = step.name else { return ["ok": false, "error": "no controller or name"] }
        guard let offset = offset(of: step, in: host.textView) else { return ["ok": false, "error": "marker not found"] }
        host.textView.selectedRange = NSRange(location: offset, length: 0)
        let originalRequest = controller.onRequestRename
        let originalPresent = controller.onPresentWorkspaceEditPlan
        var promptAnswered = false
        var previewShown = false
        var failure: String?
        let originalFailed = controller.onRenameFailed
        controller.onRenameFailed = { message in
            failure = message
            originalFailed?(message)
        }
        controller.onRequestRename = { target, completion in
            promptAnswered = true
            completion(newName)
        }
        controller.onPresentWorkspaceEditPlan = { plan, apply in
            previewShown = true
            Task { @MainActor in
                _ = await apply(plan.workspaceEdit())
            }
        }
        defer {
            controller.onRequestRename = originalRequest
            controller.onPresentWorkspaceEditPlan = originalPresent
            controller.onRenameFailed = originalFailed
        }
        let before = workspace.refactoringHistory.undoStack.count
        _ = host.textView.perform(.rename)
        let deadline = Date().addingTimeInterval(step.seconds ?? 10)
        while Date() < deadline, workspace.refactoringHistory.undoStack.count == before {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let transaction = workspace.refactoringHistory.undoStack.last
        return [
            "ok": workspace.refactoringHistory.undoStack.count > before,
            "transactionName": transaction?.name ?? "",
            "transactionFiles": transaction?.changes.map { ($0.original.lastPathComponent as NSString) as String } ?? [],
            "notifications": workspace.notifications.items.suffix(5).map { "\($0.title) \($0.detail ?? "")" },
            "renameFailure": failure ?? "",
            "promptAnswered": promptAnswered,
            "previewSheetBypassed": previewShown,
            "path": "TextView.perform(.rename) → controller → IDEWorkspace.applyRefactoring (prompt answered by the probe)",
        ]
    }

    // MARK: - Helpers

    private static func offset(of step: Step, in textView: TextView) -> Int? {
        let text = textView.text as NSString
        let base: Int
        if let marker = step.after {
            let range = text.range(of: marker)
            guard range.location != NSNotFound else { return nil }
            base = range.location + range.length
        } else if let marker = step.before {
            let range = text.range(of: marker)
            guard range.location != NSNotFound else { return nil }
            base = range.location
        } else {
            base = textView.selectedRange.location
        }
        return max(0, min(text.length, base + (step.delta ?? 0)))
    }

    /// Caret, line and the caret's line text, without reading the whole buffer (`TextView.text` is for tests, not
    /// for a probe that has to stay small next to a large file).
    private static func location(in workspace: IDEWorkspace) -> [String: Any] {
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        let caret = min(textView.selectedRange.location, textView.documentLength)
        let place = textView.textLocation(at: caret)
        let lineStart = caret - (place?.column ?? 0)
        let window = textView.text(in: NSRange(location: max(0, lineStart), length: min(240, max(0, textView.documentLength - lineStart)))) ?? ""
        return [
            "ok": true,
            "file": textView.documentURL?.path ?? "",
            "caret": caret,
            "line": (place?.lineNumber ?? -1) + 1,
            "column": place?.column ?? -1,
            "lineText": String(window.prefix { !$0.isNewline }),
        ]
    }

    private static func firstWorkspace() async -> IDEWorkspace {
        while true {
            if let workspace = IDEWindowRegistry.shared.workspaces.first { return workspace }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func waitUntil(seconds: Double = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Records every stretch in which the main thread did not answer a 5 ms heartbeat for at least 50 ms,
/// with the probe step that was running. A background thread posts a block to the main queue and times
/// the round trip, so it sees the main thread stuck in a run-loop pass (layout, a synchronous wait, a
/// long task on the main actor) and not just a slow frame. It costs one main-queue hop per 5 ms.
final class MainThreadStallMonitor: @unchecked Sendable {
    struct Stall { var label: String; var ms: Double; var atMs: Double }

    private let lock = NSLock()
    private var thread: Thread?
    private var running = false
    private var stalls: [Stall] = []
    private var worst = 0.0
    private var samples = 0
    private var label = ""
    private let origin = DispatchTime.now().uptimeNanoseconds
    /// Reported stalls are at least this long.
    let thresholdMs = 50.0

    private var captureSync = false
    private var cacheMarks: [(String, UInt64)] = []
    private var syncStacks: [(UInt64, [UInt])] = []
    #if arch(arm64)
    private var mainThread: mach_port_t = 0
    private var stackTop: UInt64 = 0
    private var stackBottom: UInt64 = 0
    #endif

    @MainActor func enableSyncCapture() {
        captureSync = true
        #if arch(arm64)
        let thread = pthread_self()
        mainThread = pthread_mach_thread_np(thread)
        stackTop = UInt64(UInt(bitPattern: pthread_get_stackaddr_np(thread)))
        stackBottom = stackTop - UInt64(pthread_get_stacksize_np(thread))
        #endif
    }

    func markCache(_ name: String) {
        lock.withLock { cacheMarks.append((name, DispatchTime.now().uptimeNanoseconds)) }
    }

    // Read frame records through Mach so a moving stack only produces a partial sample.
    // The main thread stays runnable. Symbol lookup happens after the timed operation.
    private func mainStack() -> [UInt] {
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: state) / 4)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return [] }
        var frames = [UInt(state.__pc)]
        var fp = state.__fp
        while frames.count < 96 && fp >= stackBottom && fp <= stackTop - 16 && fp.isMultiple(of: 16) {
            var pair: (UInt64, UInt64) = (0, 0)
            var copied: mach_vm_size_t = 0
            let read = withUnsafeMutablePointer(to: &pair) {
                mach_vm_read_overwrite(mach_task_self_, fp, 16, UInt64(UInt(bitPattern: $0)), &copied)
            }
            guard read == KERN_SUCCESS, copied == 16, pair.1 != 0 else { break }
            // Remove return-address authentication bits on Apple silicon.
            frames.append(UInt(pair.1 & 0x0000ffffffffffff))
            guard pair.0 > fp else { break }
            fp = pair.0
        }
        return frames
        #else
        return []
        #endif
    }

    private func symbol(_ address: UInt) -> String {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0 else {
            return String(address, radix: 16)
        }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        let offset = address - UInt(bitPattern: info.dli_fbase)
        let name = info.dli_sname.map { String(cString: $0) } ?? "?"
        return "\(image)+0x\(String(offset, radix: 16)) \(name)"
    }

    /// Every label change with its time. A stall is named for the label that was active at the middle of the
    /// stalled interval: the main thread can run on through several steps before it yields and the monitors
    /// get to record, so "the label now" names the wrong step.
    private var labelLog: [(at: UInt64, label: String)] = []

    var currentLabel: String {
        get { lock.withLock { label } }
        set {
            lock.withLock {
                label = newValue
                labelLog.append((DispatchTime.now().uptimeNanoseconds, newValue))
            }
        }
    }

    /// Caller holds the lock.
    private func labelAtLocked(_ time: UInt64) -> String {
        labelLog.last(where: { $0.at <= time })?.label ?? ""
    }

    /// A second opinion that does not depend on another thread being scheduled: a run-loop observer on the main
    /// thread times each pass from waking up to going back to sleep, so it sees only time the main thread was busy.
    private var observer: CFRunLoopObserver?
    private var passStart: UInt64 = 0
    private var busyEvents: [Stall] = []
    private var busyWorst = 0.0
    private var passes = 0

    @MainActor func installRunLoopObserver() {
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, Int.max) { [weak self] _, activity in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if activity == .afterWaiting {
                self.passStart = now
            } else if self.passStart != 0 {
                let ms = Double(now - self.passStart) / 1e6
                self.lock.withLock {
                    self.passes += 1
                    self.busyWorst = max(self.busyWorst, ms)
                    if ms >= self.thresholdMs {
                        let middle = self.passStart + UInt64(ms * 1e6 / 2)
                        self.busyEvents.append(Stall(label: self.labelAtLocked(middle), ms: ms, atMs: Double(self.passStart - self.origin) / 1e6))
                    }
                }
                self.passStart = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func start() {
        lock.withLock { running = true }
        let thread = Thread { [weak self] in
            while let self, self.lock.withLock({ self.running }) {
                let sent = DispatchTime.now().uptimeNanoseconds
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                if self.captureSync && self.currentLabel == "synced" {
                    var deadline = DispatchTime.now() + .milliseconds(50)
                    while done.wait(timeout: deadline) == .timedOut {
                        let at = DispatchTime.now().uptimeNanoseconds
                        if self.lock.withLock({ self.syncStacks.count < 512 }) {
                            let frames = self.mainStack()
                            self.lock.withLock { self.syncStacks.append((at, frames)) }
                        }
                        deadline = .now() + .milliseconds(20)
                    }
                } else {
                    done.wait()
                }
                let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6
                self.lock.withLock {
                    self.samples += 1
                    self.worst = max(self.worst, ms)
                    if ms >= self.thresholdMs {
                        let middle = sent + UInt64(ms * 1e6 / 2)
                        self.stalls.append(Stall(label: self.labelAtLocked(middle), ms: ms, atMs: Double(sent - self.origin) / 1e6))
                    }
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        thread.name = "audit-stall-monitor"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    func stop() { lock.withLock { running = false } }

    func summary() -> [String: Any] {
        lock.withLock {
            [
                "syncStacks": syncStacks.map { ["atMs": Double($0.0 - origin) / 1e6, "frames": $0.1.map(symbol)] as [String: Any] },
                "cacheMarks": cacheMarks.map { ["atMs": Double($0.1 - origin) / 1e6, "name": $0.0] as [String: Any] },
                "thresholdMs": thresholdMs,
                "samples": samples,
                "worstMs": worst,
                "over50": stalls.count,
                "over200": stalls.filter { $0.ms >= 200 }.count,
                "events": stalls.suffix(50).map { ["label": $0.label, "ms": $0.ms, "atMs": $0.atMs] as [String: Any] },
                "busyPasses": passes,
                "busyWorstMs": busyWorst,
                "busyOver50": busyEvents.count,
                "busyOver200": busyEvents.filter { $0.ms >= 200 }.count,
                "busyEvents": busyEvents.suffix(50).map { ["label": $0.label, "ms": $0.ms, "atMs": $0.atMs] as [String: Any] },
            ]
        }
    }
}

#endif
