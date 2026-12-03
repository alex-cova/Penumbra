import AppKit
import EditorIntelligence
import Foundation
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
@MainActor
enum IDEAuditProbe {
    struct Script: Decodable {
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
        stalls.start()

        var results: [[String: Any]] = []
        let started = DispatchTime.now().uptimeNanoseconds
        for (index, step) in script.steps.enumerated() {
            let label = step.label ?? "\(index):\(step.op)"
            stalls.currentLabel = label
            let began = DispatchTime.now().uptimeNanoseconds
            var entry: [String: Any]
            do {
                entry = try await perform(step, in: workspace, stalls: stalls)
            } catch {
                entry = ["ok": false, "error": "\(error)"]
            }
            entry["label"] = label
            entry["op"] = step.op
            entry["ms"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            results.append(entry)
        }
        stalls.stop()
        let report: [String: Any] = [
            "pid": Int(getpid()),
            "processName": ProcessInfo.processInfo.processName,
            "totalMs": Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6,
            "stalls": stalls.summary(),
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
            await workspace.openDocument(from: URL(fileURLWithPath: path))
            let host = workspace.host(for: workspace.workbench.activePaneID)
            await waitUntil { host.loadedDocumentID != nil && host.textView.documentLength > 0 }
            return location(in: workspace)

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

    // MARK: - Rename and undo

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

    private static func location(in workspace: IDEWorkspace) -> [String: Any] {
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        let ns = textView.text as NSString
        let caret = min(textView.selectedRange.location, ns.length)
        let prefix = ns.substring(to: caret)
        let line = prefix.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let lineRange = ns.lineRange(for: NSRange(location: caret, length: 0))
        return [
            "ok": true,
            "file": textView.documentURL?.path ?? "",
            "caret": caret,
            "line": line,
            "lineText": ns.substring(with: lineRange).trimmingCharacters(in: .newlines),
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

    var currentLabel: String {
        get { lock.withLock { label } }
        set { lock.withLock { label = newValue } }
    }

    func start() {
        lock.withLock { running = true }
        let thread = Thread { [weak self] in
            while let self, self.lock.withLock({ self.running }) {
                let sent = DispatchTime.now().uptimeNanoseconds
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6
                self.lock.withLock {
                    self.samples += 1
                    self.worst = max(self.worst, ms)
                    if ms >= self.thresholdMs {
                        self.stalls.append(Stall(label: self.label, ms: ms, atMs: Double(sent - self.origin) / 1e6))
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
                "thresholdMs": thresholdMs,
                "samples": samples,
                "worstMs": worst,
                "over50": stalls.count,
                "over200": stalls.filter { $0.ms >= 200 }.count,
                "events": stalls.suffix(50).map { ["label": $0.label, "ms": $0.ms, "atMs": $0.atMs] as [String: Any] },
            ]
        }
    }
}

#endif
