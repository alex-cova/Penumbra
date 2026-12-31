import AgentKit
import AgentKitMLX
import AppKit
import EditorIntelligence
import Foundation
import GitIntelligence
import JavaIntelligence
import Observation
@_spi(Audit) import Penumbra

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
        withObservationTracking(read) { [weak self] in
            Task { @MainActor in
                self?.fires[name, default: 0] += 1
                self?.watch(name, read)
            }
        }
    }

    func installForWorkspace(_ workspace: IDEWorkspace) {
        watch("sidebar.selectedSidebarTab") { _ = workspace.sidebar.selectedSidebarTab }
        watch("sidebar.closedSidebarTabs") { _ = workspace.sidebar.closedSidebarTabs }
        for descriptor in IDESidebarTabs.all {
            watch("sidebar.available.\(descriptor.tab.rawValue)") { _ = descriptor.isAvailable(workspace) }
        }
        watch("sidebar.activeSidebarTab") { _ = workspace.sidebar.activeSidebarTab }
        watch("bottom.bottomPanel.selectedTab") { _ = workspace.bottomPanel.selectedTab }
        watch("bottom.expanded") { _ = workspace.bottomPanel.isExpanded }
        watch("bottom.languageModuleBottomTabs") { _ = workspace.languageModuleBottomTabs().map(\.tab) }
        watch("bottom.showsRunTab") { _ = workspace.bottomTabs.isAvailable(.run) }
        watch("bottom.showsSourceControlTab") { _ = workspace.bottomTabs.isAvailable(.sourceControl) }
        watch("git.workspaceGitStatusProperty") { _ = workspace.gitStatus }
        watch("git.isChromeVisible") { _ = workspace.gitStatus.isChromeVisible }
        watch("git.refreshState") { _ = workspace.gitStatus.refreshState }
        watch("bottom.gradleBusy") { _ = workspace.gradle.isBusy }
        watch("bottom.gradleSyncState") { _ = workspace.gradle.syncState }
        watch("bottom.gradleConsoleLines") { _ = workspace.gradle.console.lines.count }
        watch("bottom.bottomPanel.isVisible") { _ = workspace.bottomPanel.isVisible }
        watch("bottom.bottomPanel.height") { _ = workspace.bottomPanel.height }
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
        /// `windowSize`: the window frame, in points.
        var width: Double?
        var height: Double?
    }

    nonisolated static var scriptPath: String? { ProcessInfo.processInfo.environment["UMBRA_AUDIT_PROBE_SCRIPT"] }

    static func installIfRequested() {
        guard let scriptPath else {
            return
        }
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
            guard let path else {
                return false
            }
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
            "ready": true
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

    /// FSEvents and the indexes report `/private/var` where the probe script says `/var`.
    private static func probePathsMatch(_ reported: String, _ expected: String) -> Bool {
        IDEFSEventStream.canonicalPath(reported) == IDEFSEventStream.canonicalPath(expected)
    }

    private static func javaSourcePath(_ stub: JavaClassStub?) -> String {
        guard let stub, case .source(let url, _) = stub.origin else {
            return ""
        }
        return url.path
    }

    /// The Explorer's disclosure triangle calls ``IDEProjectModel/toggleExpanded(_:)``. `path` is
    /// relative to the project. `expand` opens a folder and waits for `name`. `newFile` calls the
    /// same file-operations object as New File and reports the error instead of presenting the modal.
    private static func explorer(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard let relative = step.path else {
            return ["ok": false, "error": "explorer needs path"]
        }
        let model = workspace.project
        guard let root = model.rootURL else {
            return ["ok": false, "error": "no project"]
        }
        // Walk by the names the tree shows. `node(at:)` compares full paths, and a symlink's id can
        // spell `/var` while the project root spells `/private/var` (or the reverse), so the path
        // lookup misses a row the Explorer is displaying.
        func find() -> IDEFileNode? {
            guard var node = model.rootNode else {
                return nil
            }
            for part in relative.split(separator: "/") {
                guard let child = node.children?.first(where: { $0.name == String(part) }) else {
                    return nil
                }
                node = child
            }
            return node
        }
        if let action = step.action, ["newFile", "rename", "duplicate", "trash", "move"].contains(action) {
            guard let operations = workspace.fileOperations else {
                return ["ok": false, "error": "no file operations"]
            }
            let url = find()?.url ?? root.appendingPathComponent(relative)
            do {
                let created: String
                switch action {
                case "newFile":
                    created = try operations.createFile(in: url, name: step.text ?? "untitled").lastPathComponent
                case "rename":
                    created = try operations.rename(url, to: step.text ?? "renamed").lastPathComponent
                case "duplicate":
                    created = try operations.duplicate(url).lastPathComponent
                case "trash":
                    try operations.trash(url)
                    created = url.lastPathComponent
                case "move":
                    guard let destination = step.text else {
                        return ["ok": false, "error": "move needs text"]
                    }
                    let target = destination.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
                    created = try operations.move(url, to: target).lastPathComponent
                default:
                    return ["ok": false, "error": "unknown explorer action"]
                }
                return ["ok": true, "created": created, "error": ""]
            } catch {
                return ["ok": true, "created": "", "error": error.localizedDescription]
            }
        }
        if step.action == "exclude" {
            // Mark as Excluded calls `setExcluded`. The tree draws that mark through
            // `IDEExplorerPresentation`, and Go to File drops the folder when its index rebuilds.
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            var folder: IDEFileNode?
            while folder == nil, Date() < deadline {
                folder = find()
                if folder == nil { try? await Task.sleep(for: .milliseconds(20)) }
            }
            guard let folder else {
                return ["ok": false, "error": "folder not in the tree"]
            }
            workspace.setExcluded(true, folder: folder.url)
            let hiddenFile = step.name
            let keptFile = step.text
            var visible: [String] = []
            var marked = false
            var hiddenPaths: [String] = []
            var keptPaths: [String] = []
            while Date() < deadline {
                let children = IDEExplorerPresentation.marking(
                    model.rootNode?.children ?? [], userExcluded: model.userExcludedPaths)
                marked = children.first { $0.id == folder.id }?.isExcluded == true
                visible = IDEExplorerPresentation.ordered(children, options: .init(showExcluded: false)).map(\.name)
                if let hiddenFile {
                    hiddenPaths = workspace.paletteFileIndex.search(hiddenFile, limit: 8).hits.map {
                        workspace.paletteFileIndex.entries[Int($0.index)].relativePath
                    }
                }
                if let keptFile {
                    keptPaths = workspace.paletteFileIndex.search(keptFile, limit: 8).hits.map {
                        workspace.paletteFileIndex.entries[Int($0.index)].relativePath
                    }
                }
                let paletteDropped = hiddenFile == nil || hiddenPaths.allSatisfy { !$0.hasPrefix(folder.name + "/") }
                let paletteKept = keptFile == nil || keptPaths.contains { $0.hasPrefix("kept/") || $0 == keptFile }
                if marked, !visible.contains(folder.name), paletteDropped, paletteKept { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            let paletteDropped = hiddenFile == nil || hiddenPaths.allSatisfy { !$0.hasPrefix(folder.name + "/") }
            let paletteKept = keptFile == nil || keptPaths.contains { $0.hasPrefix("kept/") || $0 == keptFile }
            return ["ok": marked && !visible.contains(folder.name) && paletteDropped && paletteKept,
                    "marked": marked, "visible": visible, "hidden": hiddenPaths, "kept": keptPaths]
        }
        let deadline = Date().addingTimeInterval(step.seconds ?? 5)
        var didToggle = false
        var children: [String] = []
        var linked = false
        var isDirectory = false
        var found = false
        var resolved = root.appendingPathComponent(relative).path
        while Date() < deadline {
            if let node = find() {
                found = true
                resolved = node.id
                linked = node.isLinked
                isDirectory = node.isDirectory
                children = (node.children ?? []).map(\.name)
                if !didToggle, step.action == "expand" || step.action == "collapse" {
                    let expanded = model.isExpanded(node)
                    if (step.action == "expand" && !expanded) || (step.action == "collapse" && expanded) {
                        model.toggleExpanded(node)
                    }
                    didToggle = true
                }
                if step.name == nil || children.contains(step.name!) { break }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let wanted = step.name
        let present = wanted.map { children.contains($0) } ?? true
        return ["ok": found && present, "children": children,
                "isLinked": linked, "isDirectory": isDirectory, "path": resolved,
                "rootChildren": (model.rootNode?.children ?? []).map(\.name)]
    }

    private static func perform(_ step: Step, in workspace: IDEWorkspace, stalls: MainThreadStallMonitor) async throws -> [String: Any] {
        if let result = try await performGallery(step, in: workspace) { return result }
        switch step.op {
        case "wait":
            try? await Task.sleep(for: .seconds(step.seconds ?? 1))
            return ["ok": true]

        case "openFolder":
            guard let path = step.path else { throw ProbeError("openFolder needs path") }
            let url = URL(fileURLWithPath: path)
            if step.action == "replace" {
                // The same path the window uses when another folder replaces this one: unsaved
                // editors are confirmed, then every tab from the previous project closes.
                workspace.replaceProject(with: url)
            } else {
                if step.action == "disableAutosave" { workspace.preferences.saveWhenIdle = false }
                workspace.openProjectFolder(url)
            }
            return ["ok": true, "title": workspace.window?.title ?? "",
                    "root": workspace.project.rootURL?.path ?? ""]

        case "waitIndexed":
            // Ready means a class of the project (`name`, qualified) resolves in the index. `path`, when
            // set, also requires the stub's source file to be that path, so a rename is visible.
            // `canProveAbsence` also needs a complete classpath, which only a trusted Gradle sync gives,
            // so it is reported beside the result and never waited on.
            guard let name = step.name else { throw ProbeError("waitIndexed needs name (a qualified class)") }
            let index = workspace.javaSupport.javaIndex
            let deadline = Date().addingTimeInterval(step.seconds ?? 60)
            let absent = step.action == "absent"
            let wantPath = step.path
            var ready = false
            var resolved = false
            var sourceFile = ""
            while Date() < deadline {
                let stub = await index.classStub(qualifiedName: name)
                resolved = stub != nil
                sourceFile = javaSourcePath(stub)
                if absent {
                    if !resolved { ready = true; break }
                } else if let wantPath {
                    if resolved, probePathsMatch(sourceFile, wantPath) { ready = true; break }
                } else if resolved {
                    ready = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return ["ok": ready, "classResolved": resolved, "sourceFile": sourceFile,
                    "hasPlatformClasses": await index.hasPlatformClasses,
                    "canProveAbsence": await index.canProveAbsence]

        case "waitSymbol":
            guard let name = step.name, let language = step.action else {
                throw ProbeError("waitSymbol needs name and action (swift or typescript)")
            }
            let deadline = Date().addingTimeInterval(step.seconds ?? 20)
            let absent = step.text == "absent"
            let wantPath = step.path
            var found = false
            var files: [String] = []
            while Date() < deadline {
                let symbols: [(name: String, path: String)]
                switch language {
                case "swift":
                    symbols = await workspace.swiftSupport.index.symbols(matching: name, limit: 8).map { ($0.name, $0.url.path) }
                case "typescript":
                    symbols = await workspace.typescriptSupport.index.symbols(matching: name, limit: 8).map { ($0.name, $0.url.path) }
                default:
                    throw ProbeError("waitSymbol action must be swift or typescript")
                }
                let hits = symbols.filter { $0.name == name || $0.name.hasPrefix(name) }
                files = hits.map(\.path)
                found = !hits.isEmpty
                if absent {
                    if !found { break }
                } else if let wantPath {
                    if hits.contains(where: { probePathsMatch($0.path, wantPath) }) { break }
                } else if found {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let matched = absent ? !found : (wantPath.map { expected in files.contains { probePathsMatch($0, expected) } } ?? found)
            return ["ok": matched, "found": found, "files": files, "language": language, "name": name]

        case "createProject":
            return await createProject(step)

        case "xcode":
            return await xcodeStep(step, in: workspace)

        case "git":
            return await gitStep(step, in: workspace)

        case "diff":
            return await diffStep(step, in: workspace)

        case "access":
            return accessStep(in: workspace)

        case "writeFile":
            guard let path = step.path, let text = step.text else { throw ProbeError("writeFile needs path and text") }
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return ["ok": true, "path": path]

        case "moveFile":
            guard let paths = step.paths, paths.count == 2 else { throw ProbeError("moveFile needs paths [from, to]") }
            try FileManager.default.moveItem(at: URL(fileURLWithPath: paths[0]), to: URL(fileURLWithPath: paths[1]))
            return ["ok": true, "from": paths[0], "to": paths[1]]

        case "explorer":
            return await explorer(step, in: workspace)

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
            let length = min(max(0, step.count ?? 0), host.textView.documentLength - offset)
            host.textView.selectedRange = NSRange(location: offset, length: length)
            return location(in: workspace)

        case "type":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            if step.after != nil || step.before != nil {
                guard let offset = offset(of: step, in: host.textView) else { throw ProbeError("text not found") }
                host.textView.selectedRange = NSRange(location: offset, length: 0)
            }
            let text = step.text ?? ""
            if step.action == "singleInsertion" {
                host.textView.insertText(text)
            } else {
                for character in text { host.textView.insertText(String(character)) }
            }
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

        case "keybinding":
            return keybinding(step, in: workspace)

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

        case "usages":
            let needed = step.count ?? 1
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            while Date() < deadline {
                if !workspace.usages.isSearching, workspace.usages.count >= needed { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let rows: [[String: Any]] = workspace.usages.files.flatMap { file in
                file.usages.map { location in
                    [
                        "file": file.url.lastPathComponent,
                        "line": (location.usage?.line ?? 0) + 1,
                        "kind": location.usage?.kindLabel ?? "",
                        "text": location.usage?.lineText ?? ""
                    ]
                }
            }
            let ready = !workspace.usages.isSearching && workspace.usages.count >= needed
            return ["ok": ready, "count": workspace.usages.count, "searching": workspace.usages.isSearching, "rows": rows]

        case "rename":
            return await rename(step, in: workspace)

        case "refactor":
            return await refactor(step, in: workspace)

        case "quickFix":
            return await quickFix(step, in: workspace)

        case "swiftBuild":
            return await swiftBuild(step, in: workspace)

        case "swiftpm":
            return await swiftpm(step, in: workspace)

        case "swiftStream":
            return await swiftStream(step, in: workspace)

        case "swiftCancel":
            return await swiftCancel(step, in: workspace)

        case "diagram":
            return await diagram(step, in: workspace)

        case "swiftLaunch":
            return await swiftLaunch(step, in: workspace)

        case "swiftToolchain":
            return await swiftToolchain(step, in: workspace)

        case "terminal":
            return await terminal(step, in: workspace)

        case "runConfig":
            return await runConfig(step, in: workspace)

        case "gradleModuleRun":
            return await gradleModuleRun(step, in: workspace)

        case "gradleProject":
            return await gradleProject(step, in: workspace)

        case "gradleDiagram":
            return await gradleDiagram(step, in: workspace)

        case "mavenReactor":
            return await mavenReactor(step, in: workspace)

        case "mavenToolchain":
            return await mavenToolchain(step, in: workspace)

        case "editAndWait":
            return await editAndWait(step, in: workspace)

        case "undoRefactoring":
            let undone = await workspace.refactorings.undoRefactoring()
            try? await Task.sleep(for: .milliseconds(300))
            return ["ok": undone, "path": "IDEWorkspace.undoRefactoring (the Edit menu item's action)"]

        case "editorUndo":
            workspace.undoActiveEditor()
            return location(in: workspace)

        case "editorRedo":
            workspace.redoActiveEditor()
            return location(in: workspace)

        case "cancelChain":
            return await cancelChain(step, in: workspace)

        case "findInFiles":
            workspace.showFindInFiles()
            workspace.findInFiles.query = step.text ?? ""
            let version = workspace.findInFiles.resultsVersion
            workspace.runFindInFiles()
            await waitUntil(seconds: step.seconds ?? 10) { workspace.findInFiles.resultsVersion != version }
            return [
                "ok": workspace.findInFiles.resultsVersion != version,
                "files": workspace.findInFiles.hits.map { $0.url.lastPathComponent },
                "status": workspace.findInFiles.status
            ]

        case "paletteRows":
            // Opens the palette, types the query, waits for rows, and reads them without confirming
            // one. Read-only: the palette is dismissed afterwards.
            switch step.action {
            case "searchEverywhere":
                workspace.palette.current?.presentSearchEverywhere()
            case "findAction":
                workspace.palette.showCommandPalette()
            case "goToFile":
                workspace.palette.showQuickOpen()
            case "recentFiles":
                workspace.palette.current?.presentRecentFiles()
            case "goToClass":
                workspace.palette.current?.presentClasses()
            case "goToSymbol":
                workspace.palette.showGoToSymbol()
            default:
                throw ProbeError("paletteRows needs a supported action")
            }
            guard let palette = workspace.palette.current, let window = workspace.window, let query = step.text else {
                throw ProbeError("paletteRows needs a window and query")
            }
            await waitUntil(seconds: 2) { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
                return ["ok": false, "error": "The palette query field did not get focus"]
            }
            let started = DispatchTime.now().uptimeNanoseconds
            // An empty query (Recent Files) is already in the field: typing nothing would reset the
            // initial "select the previous file" state a keyboard user gets on ⌘E.
            if !query.isEmpty {
                editor.selectAll(nil)
                editor.insertText(query, replacementRange: editor.selectedRange())
            }
            await waitUntil(seconds: 1) { palette.paletteModel.query == query }
            await waitUntil(seconds: step.seconds ?? 5) { !palette.auditRows.isEmpty }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            let rows = palette.auditRows.map { row -> [String: Any] in
                var entry: [String: Any] = [
                    "section": row.section, "title": row.title, "score": row.score, "selected": row.isSelected
                ]
                if let subtitle = row.subtitle { entry["subtitle"] = subtitle }
                if let location = row.location { entry["location"] = location }
                if let fileURL = row.fileURL { entry["file"] = fileURL.lastPathComponent }
                return entry
            }
            let selected = palette.auditRows.firstIndex(where: \.isSelected)
            palette.dismiss()
            return ["ok": !rows.isEmpty, "query": query, "rows": rows, "selected": selected ?? -1, "milliseconds": elapsed]

        case "palette":
            let terminalWasVisible = workspace.bottomPanel.isVisible
            switch step.action {
            case "findAction":
                workspace.palette.showCommandPalette()
            case "goToFile":
                workspace.palette.showQuickOpen()
            case "searchEverywhere":
                workspace.palette.current?.presentSearchEverywhere()
            case "recentFiles":
                workspace.palette.current?.presentRecentFiles()
            case "goToClass":
                workspace.palette.current?.presentClasses()
            case "goToSymbol":
                workspace.palette.showGoToSymbol()
            default:
                throw ProbeError("palette needs a supported action")
            }
            guard let palette = workspace.palette.current, let window = workspace.window, let query = step.text else {
                throw ProbeError("palette needs a window and query")
            }
            await waitUntil(seconds: 2) { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
                return ["ok": false, "error": "The palette query field did not get focus"]
            }
            editor.selectAll(nil)
            editor.insertText(query, replacementRange: editor.selectedRange())
            let entered = palette.paletteModel.query
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(seconds: step.seconds ?? 10) {
                guard !palette.isPresented else {
                    return false
                }
                if let path = step.path {
                    guard workspace.workbench.activePane.selectedDocument?.url?.resolvingSymlinksInPath().path
                        == URL(fileURLWithPath: path).resolvingSymlinksInPath().path else { return false }
                    if let line = step.count {
                        return location(in: workspace)["line"] as? Int == line
                    }
                    return true
                }
                return workspace.bottomPanel.isVisible != terminalWasVisible
            }
            let opened = workspace.workbench.activePane.selectedDocument?.url?.lastPathComponent ?? ""
            return ["ok": entered == query && !palette.isPresented, "query": entered, "file": opened,
                    "line": location(in: workspace)["line"] as? Int ?? 0,
                    "terminalToggled": workspace.bottomPanel.isVisible != terminalWasVisible]

        case "closeTab":
            workspace.closeActiveTab()
            return ["ok": true]

        case "replaceInFiles":
            workspace.showReplaceInFiles()
            workspace.findInFiles.query = step.text ?? ""
            workspace.findInFiles.replacement = step.name ?? ""
            workspace.replaceInFiles()
            await waitUntil(seconds: step.seconds ?? 10) { workspace.refactorings.preview != nil }
            guard let preview = workspace.refactorings.preview else {
                return ["ok": false, "status": workspace.findInFiles.status]
            }
            let files = preview.plan.entries.map { $0.url.lastPathComponent }
            let applied = await preview.apply()
            if applied { workspace.refactorings.dismissPreview() }
            return ["ok": applied, "files": files, "status": workspace.findInFiles.status,
                    "error": preview.errorSummary ?? ""]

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
                    "disk": disk ?? ""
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
                guard document.contentKind == .text else {
                    return nil
                }
                let path = document.url?.standardizedFileURL.path
                let text = workspace.sourceText(for: document)
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { $0.contains("apply") || $0.contains("transform") }.map(String.init)
                let inPane = workspace.workbench.panes.contains { $0.documents.contains { $0 === document } }
                return ["path": path ?? "(untitled)", "dirty": document.isDirty, "inPane": inPane, "textLength": text.utf16.count,
                        "matchingLines": lines]
            }
            return ["ok": true, "documents": docs]

        case "findPanel":
            let view = workspace.host(for: workspace.workbench.activePaneID).textView
            func descendants(of view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { descendants(of: $0) }
            }
            switch step.action {
            case "show":
                view.showFindPanel(mode: .replace)
            case "Find", "Replace with…":
                guard let field = descendants(of: view).compactMap({ $0 as? NSTextField })
                    .first(where: { ($0.placeholderString ?? $0.placeholderAttributedString?.string) == step.action }),
                    let window = view.window,
                    let text = step.text else { throw ProbeError("Find panel field unavailable") }
                window.makeFirstResponder(field)
                await waitUntil(seconds: 2) { field.currentEditor() != nil }
                guard let editor = field.currentEditor() as? NSTextView else {
                    throw ProbeError("Find panel field did not get focus")
                }
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
            case "Next Match", "Use Regular Expression", "Replace All":
                guard let button = descendants(of: view).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityLabel() == step.action || $0.title == step.action }),
                    button.isEnabled else { throw ProbeError("Find panel button unavailable") }
                button.performClick(nil)
            default:
                throw ProbeError("Unknown find panel action")
            }
            return ["ok": true]

        case "splitEditor":
            if step.action == "close" {
                workspace.tabs.closeActivePane()
            } else if step.action == "right" {
                workspace.tabs.splitRight()
            }
            let buffers = workspace.workbench.panes.map { workspace.host(for: $0.id).textView.text }
            return ["ok": true, "buffers": buffers]

        case "highlightPreference":
            workspace.preferences.semanticHighlighting = step.action == "on"
            workspace.semanticHighlightingPreferenceChanged()
            return ["ok": true]

        case "bracketInsertionOff":
            workspace.preferences.insertPairedBrackets = false
            workspace.preferences.applySmartKeys(to: workspace.host(for: workspace.workbench.activePaneID).textView)
            return ["ok": true]

        case "bracketEmphasis":
            let view = workspace.host(for: workspace.workbench.activePaneID).textView
            let ranges = view.emphasisManager.getEmphases(for: EmphasisGroup.brackets).map(\.range)
            return ["ok": true, "offsets": ranges.map(\.location).sorted()]

        case "highlightColors":
            let view = workspace.host(for: workspace.workbench.activePaneID).textView
            view.layoutIfNeeded()
            let source = view.text as NSString
            let markers = (step.text ?? "").components(separatedBy: "|")
            var colors: [String: [Double]] = [:]
            for marker in markers {
                let range = source.range(of: marker)
                guard range.location != NSNotFound,
                      let color = view.displayedForegroundColor(at: range.location)?.usingColorSpace(.sRGB) else { continue }
                colors[marker] = [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
            }
            return ["ok": colors.count == markers.count, "colors": colors]

        case "appearance":
            let preferences = workspace.preferences
            switch step.action {
            case "font":
                if let name = step.name, !name.isEmpty { preferences.fontName = name }
                if let size = step.seconds { preferences.fontSize = size }
                workspace.applyPreferencesToAllHosts()
            case "theme":
                if let name = step.name, !name.isEmpty { preferences.themeID = name }
                workspace.applyPreferencesToAllHosts()
            case "lineHeight":
                if let value = step.seconds { preferences.lineHeightMultiplier = value }
                workspace.applyPreferencesToAllHosts()
            case "zoomIn":
                workspace.zoomIn()
            case "reset":
                preferences.fontName = IDEEditorFonts.defaultFamilyName
                preferences.fontSize = 13
                preferences.themeID = ThemeCatalog.defaultDarkID
                preferences.lineHeightMultiplier = TextView.defaultLineHeightMultiplier
                workspace.resetZoom()
            default:
                break
            }
            let view = workspace.host(for: workspace.workbench.activePaneID).textView
            view.layoutIfNeeded()
            let source = view.text as NSString
            let range = source.range(of: step.text ?? "class")
            var color: [Double] = []
            var font = ""
            var fontSize = 0.0
            var lineHeight = 0.0
            if range.location != NSNotFound {
                if let value = view.displayedForegroundColor(at: range.location)?.usingColorSpace(.sRGB) {
                    color = [value.redComponent, value.greenComponent, value.blueComponent].map(Double.init)
                }
                if let value = view.displayedFont(at: range.location) {
                    font = value.familyName ?? value.fontName
                    fontSize = Double(value.pointSize)
                }
                lineHeight = Double(view.displayedLineHeight(at: range.location))
            }
            return ["ok": !color.isEmpty && fontSize > 0 && lineHeight > 0,
                    "themeID": preferences.themeID, "preferenceFont": preferences.fontName,
                    "preferenceSize": preferences.fontSize, "zoom": preferences.zoomPercent,
                    "lineHeightMultiplier": preferences.lineHeightMultiplier,
                    "color": color, "font": font, "fontSize": fontSize, "lineHeight": lineHeight]

        case "foldPosition":
            let view = workspace.host(for: workspace.workbench.activePaneID).textView
            let marker = (view.text as NSString).range(of: step.text ?? "")
            guard marker.location != NSNotFound else { throw ProbeError("Fold marker not found") }
            return ["ok": true, "y": view.caretRect(at: marker.location).minY, "text": view.text]

        case "bufferText":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            return ["ok": true, "text": host.textView.text, "path": host.textView.documentURL?.path ?? "",
                    "ranges": host.textView.selectedRanges.map { ["location": $0.location, "length": $0.length] }]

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

        case "inlineCompletion":
            return await inlineCompletion(step, in: workspace)

        case "agentSend":
            return await agentSend(step, in: workspace)

        case "gutterClick":
            return await gutterClick(step, in: workspace)

        case "runnables":
            return await runnables(step, in: workspace)

        case "testResults":
            return await testResults(step, in: workspace)

        case "openFailure":
            return await openFailure(step, in: workspace)

        case "openGradleFailure":
            return await openGradleFailure(step, in: workspace)

        case "languageServers":
            // The status bar's language-server phases (`IDELanguageServerHost.statuses`).
            let deadline = Date().addingTimeInterval(step.seconds ?? 0.2)
            func ready() -> Bool { workspace.languageServerHost.statuses.contains { $0.phase == .ready } }
            while Date() < deadline, !ready() { try? await Task.sleep(for: .milliseconds(50)) }
            let statuses = workspace.languageServerHost.statuses.map { status in
                let phase: String
                switch status.phase {
                case .stopped:
                    phase = "stopped"
                case .untrusted:
                    phase = "untrusted"
                case .missing:
                    phase = "missing"
                case .unprepared:
                    phase = "unprepared"
                case .starting:
                    phase = "starting"
                case .ready:
                    phase = "ready"
                case .restarting:
                    phase = "restarting"
                case .failed:
                    phase = "failed"
                }
                return "\(status.id):\(phase)"
            }
            let features = workspace.languageServerConnections.map { id, box in
                "\(id):" + (box.supportedFeatures ?? []).map { "\($0)" }.sorted().joined(separator: ",")
            }.sorted()
            return ["ok": ready(), "statuses": statuses, "summary": workspace.languageServerHost.summary ?? "",
                    "features": features]

        case "problems":
            // What the Problems panel lists (`IDEProblemsStore.files`, all sources), waiting for at least `count` rows.
            let deadline = Date().addingTimeInterval(step.seconds ?? 10)
            let errorsOnly = step.name == "error"
            func rows() -> [[String: Any]] {
                workspace.problems.files.flatMap { file in
                    file.rows.filter { !errorsOnly || $0.diagnostic.severity == .error }.map { row in
                        ["file": row.url.lastPathComponent, "path": row.url.path,
                         "line": row.diagnostic.range.start.line + 1, "column": row.diagnostic.range.start.column,
                         "severity": "\(row.diagnostic.severity)", "source": row.diagnostic.source,
                         "message": row.diagnostic.message] as [String: Any]
                    }
                }
            }
            if step.action == "empty" {
                while Date() < deadline, !rows().isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            } else {
                while Date() < deadline, rows().count < (step.count ?? 1) { try? await Task.sleep(for: .milliseconds(50)) }
            }
            let listed = rows()
            let editor = workspace.host(for: workspace.workbench.activePaneID).textView.diagnostics.map {
                "\($0.source ?? "-"): \($0.message)"
            }
            return ["ok": step.action == "empty" ? listed.isEmpty : true, "rows": listed, "editor": editor]

        case "clickProblem":
            // The Problems panel's row click: `IDEWorkspace.openProblem(_:)` with the row at `count`, in the order listed.
            let all = workspace.problems.files.flatMap(\.rows)
            let wanted = all.filter {
                (step.path == nil || $0.url.lastPathComponent == step.path)
                    && (step.name == nil || $0.diagnostic.message.hasPrefix(step.name ?? ""))
            }
            guard let row = wanted.dropFirst(step.count ?? 0).first else {
                return ["ok": false, "error": "no such problem row", "rows": all.count]
            }
            // A row whose file does not exist makes the app show a modal error alert, which blocks everything:
            // report it as the finding it is rather than clicking.
            guard FileManager.default.fileExists(atPath: row.url.path) else {
                return ["ok": false, "error": "the row's file does not exist", "rowPath": row.url.path,
                        "rowMessage": row.diagnostic.message, "rowLine": row.diagnostic.range.start.line + 1,
                        "rowSource": row.diagnostic.source]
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
            state["gradleConsoleFull"] = String(workspace.gradle.console.lines.map(\.text).joined(separator: "\n").suffix(3_000))
            state["ok"] = true
            return state

        case "waitDebugStop":
            // Until the session is stopped (`want` = "stopped") or ended (`want` = "ended"), then what it shows.
            let wantStop = step.name != "ended"
            let began = DispatchTime.now().uptimeNanoseconds
            let deadline = Date().addingTimeInterval(step.seconds ?? 30)
            func reached() -> Bool {
                let dap = workspace.debugger.dap
                let java = workspace.debugger.java
                if wantStop {
                    if dap.isStopped || java.isStopped {
                        return true
                    }
                    if case .failed = dap.state {
                        return true
                    }
                    if case .failed = java.state {
                        return true
                    }
                    if case .terminated = dap.state {
                        return true
                    }
                    if case .terminated = java.state {
                        return true
                    }
                    return false
                }
                if dap.presentsDebugger {
                    if case .terminated = dap.state {
                        return true
                    }
                    if case .failed = dap.state {
                        return true
                    }
                    return !dap.isActive
                }
                if case .terminated = java.state {
                    return true
                }
                return !java.isActive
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
            // The Debug panel's toolbar buttons call these on the session the tool window is showing.
            let began = DispatchTime.now().uptimeNanoseconds
            let deadline = Date().addingTimeInterval(step.seconds ?? 15)
            if workspace.debugger.dap.presentsDebugger {
                let session = workspace.debugger.dap
                let line = session.frames.first?.line
                switch step.action {
                case "stepOver":
                    session.stepOver()
                case "stepInto":
                    session.stepInto()
                case "stepOut":
                    session.stepOut()
                case "resume":
                    session.resume()
                default:
                    return ["ok": false, "error": "unknown step action"]
                }
                while Date() < deadline, session.isStopped, session.frames.first?.line == line { try? await Task.sleep(for: .milliseconds(5)) }
                while Date() < deadline, !session.isStopped, session.isActive { try? await Task.sleep(for: .milliseconds(5)) }
            } else {
                let session = workspace.debugger.java
                let line = session.stackFrames.first?.line
                switch step.action {
                case "stepOver":
                    session.stepOver()
                case "stepInto":
                    session.stepInto()
                case "stepOut":
                    session.stepOut()
                case "resume":
                    session.resume()
                default:
                    return ["ok": false, "error": "unknown step action"]
                }
                // Leave the stop, then wait for the next one.
                while Date() < deadline, session.isStopped, session.stackFrames.first?.line == line { try? await Task.sleep(for: .milliseconds(5)) }
                while Date() < deadline, !session.isStopped, session.isActive { try? await Task.sleep(for: .milliseconds(5)) }
            }
            var state = debugState(in: workspace)
            state["stepMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            try? await Task.sleep(for: .milliseconds(400))
            state.merge(debugState(in: workspace)) { _, new in new }
            state["ok"] = true
            return state

        case "debugEvaluate":
            let began = DispatchTime.now().uptimeNanoseconds
            let result = await workspace.debugger.java.evaluate(step.text ?? "", record: false)
            var state: [String: Any] = ["ok": true, "expression": step.text ?? ""]
            switch result {
            case .value(let value):
                state["value"] = value.value
                state["type"] = value.type
            case .failure(let message):
                state["failure"] = message
            }
            state["evaluateMs"] = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            return state

        case "debugWatch":
            let expression = step.text ?? ""
            switch step.action ?? "add" {
            case "add":
                workspace.debugger.addWatch(expression)
                if workspace.debugger.java.isStopped {
                    await waitUntil(seconds: step.seconds ?? 3) {
                        workspace.debugger.java.watchResults[expression] != nil
                    }
                }
            case "remove":
                workspace.debugger.removeWatch(expression)
                await waitUntil(seconds: step.seconds ?? 2) {
                    !workspace.debugger.watches.contains(expression)
                }
            default:
                return ["ok": false, "error": "debugWatch needs add or remove"]
            }
            var state = debugState(in: workspace)
            state["ok"] = workspace.debugger.watches.contains(expression) == ((step.action ?? "add") == "add")
            state["action"] = step.action ?? "add"
            state["expression"] = expression
            return state

        case "debugSetValue":
            let target = step.text ?? ""
            let value = step.name ?? ""
            let outcome = await workspace.debugger.java.setValue(target: target, value: value)
            var state: [String: Any] = ["target": target, "assigned": value]
            switch outcome {
            case .value(let assigned): state["ok"] = true; state["value"] = assigned.value
            case .failure(let message): state["ok"] = false; state["failure"] = message
            }
            let evaluation = await workspace.debugger.java.evaluate(target, record: false)
            switch evaluation {
            case .value(let evaluated): state["evaluated"] = evaluated.value
            case .failure(let message): state["evaluateFailure"] = message
            }
            try? await Task.sleep(for: .milliseconds(250))
            state.merge(debugState(in: workspace)) { _, new in new }
            return state

        case "debugActiveFile":
            // The toolbar Debug button (`IDEWorkspace.debugActiveFile`).
            let canDebug = workspace.run.runFileCanDebug
            workspace.run.debugActiveFile()
            try? await Task.sleep(for: .milliseconds(200))
            var launched = debugState(in: workspace)
            launched["ok"] = canDebug
            launched["canDebug"] = canDebug
            launched["debugHelp"] = workspace.run.debugHelp
            return launched

        case "stopDebug":
            workspace.debugger.stop()
            try? await Task.sleep(for: .milliseconds(800))
            var state = debugState(in: workspace)
            state["ok"] = true
            return state

        case "dismissSheet":
            // Answers the alert sheet with its second button (Cancel / Don't Trust), as a person would.
            guard let window = workspace.window, let sheet = window.attachedSheet else {
                return ["ok": false, "error": "no sheet"]
            }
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
                    "console": String(workspace.gradle.console.lines.map(\.text).joined(separator: "\n").suffix(6_000))]

        case "stallMark":
            return ["ok": true, "stalls": stalls.summary()]

        default:
            throw ProbeError("unknown op \(step.op)")
        }
    }

    // MARK: - Completion

    /// Turns on full-line completion for the installed model named by `name`, types `text` at the caret
    /// marker, and waits until the editor is showing ghost text.
    private static func inlineCompletion(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let root = IDEInlineCompletionService.modelsRootPath()
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let models = IDEInlineCompletionService.installedModels().map(\.id)
        if models.isEmpty {
            return [
                "ok": false, "ghost": "", "status": "Not loaded", "models": models,
                "root": root, "entries": entries, "path": "TextView.inlineCompletion"
            ]
        }
        workspace.preferences.inlineCompletionEnabled = true
        if let id = step.name, !id.isEmpty {
            workspace.preferences.inlineCompletionModelID = id
        }
        workspace.applyPreferencesToOwnHosts()
        let host = workspace.host(for: workspace.workbench.activePaneID)
        if let offset = offset(of: step, in: host.textView) {
            host.textView.selectedRange = NSRange(location: offset, length: 0)
        }
        host.intelligenceController?.dismissCompletion()
        if let text = step.text {
            for character in text { host.textView.insertText(String(character)) }
        }
        let deadline = Date().addingTimeInterval(step.seconds ?? 90)
        var ghost = ""
        while Date() < deadline {
            if let presentation = host.textView.inlineCompletion, !presentation.firstLine.trimmingCharacters(in: .whitespaces).isEmpty {
                ghost = presentation.text
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let status = await IDEInlineCompletionService.shared.statusText()
        let chosen = IDEInlineCompletionService.installedModels().first { $0.id == (step.name ?? "") }
        let fim = chosen.map { MLXModelInspector.inspect(directory: $0.directory).fimFormat != nil } ?? false
        let line = location(in: workspace)["lineText"] as? String ?? ""
        return [
            "ok": !ghost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "ghost": ghost,
            "fim": fim,
            "line": line,
            "status": status,
            "models": models,
            "root": root,
            "entries": entries,
            "path": "TextView.inlineCompletion"
        ]
    }

    /// Opens the agent panel, points it at the installed local model named by `name`, and calls
    /// `IDEAgentConversation.send` with `text`. Waits until the run finishes or an approval card is
    /// waiting. `action` `approve` then calls `decide` for a command that is exactly
    /// `printf probe-approved`, and waits for that command to finish.
    private static func agentSend(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let settings = workspace.agent.settings
        settings.provider = .mlx
        let modelID = step.name ?? ""
        if !modelID.isEmpty { settings.setModel(modelID, for: .mlx) }
        IDELocalModelsStore.shared.prepareIfNeeded()
        let models = IDELocalModelsStore.shared.installed.map(\.id)
        workspace.agent.showPanel()
        if step.action == "new" || step.action == "stop" { _ = workspace.agent.addConversation() }
        let chat = workspace.agent.selected
        if step.action == "approve" || step.action == "stop" { chat.setMode(.acceptEdits) }
        let context = workspace.agentBridge.agentEditorContext()
        let prompt = step.text ?? ""
        chat.draft = prompt
        let couldSend = chat.canSend
        chat.send()
        let deadline = Date().addingTimeInterval(step.seconds ?? 90)
        while Date() < deadline {
            if chat.entries.contains(where: \.isWaitingForUser) { break }
            if !chat.isRunning, chat.entries.contains(where: { entry in
                if case .assistant = entry.kind {
                    return !entry.isStreaming
                }
                if case .error = entry.kind {
                    return true
                }
                return false
            }) { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        var approvalCommand = ""
        var approvalOutcome = ""
        if step.action == "approve" || step.action == "stop",
           let request = chat.entries.first(where: { $0.approval != nil })?.approval {
            approvalCommand = request.command
            let expected = request.command.trimmingCharacters(in: .whitespacesAndNewlines) == "printf probe-approved"
            if step.action == "stop", expected {
                chat.stop()
            } else if step.action == "approve", expected {
                chat.decide(callID: request.callID, .approve)
            } else {
                chat.decide(callID: request.callID, .deny(note: "unexpected command"))
            }
            let finish = Date().addingTimeInterval(step.seconds ?? 90)
            while Date() < finish {
                if !chat.isRunning, !chat.entries.contains(where: \.isWaitingForUser) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            approvalOutcome = chat.entries.first { $0.callID == request.callID || $0.approval?.callID == request.callID }?.approvalOutcome
                ?? chat.entries.first { $0.approvalOutcome != nil }?.approvalOutcome ?? ""
        }
        let rows: [[String: Any]] = chat.entries.map { entry in
            let kind: String
            switch entry.kind {
            case .user:
                kind = "user"
            case .assistant:
                kind = "assistant"
            case .toolCall(let name):
                kind = "tool:\(name)"
            case .notice:
                kind = "notice"
            case .error:
                kind = "error"
            case .changes:
                kind = "changes"
            case .subagent:
                kind = "subagent"
            }
            let output = entry.output?.text ?? entry.liveOutput
            return ["kind": kind, "text": String(entry.text.prefix(500)),
                    "output": String(output.prefix(500)), "streaming": entry.isStreaming,
                    "outcome": entry.approvalOutcome ?? ""]
        }
        let reply = chat.entries.last { entry in
            if case .assistant = entry.kind {
                return !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }?.text ?? ""
        let snapshot = await chat.exportSnapshot()
        let delivered = snapshot.items.reversed().compactMap { item -> String? in
            switch item {
            case .user(let text):
                return text
            case .userParts(let parts):
                let text = parts.compactMap { part -> String? in
                    if case .text(let text) = part {
                        return text
                    }
                    return nil
                }.joined(separator: "\n")
                return text.isEmpty ? nil : text
            default:
                return nil
            }
        }.first ?? ""
        return [
            "ok": !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !chat.isRunning,
            "reply": String(reply.prefix(500)),
            "context": context,
            "delivered": String(delivered.prefix(1_200)),
            "couldSend": couldSend,
            "running": chat.isRunning,
            "approvalCommand": approvalCommand,
            "approvalOutcome": approvalOutcome,
            "status": chat.status ?? "",
            "panel": workspace.agent.isPanelVisible,
            "models": models,
            "rows": rows,
            "path": "IDEAgentConversation.send"
        ]
    }

    /// Types `text` after a marker through `insertText` (the keystroke path), then waits for the popup's
    /// first draw and reports the controller's own timeline (`CompletionLatencyTrace`).
    private static func completion(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let offset = offset(of: step, in: host.textView) else {
            return ["ok": false, "error": "marker not found"]
        }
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
            if drawn == nil, let event = CompletionLatencyTrace.events().first(where: { $0.name == "panelDraw" }) {
                drawn = event
            }
            if drawn != nil {
                // The first draw can be the fast list. When the step names labels, keep reading
                // until the finished list includes them or the deadline passes.
                if let expect = step.expect, !expect.isEmpty {
                    let labels = host.intelligenceController?.visibleCompletionItems.map(\.label) ?? []
                    if expect.allSatisfy({ name in labels.contains { $0.hasPrefix(name) } }) { break }
                } else {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let events = CompletionLatencyTrace.events()
        let origin = events.map(\.nanoseconds).min() ?? triggered
        let timeline = events.map { ["event": $0.name, "ms": Double($0.nanoseconds &- origin) / 1e6, "detail": $0.detail] as [String: Any] }
        let presented = events.first { $0.name == "presented" }
        let items = host.intelligenceController?.visibleCompletionItems.map(\.label) ?? []
        var entry: [String: Any] = [
            "ok": drawn != nil,
            "trigger": typed,
            "path": "TextView.insertText / perform(triggerCompletion), then CompletionLatencyTrace panelDraw",
            "timeline": timeline,
            "items": items,
            "itemCount": items.count
        ]
        if let drawn { entry["triggerToPanelDrawMs"] = Double(drawn.nanoseconds &- triggered) / 1e6 }
        if let presented { entry["triggerToPresentedMs"] = Double(presented.nanoseconds &- triggered) / 1e6 }
        if let expect = step.expect { entry["expectedPresent"] = expect.allSatisfy { name in items.contains { $0.hasPrefix(name) } } }
        if step.action == "accept" {
            let wanted = step.name ?? ""
            if let index = items.firstIndex(where: { $0.hasPrefix(wanted) }) {
                if index != 0 { host.intelligenceController?.moveCompletionSelection(by: index) }
                let selected = host.intelligenceController?.selectedCompletionItem?.label ?? ""
                host.intelligenceController?.acceptSelectedCompletion()
                entry["accepted"] = selected
                entry["ok"] = selected.hasPrefix(wanted)
            } else {
                entry["accepted"] = ""
                entry["ok"] = false
                host.intelligenceController?.dismissCompletion()
            }
            return entry
        }
        host.intelligenceController?.dismissCompletion()
        return entry
    }

    /// Writes `keybindings.json` when `text` is set, then calls the Settings Reload path and reads the
    /// live editor keymap. `action` is the key text (`cmd+shift+y`). `name` is the expected command,
    /// or `-` when the key should be unbound.
    private static func keybinding(_ step: Step, in workspace: IDEWorkspace) -> [String: Any] {
        guard let key = step.action, let stroke = KeyStroke(binding: key) else {
            return ["ok": false, "error": "keybinding needs action (a key such as cmd+shift+y)"]
        }
        if let text = step.text {
            guard let url = IDEKeybindingFile.url else {
                return ["ok": false, "error": "no application support directory"]
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                return ["ok": false, "error": "\(error)"]
            }
            IDEKeybindingFile.reloadOpenEditors()
        }
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let bound = host.textView.keymap.action(for: stroke)?.rawValue ?? ""
        let matches = step.name.map { $0 == "-" ? bound.isEmpty : bound == $0 } ?? true
        var menuKey = ""
        var menuMatches = true
        if let commandID = step.path {
            guard let command = IDEMenuCommand.command(bindingID: commandID) else {
                return ["ok": false, "error": "unknown menu command \(commandID)"]
            }
            let shortcut = IDEMenuShortcuts.shortcut(
                for: command, in: workspace.preferences.keymapPreset, goToFile: IDEPreferences.shared.goToFileShortcut
            )
            menuKey = IDEMenuShortcuts.bindingString(of: shortcut)
            if let expected = step.expect?.first {
                if expected.isEmpty {
                    menuMatches = menuKey.isEmpty
                } else if let want = KeyStroke(binding: expected), let got = KeyStroke(binding: menuKey) {
                    menuMatches = want == got
                } else {
                    menuMatches = false
                }
            }
        }
        return [
            "ok": matches && menuMatches,
            "key": key,
            "action": bound,
            "menuCommand": step.path ?? "",
            "menuKey": menuKey,
            "issues": IDEKeybindingFile.lastIssues.map(\.message),
            "file": IDEKeybindingFile.url?.path ?? "",
            "path": "IDEKeybindingFile.reloadOpenEditors (Settings Reload)"
        ]
    }

    // MARK: - Gutter

    private static func findView(named name: String, in root: NSView) -> NSView? {
        if String(describing: type(of: root)) == name {
            return root
        }
        for child in root.subviews { if let found = findView(named: name, in: child) {
            return found
        } }
        return nil
    }

    /// A left mouse-down through the window's own event dispatch on the line-marker column, at the middle of
    /// The run buttons the gutter paints for the open file, from the same refresh the editor uses.
    private static func runnables(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let textView = host.textView
        let fileURL = workspace.workbench.activePane.selectedDocument?.url
        let isJava = fileURL?.pathExtension == "java"
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        var labels: [String] = []
        while Date() < deadline {
            await workspace.refreshJavaTestDecorations(from: textView, fileURL: fileURL, isJava: isJava, content: textView.text)
            labels = textView.gutterDecorations
                .filter { $0.placement == .lineMarkerColumn }
                .map { "\($0.line):\($0.accessibilityLabel)" }
            if let expect = step.expect, expect.allSatisfy({ name in labels.contains { $0.contains(name) } }) { break }
            if step.expect == nil, !labels.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let present = step.expect?.allSatisfy { name in labels.contains { $0.contains(name) } } ?? !labels.isEmpty
        return ["ok": present, "labels": labels, "expectedPresent": present]
    }

    /// The Test Results tab after a gutter Run. `expect` names must appear in the cases or the Gradle
    /// test tree. `text`, when set, must not. `count` is the passed total. `command` is the SwiftPM note
    /// or the Gradle line that carries `--tests`.
    private static func testResults(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(step.seconds ?? 60)
        func listed() -> [String] {
            var items = workspace.testResults.cases.map { "\($0.className).\($0.name):\($0.status.rawValue)" }
            let gradleTests = workspace.testResults.gradle
            for row in gradleTests.rows {
                if let outcome = row.outcome { items.append("\(row.title):\(outcome.rawValue)") }
            }
            for row in gradleTests.reports.rows {
                items.append("\(row.result.className).\(row.result.name):\(row.result.status.rawValue)")
            }
            return items
        }
        func busy() -> Bool {
            workspace.testResults.isRunning || workspace.testResults.gradle.isRunning
                || workspace.gradle.isRunningTasks || workspace.swiftPM.isRunningTasks
                || workspace.xcode.isRunningTasks
        }
        let expect = step.expect ?? []
        let live = step.action == "live"
        while Date() < deadline {
            let summary = workspace.testResults.summaryMessage ?? ""
            let cases = listed()
            let matched = expect.allSatisfy { name in cases.contains { $0.contains(name) } }
            let terminal = workspace.testResults.hasContent && !busy()
                && !summary.hasPrefix("Running") && !summary.contains("Waiting for Gradle")
            if live {
                if matched && workspace.testResults.isRunning { break }
                // A failed start never lists a case. Stop once the run has ended instead of waiting out the deadline.
                if terminal { break }
            } else if matched && !busy() {
                break
            }
            if !live, terminal && !workspace.gradle.isRunningTasks && !workspace.xcode.isRunningTasks { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let cases = listed()
        let swiftConsole = consoleText(workspace.swiftPM.console)
        let gradleConsole = consoleText(workspace.gradle.console)
        let xcodeConsole = consoleText(workspace.xcode.console)
        let swiftCommand = swiftConsole.split(separator: "\n").first { $0.contains("swift test") }.map(String.init)
        let gradleCommand = gradleConsole.split(separator: "\n").first { $0.contains("--tests") || $0.hasPrefix("Tasks:") }.map(String.init)
        let xcodeCommand = xcodeConsole.split(separator: "\n").first { $0.contains("xcodebuild") }.map(String.init)
        let command = swiftCommand ?? gradleCommand ?? xcodeCommand ?? ""
        let present = expect.allSatisfy { name in cases.contains { $0.contains(name) } }
        let forbidden = step.text ?? ""
        let haystack = cases.joined(separator: "\n") + "\n" + command + "\n" + gradleConsole
        let othersAbsent = forbidden.isEmpty || !haystack.contains(forbidden)
        let passed = max(workspace.testResults.passedCount, workspace.testResults.gradle.count(for: .passed))
        let failed = max(
            workspace.testResults.failedCount,
            workspace.testResults.gradle.count(for: .failed) + workspace.testResults.gradle.count(for: .aborted)
        )
        let summary = workspace.testResults.summaryMessage ?? ""
        let terminal = workspace.testResults.hasContent && !busy()
            && !summary.hasPrefix("Running") && !summary.contains("Waiting for Gradle")
        let passedMatches = step.count.map { passed == $0 } ?? true
        let ok = live
            ? (workspace.testResults.isRunning && present && othersAbsent)
            : (terminal && present && othersAbsent && passedMatches && failed == 0)
        return [
            "ok": ok,
            "cases": cases,
            "summary": summary,
            "passed": passed,
            "failed": failed,
            "running": busy(),
            "command": command,
            "console": String(([gradleConsole, xcodeConsole, swiftConsole].first { !$0.isEmpty } ?? "").suffix(1_200))
        ]
    }

    /// Writes a New Project template into `path` under the name `name`.
    private static func createProject(_ step: Step) async -> [String: Any] {
        guard let parent = step.path, let name = step.name else {
            return ["ok": false, "error": "createProject needs a path and a name"]
        }
        let templateID = step.text ?? "swift.xcode.macos-app"
        guard let template = IDEProjectTemplates.template(id: templateID) else {
            return ["ok": false, "error": "unknown template \(templateID)"]
        }
        let options = IDENewProjectOptions(name: name, parentDirectory: URL(fileURLWithPath: parent, isDirectory: true))
        do {
            let root = try await Task.detached {
                try IDEProjectWriter.create(template, options: options)
            }.value
            return ["ok": true, "root": root.path]
        } catch {
            return ["ok": false, "error": String(describing: error)]
        }
    }

    /// Trusts the open Xcode project once its model is loaded. `action` is `trust`.
    private static func xcodeStep(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard step.action == "trust" else {
            return ["ok": false, "error": "xcode action must be trust"]
        }
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        while workspace.xcode.model == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let root = workspace.xcode.rootURL else {
            return ["ok": false, "error": "no Xcode project"]
        }
        IDESharedServices.shared.xcodeTrust.setTrusted(true, for: root)
        let targets = workspace.xcode.model?.targets.map(\.name) ?? []
        return ["ok": workspace.xcode.model != nil && targets.contains { $0.hasSuffix("Tests") }, "targets": targets, "root": root.path]
    }

    /// One Changes or History action, using the same functions the buttons call.
    /// `action` is ready, refresh, stage, unstage, commit, amend, fetch, update, push, history, select, or checkout.
    private static func gitStep(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let git = workspace.gitStatus
        let deadline = Date().addingTimeInterval(step.seconds ?? 20)
        func snapshot(_ ok: Bool) -> [String: Any] {
            let changes = git.changes.map { change -> String in
                let staged = change.staged == nil ? "-" : "staged"
                let unstaged = change.unstaged == nil ? "-" : "unstaged"
                return "\(change.relativePath):\(staged)/\(unstaged)"
            }
            let named = step.name.flatMap { name in git.branchInfos.first { $0.name == name } }
            return [
                "ok": ok,
                "branch": git.currentBranch ?? "",
                "action": git.actionStatus,
                "failed": git.actionFailed,
                "busy": git.isBusy || git.isNetworkBusy,
                "changes": changes,
                "commits": git.commits.map(\.subject),
                "parents": git.commits.first?.parents.count ?? 0,
                "message": git.commitMessage,
                "amend": git.commitOptions.amend,
                "behind": named?.behind ?? -1,
                "upstream": named?.upstream ?? git.branchInfos.first { $0.isCurrent }?.upstream ?? "",
                "history": git.historyFilePath ?? "",
                "root": git.repositoryRootPath ?? "",
                "detail": String((git.commitDetailText ?? "").prefix(400))
            ]
        }
        func wait(_ condition: () -> Bool) async -> Bool {
            while Date() < deadline {
                if condition() {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return condition()
        }
        func change(_ relative: String) -> IDEGitChange? {
            git.changes.first { $0.relativePath == relative }
        }
        switch step.action {
        case "ready":
            let wanted = step.name
            let subjects = step.expect ?? []
            let ok = await wait {
                guard git.isRepository, wanted == nil || git.currentBranch == wanted else {
                    return false
                }
                return subjects.isEmpty || git.commits.contains { subjects.contains($0.subject) }
            }
            return snapshot(ok)
        case "refresh":
            guard let name = step.name else {
                return ["ok": false, "error": "refresh needs name"]
            }
            git.refresh()
            let ok = await wait { change(name)?.unstaged != nil }
            return snapshot(ok)
        case "stage":
            guard let name = step.name, let path = change(name)?.path else {
                return snapshot(false).merging(["error": "no change to stage"]) { _, new in new }
            }
            git.selectChange(path)
            workspace.stageSelectedChanges()
            let ok = await wait { change(name)?.staged != nil && change(name)?.unstaged == nil }
            return snapshot(ok)
        case "unstage":
            guard let name = step.name, let path = change(name)?.path else {
                return snapshot(false).merging(["error": "no change to unstage"]) { _, new in new }
            }
            git.selectChange(path)
            workspace.unstageSelectedChanges()
            let ok = await wait { change(name)?.staged == nil && change(name)?.unstaged != nil }
            return snapshot(ok)
        case "commit":
            git.commitMessage = step.text ?? ""
            workspace.commitStagedChanges()
            let subject = step.text ?? ""
            let ok = await wait { !git.isBusy && !git.isNetworkBusy && git.commits.contains { $0.subject == subject } }
            return snapshot(ok)
        case "amend":
            git.setAmend(true)
            let previous = step.name ?? ""
            let prefilled = await wait { git.commitMessage == previous }
            git.commitMessage = step.text ?? ""
            if step.path == "signoff" { git.commitOptions.signoff = true }
            workspace.commitStagedChanges()
            let subject = step.text ?? ""
            let committed = await wait {
                !git.isBusy && !git.isNetworkBusy && git.commits.first?.subject == subject && !git.commitOptions.amend
            }
            return snapshot(prefilled && committed)
        case "fetch":
            git.fetch()
            let wanted = step.name
            let ok = await wait {
                !git.isBusy && !git.isNetworkBusy && git.actionStatus.contains(step.text ?? "Fetched")
                    && (wanted == nil || git.branchInfos.first { $0.name == wanted }?.behind == (step.count ?? 1))
            }
            return snapshot(ok)
        case "update":
            git.update(strategy: .merge, autostash: true)
            let file = step.path
            let ok = await wait {
                !git.isBusy && !git.isNetworkBusy && git.commits.contains { $0.parents.count == 2 }
                    && (file == nil || FileManager.default.fileExists(atPath: file!))
            }
            return snapshot(ok)
        case "push":
            let branch = step.name ?? git.currentBranch ?? "main"
            git.push(GitPushOptions(remote: "origin", source: branch, targetBranch: branch))
            let ok = await wait {
                !git.isBusy && !git.isNetworkBusy && !git.actionFailed && git.actionStatus.contains("->")
            }
            return snapshot(ok)
        case "checkout":
            guard let name = step.name, let branch = git.branchInfos.first(where: { $0.name == name }) else {
                return snapshot(false).merging(["error": "branch not listed", "branches": git.branchInfos.map(\.name)]) { _, new in new }
            }
            git.checkout(branch)
            let ok = await wait {
                !git.isBusy && !git.isNetworkBusy && git.currentBranch == branch.shortName
                    && git.branchInfos.first { $0.name == branch.shortName }?.upstream == name
            }
            return snapshot(ok)
        case "history":
            guard let relative = step.name ?? step.path, let root = git.repositoryRootPath else {
                return ["ok": false, "error": "history needs a repository and a path"]
            }
            let path = relative.hasPrefix("/") && (relative == root || relative.hasPrefix(root + "/"))
                ? relative
                : URL(fileURLWithPath: root).appendingPathComponent(relative.hasPrefix("/") ? URL(fileURLWithPath: relative).lastPathComponent : relative).path
            git.showFileHistory(path: path)
            let wanted = step.expect ?? []
            let ok = await wait { git.historyFilePath == path && git.commits.map(\.subject) == wanted }
            return snapshot(ok)
        case "select":
            guard let hash = git.commits.first?.hash else {
                return snapshot(false).merging(["error": "no commit"]) { _, new in new }
            }
            git.selectCommit(hash)
            let needle = step.text ?? ""
            let ok = await wait { git.commitDetailText?.contains(needle) == true }
            return snapshot(ok)
        default:
            return ["ok": false, "error": "unknown git action"]
        }
    }

    /// The editor's change stripe, then the diff tab in each layout. `action` is markers, open, or layout.
    private static func diffStep(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let deadline = Date().addingTimeInterval(step.seconds ?? 15)
        func mark(_ change: GutterChange) -> String {
            let kind: String
            switch change.kind {
            case .added:
                kind = "added"
            case .modified:
                kind = "modified"
            case .deleted:
                kind = "deleted"
            }
            return "\(change.line):\(kind):\(change.lineCount)"
        }
        func presented(_ viewer: IDEDiffViewerView) -> [String: Any] {
            let session = viewer.session
            let state: String
            switch session?.state {
            case .ready:
                state = "ready"
            case .loading:
                state = "loading"
            case .binary:
                state = "binary"
            case .failed(let message):
                state = "failed \(message)"
            case nil:
                state = "none"
            }
            return [
                "layout": session?.settings.layout.rawValue ?? "",
                "state": state,
                "leftHidden": viewer.leftTextView.isHidden,
                "rightHidden": viewer.rightTextView.isHidden,
                "unifiedHidden": viewer.unifiedTextView.isHidden,
                "dividerHidden": viewer.subviews.contains { $0 is IDEDiffDividerView && $0.isHidden },
                "left": String(viewer.leftTextView.text.prefix(400)),
                "right": String(viewer.rightTextView.text.prefix(400)),
                "unified": String(viewer.unifiedTextView.text.prefix(400))
            ]
        }
        switch step.action {
        case "markers":
            let view = host.textView
            var marks = view.gutterChanges
            while Date() < deadline {
                marks = view.gutterChanges
                if view.showsGutterChangeStripe, !marks.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            let described = marks.map(mark)
            let wanted = step.name
            let matched = wanted == nil || described.contains { $0.contains(wanted!) }
            return [
                "ok": view.showsGutterChangeStripe && !marks.isEmpty && matched,
                "stripe": view.showsGutterChangeStripe,
                "marks": described,
                "document": view.documentURL?.path ?? "",
                "root": workspace.gitStatus.repositoryRootPath ?? ""
            ]
        case "open":
            let saved = await workspace.saveActiveDocument()
            workspace.gitStatus.refresh()
            let name = step.name ?? ""
            var change: IDEGitChange?
            while Date() < deadline {
                change = workspace.gitStatus.changes.first { $0.relativePath == name && $0.unstaged != nil }
                if change != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard let change else {
                return ["ok": false, "saved": saved, "error": "no unstaged change",
                        "changes": workspace.gitStatus.changes.map(\.relativePath)]
            }
            workspace.gitStatus.selectChange(change.path)
            workspace.showSelectedChangeDiff()
            var viewer = host.createdDiffViewer
            while Date() < deadline {
                viewer = host.createdDiffViewer
                if viewer?.session?.state == .ready, viewer?.leftTextView.text.isEmpty == false { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard let viewer else {
                return ["ok": false, "saved": saved, "error": "no diff viewer"]
            }
            viewer.layoutSubtreeIfNeeded()
            var result = presented(viewer)
            result["ok"] = viewer.session?.state == .ready && viewer.leftTextView.isHidden == false
                && viewer.unifiedTextView.isHidden == true && !viewer.rightTextView.text.isEmpty
            result["saved"] = saved
            return result
        case "layout":
            guard let viewer = host.createdDiffViewer, let session = viewer.session else {
                return ["ok": false, "error": "no diff viewer"]
            }
            switch step.name {
            case "unified":
                session.settings.layout = .unified
            case "sideBySide":
                session.settings.layout = .sideBySide
            default:
                return ["ok": false, "error": "layout must be unified or sideBySide"]
            }
            viewer.layoutSubtreeIfNeeded()
            let unified = step.name == "unified"
            var result = presented(viewer)
            let textsReady = unified ? !viewer.unifiedTextView.text.isEmpty : !viewer.rightTextView.text.isEmpty
            result["ok"] = session.settings.layout.rawValue == step.name && textsReady
                && viewer.unifiedTextView.isHidden == !unified && viewer.leftTextView.isHidden == unified
            return result
        default:
            return ["ok": false, "error": "unknown diff action"]
        }
    }

    /// The text area an assistive app finds inside the editor, and a selection set through it.
    private static func accessStep(in workspace: IDEWorkspace) -> [String: Any] {
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        let children = textView.accessibilityChildren() ?? []
        guard let area = children.compactMap({ $0 as? NSView }).first(where: { $0.accessibilityRole() == .textArea }) else {
            return ["ok": false, "error": "no text area", "childCount": children.count, "scrollRole": textView.accessibilityRole()?.rawValue ?? ""]
        }
        let before = area.accessibilitySelectedText() ?? ""
        let lineRange = area.accessibilityRange(forLine: 0)
        let lineText = area.accessibilityString(for: lineRange) ?? ""
        area.setAccessibilitySelectedTextRange(NSRange(location: lineRange.location, length: min(4, lineRange.length)))
        let selected = area.accessibilitySelectedText() ?? ""
        let insertion = area.accessibilityInsertionPointLineNumber()
        let value = String(((area.accessibilityValue() as? String) ?? "").prefix(120))
        let label = area.accessibilityLabel() ?? ""
        let role = area.accessibilityRole()?.rawValue ?? ""
        return [
            "ok": role == NSAccessibility.Role.textArea.rawValue && label.hasSuffix(", editor")
                && selected == String(lineText.prefix(4)) && insertion == 0 && !value.isEmpty,
            "role": role,
            "scrollRole": textView.accessibilityRole()?.rawValue ?? "",
            "editor": label,
            "selectedBefore": before,
            "selected": selected,
            "insertionLine": insertion,
            "line": String(lineText.prefix(80)),
            "value": value
        ]
    }

    /// Opens the failed case the way a double-click in Test Results does (`openTestSource`).
    private static func openFailure(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard let failed = workspace.testResults.cases.first(where: { $0.status == .failed || $0.status == .aborted }) else {
            return ["ok": false, "error": "no failed case"]
        }
        workspace.openTestSource(failed)
        let wanted = step.count
        let deadline = Date().addingTimeInterval(step.seconds ?? 4)
        while Date() < deadline {
            let line = location(in: workspace)["line"] as? Int ?? 0
            if let wanted, line == wanted { break }
            if wanted == nil, line > 0 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let place = location(in: workspace)
        let file = workspace.workbench.activePane.selectedDocument?.url?.lastPathComponent ?? ""
        let line = place["line"] as? Int ?? 0
        let sourceName = failed.sourceFile?.lastPathComponent ?? ""
        return [
            "ok": !sourceName.isEmpty && file == sourceName && (wanted == nil || line == wanted),
            "file": file,
            "line": line,
            "sourceLine": failed.line ?? 0,
            "sourceFile": sourceName,
            "case": failed.id,
            "message": failed.message ?? ""
        ]
    }

    /// Selects the failed Gradle test and opens the stack frame the details pane would open.
    private static func openGradleFailure(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(step.seconds ?? 60)
        let wantedName = step.name
        var node: GradleTestSession.Node?
        while Date() < deadline {
            node = workspace.testResults.gradle.failedTests().first { test in
                guard let wantedName else {
                    return true
                }
                let name = test.event.methodName ?? test.event.name ?? ""
                return name.contains(wantedName)
            }
            if node?.event.failure?.stackTrace?.isEmpty == false { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let node else {
            let names = workspace.testResults.gradle.failedTests().map { $0.event.methodName ?? $0.event.name ?? "" }
            return ["ok": false, "error": "no failed Gradle test", "failures": names]
        }
        guard let trace = node.event.failure?.stackTrace, !trace.isEmpty else {
            return ["ok": false, "error": "the failure has no stack", "test": node.event.methodName ?? node.event.name ?? ""]
        }
        let frames = trace.split(separator: "\n").compactMap { IDEStackFrameReference.parse(String($0)) }
        let wantedFile = step.text
        guard let frame = frames.first(where: { wantedFile == nil || $0.fileName == wantedFile }) else {
            return ["ok": false, "error": "no frame in the test file", "trace": String(trace.prefix(600))]
        }
        workspace.testResults.gradle.selected = [node.id]
        workspace.openGradleStackFrame(frame, event: node.event)
        let wantedLine = step.count ?? frame.line
        let openedBy = Date().addingTimeInterval(4)
        while Date() < openedBy {
            let line = location(in: workspace)["line"] as? Int ?? 0
            let file = workspace.workbench.activePane.selectedDocument?.url?.lastPathComponent ?? ""
            if file == frame.fileName, line == wantedLine { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let place = location(in: workspace)
        let file = workspace.workbench.activePane.selectedDocument?.url?.lastPathComponent ?? ""
        let line = place["line"] as? Int ?? 0
        return [
            "ok": file == frame.fileName && line == wantedLine,
            "file": file,
            "line": line,
            "frameLine": frame.line,
            "frameFile": frame.fileName,
            "className": frame.className,
            "build": node.event.build,
            "trace": String(trace.prefix(400))
        ]
    }

    /// `line`'s text row. The gutter hit-tests it, the workspace builds the Run / Debug menu, and the probe
    /// takes the menu (`IDERunGutterMenu.auditPresenter`) instead of letting it block, then chooses the item
    /// whose title starts with `name` (`performActionForItem`, which fires what choosing it would).
    private static func gutterClick(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let textView = host.textView
        guard let window = textView.window else {
            return ["ok": false, "error": "the editor is not in a window"]
        }
        guard let offset = offset(of: step, in: textView), let place = textView.textLocation(at: offset) else {
            return ["ok": false, "error": "marker not found"]
        }
        let isLineNumber = step.action == "lineNumber"
        let isFoldRibbon = step.action == "foldRibbon"
        let columnName = isFoldRibbon ? "FoldRibbonView" : (isLineNumber ? "LineNumberView" : "GutterLineMarkerView")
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
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else {
            return ["ok": false, "error": "no event"]
        }

        if isFoldRibbon {
            guard hit === markerView else {
                return ["ok": false, "error": "The click did not hit the fold ribbon"]
            }
            markerView.mouseDown(with: down)
            return ["ok": true, "line": line, "path": "Hit-tested fold ribbon mouseDown"]
        }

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
            "windowWasKey": keyBefore, "appWasActive": activeBefore
        ]
        entry["path"] = "\(delivery) with a left mouse-down on the line-marker column; the pop-up is taken by the probe"
        if isLineNumber {
            // A plain click on a line number toggles a breakpoint (`javaGutterLineClicked`); no menu.
            try? await Task.sleep(for: .milliseconds(200))
            if workspace.debugger.breakpoints.filter({ $0.kind == .line }).isEmpty, !keyBefore {
                // The app is not active, so the window ignores the click. Call the handler the gutter would
                // have called (`gutterLineClickHandler`), with the same event; the report says so.
                entry["path"] = "TextView.gutterLineClickHandler (the window was not key, so the mouse event was not handled)"
                _ = textView.gutterLineClickHandler?(GutterLineClick(line: line, isSecondary: false, event: down))
                try? await Task.sleep(for: .milliseconds(200))
            }
            entry["breakpointLines"] = workspace.debugger.breakpoints.filter { $0.kind == .line }.map(\.line)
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
            if workspace.window?.attachedSheet != nil || workspace.debugger.java.isStopped
                || workspace.debugger.dap.presentsDebugger { break }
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
        if workspace.debugger.dap.presentsDebugger {
            return dapDebugState(in: workspace)
        }
        let session = workspace.debugger.java
        var state: [String: Any] = ["debugActive": session.isActive, "debugStopped": session.isStopped]
        switch session.state {
        case .idle:
            state["debugState"] = "idle"
        case .launching:
            state["debugState"] = "launching"
        case .running:
            state["debugState"] = "running"
        case let .stopped(file, line, reason):
            state["debugState"] = "stopped"
            state["stopFile"] = file.lastPathComponent
            state["stopLine"] = line
            state["stopReason"] = reason
        case .terminated:
            state["debugState"] = "terminated"
        case .failed(let message):
            state["debugState"] = "failed"
            state["debugFailure"] = message
        }
        state["frames"] = session.stackFrames.map { "\($0.className).\($0.name):\($0.line)" }
        state["variables"] = session.variables.map { "\($0.name ?? "?") (\($0.type)) = \($0.value)" }
        state["debugTabSelected"] = workspace.bottomTabs.isSelected(.debug)
        var bands: [[String: Any]] = []
        var hints: [[String: Any]] = []
        for pane in workspace.workbench.panes {
            guard let textView = workspace.editorHosts.peek(pane.id)?.textView else { continue }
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
        state["watches"] = workspace.debugger.watches.map { expression -> String in
            switch session.watchResults[expression] {
            case .value(let value)?: return "\(expression) = \(value.value)"
            case .failure(let message)?: return "\(expression) = error: \(message)"
            case nil: return "\(expression) = pending"
            }
        }
        return state
    }

    /// The Swift and JavaScript tool window (`DAPDebugSession`), which is what Debug shows once a
    /// `lldb-dap` or js-debug launch has started.
    private static func dapDebugState(in workspace: IDEWorkspace) -> [String: Any] {
        let session = workspace.debugger.dap
        var state: [String: Any] = ["debugActive": session.isActive, "debugStopped": session.isStopped, "adapter": "dap"]
        switch session.state {
        case .idle:
            state["debugState"] = "idle"
        case .launching:
            state["debugState"] = "launching"
        case .running:
            state["debugState"] = "running"
        case let .stopped(file, line, reason):
            state["debugState"] = "stopped"
            state["stopFile"] = file?.lastPathComponent
            state["stopLine"] = line
            state["stopReason"] = reason
        case .terminated:
            state["debugState"] = "terminated"
        case .failed(let message):
            state["debugState"] = "failed"
            state["debugFailure"] = message
        }
        state["frames"] = session.frames.map { "\($0.name):\($0.line)" }
        state["variables"] = session.variables.map { "\($0.name) (\($0.type)) = \($0.value)" }
        state["debugTabSelected"] = workspace.bottomTabs.isSelected(.debug)
        var bands: [[String: Any]] = []
        var hints: [[String: Any]] = []
        for pane in workspace.workbench.panes {
            guard let textView = workspace.editorHosts.peek(pane.id)?.textView else { continue }
            for band in textView.lineBackgrounds { bands.append(["line": band.line, "count": band.lineCount, "pane": "\(pane.id)".suffix(4).description]) }
            for hint in textView.supplementaryInlayHints {
                let line = (textView.textLocation(at: hint.utf16Offset)?.lineNumber ?? -1) + 1
                hints.append(["line": line, "label": hint.label])
            }
        }
        state["executionBands"] = bands
        state["inlineValues"] = hints
        state["debugConsole"] = String(session.console.chunks.map(\.text).joined().suffix(400))
        state["swiftConsole"] = String(workspace.swiftPM.console.lines.map(\.text).joined(separator: "\n").suffix(500))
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
            state["sessionLog"] = String(session.log.plainText.prefix(1_200))
        }
        // Why a launch did not start: the run problem goes to the Gradle console as a note and the draft opens.
        if let draft = workspace.run.runConfigurationDraft {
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
        guard let offset = offset(of: step, in: host.textView) else {
            return ["ok": false, "error": "text not found"]
        }
        host.textView.selectedRange = NSRange(location: offset, length: step.count ?? 0)
        host.textView.insertText(step.text ?? "")
        let began = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(step.seconds ?? 20)
        func javac() -> [TextViewDiagnostic] { host.textView.diagnostics.filter { $0.source == "javac" } }
        func done() -> Bool {
            if let name = step.name {
                return javac().contains { $0.message.hasPrefix(name) }
            }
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
        guard let controller = host.intelligenceController else {
            return ["ok": false, "error": "no intelligence controller"]
        }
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
        guard let wanted = step.name else {
            return ["ok": true, "titles": titles]
        }
        guard let row = titles.firstIndex(of: wanted) else {
            view.isHidden = true
            return ["ok": false, "error": "action not offered", "titles": titles,
                    "problems": workspace.problems.files.flatMap(\.rows).map { "\($0.url.lastPathComponent):\($0.diagnostic.range.start.line + 1):\($0.diagnostic.range.start.column) \($0.diagnostic.source)/\($0.diagnostic.code ?? "-"): \($0.diagnostic.message.prefix(60))" }]
        }
        let textBefore = host.textView.text
        view.selectRow(row)
        guard let action = view.selectedAction else {
            return ["ok": false, "error": "row has no action", "titles": titles]
        }
        view.onSelectAction?(action)
        try? await Task.sleep(for: .milliseconds(300))
        view.isHidden = true
        return ["ok": true, "titles": titles, "applied": wanted, "offeredAfterMs": firstOfferedMs ?? -1,
                "changed": host.textView.text != textBefore, "text": host.textView.text]
    }

    /// Saves the active file and runs the SwiftPM system's `swift build`, the same command Build uses.
    /// The disposable window's trust store is marked trusted first, so the trust sheet does not run.
    private static func swiftBuild(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let system = workspace.swiftPM
        guard let root = system.rootURL else {
            return ["ok": false, "error": "no Swift package"]
        }
        IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
        let manifestDeadline = Date().addingTimeInterval(15)
        while system.manifest == nil, Date() < manifestDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard system.manifest != nil else {
            return ["ok": false, "error": "Swift package was not recognized"]
        }
        let saved = await workspace.writeActiveDocument()
        final class OutcomeBox: @unchecked Sendable {
            var outcomes: [IDESwiftPMOutcome] = []
            var done = false
        }
        let box = OutcomeBox()
        let testing = step.action == "test"
        let invocation = testing
            ? IDESwiftPMInvocation(title: "swift test", arguments: ["test"])
            : IDESwiftPMInvocation(title: "swift build", arguments: ["build"])
        system.run([invocation]) { outcomes in
            box.outcomes = outcomes
            box.done = true
        }
        let deadline = Date().addingTimeInterval(step.seconds ?? 120)
        while !box.done, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let outcome = box.outcomes.first
        return ["ok": box.done && outcome?.succeeded == true, "saved": saved,
                "status": Int(outcome?.status ?? -1), "ran": !box.outcomes.isEmpty,
                "output": String((outcome?.output ?? "").suffix(testing ? 2_500 : 800))]
    }

    /// The SwiftPM model the sidebar lists: targets and tasks after import, the reload banner after
    /// `Package.swift` changes, and the model after the banner's reload.
    private static func swiftpm(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let system = workspace.swiftPM
        func snapshot() -> [String: Any] {
            let modules: Int
            if case .synced(let count, _) = system.syncState { modules = count } else { modules = -1 }
            return [
                "targets": system.manifest?.targets.map(\.name) ?? [],
                "tasks": system.tasks.map(\.name),
                "modules": modules,
                "changed": system.hasConfigurationChanges,
                "active": system.isActive
            ]
        }
        if step.action == "trust" {
            guard let root = system.rootURL else {
                return ["ok": false, "error": "no project root"]
            }
            IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
            var trusted = snapshot()
            trusted["ok"] = true
            return trusted
        }
        if step.action == "idle" {
            let idleDeadline = Date().addingTimeInterval(step.seconds ?? 60)
            while system.isBusy, Date() < idleDeadline {
                try? await Task.sleep(for: .milliseconds(40))
            }
            var idle = snapshot()
            idle["ok"] = !system.isBusy
            return idle
        }
        if step.action == "reload" {
            workspace.reloadPendingProject()
        }
        let wanted = (step.text ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        var current = snapshot()
        while Date() < deadline {
            current = snapshot()
            let tasks = current["tasks"] as? [String] ?? []
            let ready: Bool
            if step.action == "changed" {
                ready = current["changed"] as? Bool == true
            } else if wanted.isEmpty {
                ready = system.manifest != nil
            } else {
                ready = wanted.allSatisfy { tasks.contains($0) }
            }
            if ready { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let tasks = current["tasks"] as? [String] ?? []
        let ready = step.action == "changed"
            ? current["changed"] as? Bool == true
            : wanted.isEmpty ? system.manifest != nil : wanted.allSatisfy { tasks.contains($0) }
        var result = current
        result["ok"] = ready
        return result
    }

    /// Runs `swift run` and records whether stdout and stderr lines reach the SwiftPM console while
    /// the command is still running.
    private static func swiftStream(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let system = workspace.swiftPM
        guard let root = system.rootURL else {
            return ["ok": false, "error": "no Swift package"]
        }
        IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
        let manifestDeadline = Date().addingTimeInterval(15)
        while system.manifest == nil, Date() < manifestDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard system.manifest != nil else {
            return ["ok": false, "error": "Swift package was not recognized"]
        }
        final class OutcomeBox: @unchecked Sendable {
            var outcomes: [IDESwiftPMOutcome] = []
            var done = false
        }
        let box = OutcomeBox()
        system.run([IDESwiftPMInvocation(title: "swift run Tool", arguments: ["run", "Tool"])]) { outcomes in
            box.outcomes = outcomes
            box.done = true
        }
        var stdoutWhileRunning = false
        var stderrWhileRunning = false
        let deadline = Date().addingTimeInterval(step.seconds ?? 150)
        while !box.done, Date() < deadline {
            if system.isRunningTasks {
                for line in system.console.lines {
                    guard case .process(let output) = line else { continue }
                    if output.stream == .stdout, output.text.contains("stdout-early") { stdoutWhileRunning = true }
                    if output.stream == .stderr, output.text.contains("stderr-late") { stderrWhileRunning = true }
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let outcome = box.outcomes.first
        var streams: [[String: String]] = []
        for line in system.console.lines {
            guard case .process(let output) = line else { continue }
            if output.text.contains("stdout-early") || output.text.contains("stderr-late") || output.text.contains("stdout-late") {
                streams.append(["stream": output.stream == .stdout ? "stdout" : "stderr", "text": output.text])
            }
        }
        let succeeded = box.done && outcome?.succeeded == true && stdoutWhileRunning && stderrWhileRunning
        return ["ok": succeeded, "status": Int(outcome?.status ?? -1), "ran": !box.outcomes.isEmpty,
                "stdoutWhileRunning": stdoutWhileRunning, "stderrWhileRunning": stderrWhileRunning,
                "lines": streams, "output": String((outcome?.output ?? "").suffix(800))]
    }

    /// One window's cancel paths. `index` drops a Swift walk before it publishes, then lets the next
    /// walk publish. `search` starts a find and replaces it before either scan runs. `completion`
    /// types a member dot and dismisses the request before its task runs.
    private static func cancelChain(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        switch step.action {
        case "index":
            guard let path = step.path else {
                return ["ok": false, "error": "index needs a path"]
            }
            let root = URL(fileURLWithPath: path).standardizedFileURL
            let name = step.name ?? "ProbeCancelledType"
            IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
            workspace.preferences.saveWhenIdle = false
            workspace.openProjectFolder(root)
            workspace.swiftSupport.cancelIndexing()
            let dropped = await workspace.swiftSupport.index.symbols(matching: name, limit: 8).map(\.name)
            workspace.swiftSupport.projectDidChange(root: root)
            await workspace.swiftSupport.waitForIndex()
            let published = await workspace.swiftSupport.index.symbols(matching: name, limit: 8).map(\.name)
            let absent = !dropped.contains(name)
            let present = published.contains(name)
            return [
                "ok": absent && present,
                "dropped": dropped,
                "published": published,
                "path": "IDESwiftSupport.cancelIndexing"
            ]
        case "search":
            let late = step.text ?? "late-marker"
            let early = step.name ?? "early-marker"
            let before = workspace.findInFiles.cancelledSearches
            workspace.showFindInFiles()
            workspace.findInFiles.query = late
            workspace.runFindInFiles()
            workspace.findInFiles.query = early
            let version = workspace.findInFiles.resultsVersion
            workspace.runFindInFiles()
            await waitUntil(seconds: step.seconds ?? 10) {
                workspace.findInFiles.resultsVersion != version && !workspace.findInFiles.status.hasPrefix("Searching")
            }
            let files = workspace.findInFiles.hits.map { $0.url.lastPathComponent }
            let cancelled = workspace.findInFiles.cancelledSearches > before
            return [
                "ok": cancelled && files.contains("main.swift") && !files.contains("Late.swift"),
                "cancelled": cancelled,
                "files": files,
                "status": workspace.findInFiles.status,
                "path": "IDEWorkspace.runFindInFiles"
            ]
        case "completion":
            let host = workspace.host(for: workspace.workbench.activePaneID)
            guard let offset = offset(of: step, in: host.textView) else {
                return ["ok": false, "error": "marker not found"]
            }
            host.textView.selectedRange = NSRange(location: offset, length: 0)
            host.intelligenceController?.dismissCompletion()
            CompletionLatencyTrace.reset()
            host.textView.insertText(".")
            host.intelligenceController?.dismissCompletion()
            await waitUntil(seconds: step.seconds ?? 2) { false }
            // The dot was only there to start the request. Take it back before a later build reads the file.
            workspace.undoActiveEditor()
            let items = host.intelligenceController?.visibleCompletionItems.map(\.label) ?? []
            let drew = CompletionLatencyTrace.events().contains { $0.name == "panelDraw" }
            return [
                "ok": !drew && !items.contains { $0.hasPrefix("probeMarker") },
                "drew": drew,
                "items": items,
                "path": "EditorIntelligenceController.dismissCompletion"
            ]
        default:
            return ["ok": false, "error": "cancelChain action must be index, search, or completion"]
        }
    }

    /// Cancels the in-flight SwiftPM import, reloads, then stops a command that has already printed.
    /// Import cancellation has to happen in this call: the next probe step yields, and a small
    /// manifest finishes parsing before then.
    private static func swiftCancel(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let system = workspace.swiftPM
        switch step.action {
        case "import":
            guard let path = step.path else {
                return ["ok": false, "error": "import needs a path"]
            }
            let root = URL(fileURLWithPath: path).standardizedFileURL
            IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
            workspace.openProjectFolder(root)
            let caught = system.syncState.isSyncing
            if caught { system.cancelSync() }
            let summary: String
            if case .failed(let text) = system.syncState { summary = text } else { summary = "" }
            return [
                "ok": caught && summary == "SwiftPM sync cancelled" && system.manifest == nil && system.isActive,
                "caughtSyncing": caught,
                "sync": swiftSyncLabel(system.syncState),
                "active": system.isActive,
                "offMainThread": IDESwiftPMProjectSystem.readsOffTheMainThread
            ]
        case "reload":
            system.reload()
            let wanted = (step.text ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let names = system.manifest?.targets.map(\.name) ?? []
            let modules: Int
            if case .synced(let count, _) = system.syncState { modules = count } else { modules = -1 }
            return [
                "ok": modules > 0 && (wanted.isEmpty || names == wanted),
                "sync": swiftSyncLabel(system.syncState),
                "modules": modules,
                "targets": names
            ]
        case "stop":
            guard let root = system.rootURL else {
                return ["ok": false, "error": "no Swift package"]
            }
            IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
            let manifestDeadline = Date().addingTimeInterval(15)
            while system.manifest == nil, Date() < manifestDeadline {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard system.manifest != nil else {
                return ["ok": false, "error": "Swift package was not recognized"]
            }
            let deadline = Date().addingTimeInterval(step.seconds ?? 150)
            var sawStarted = false
            var launched = false
            while Date() < deadline {
                // A package graph can still be loading after the manifest is readable. `run` does
                // nothing while that task is busy, so wait and try again instead of missing it.
                if !launched, !system.isBusy {
                    system.run([IDESwiftPMInvocation(title: "swift run Tool", arguments: ["run", "Tool"])], completion: nil)
                    launched = system.isRunningTasks
                }
                if system.isRunningTasks, swiftConsoleLines(system).contains(where: { $0["text"] == "started" && $0["stream"] == "stdout" }) {
                    sawStarted = true
                    break
                }
                if launched, !system.isRunningTasks { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            if sawStarted { system.cancelTasks() }
            while system.isRunningTasks, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(40))
            }
            let lines = swiftConsoleLines(system)
            let cancelled = system.console.lines.contains { line in
                if case .note(let text) = line {
                    return text == "Cancelled"
                }
                return false
            }
            let finished = lines.contains { $0["text"] == "finished" }
            let notes: [String] = system.console.lines.compactMap { line in
                if case .note(let text) = line {
                    return text
                }
                return nil
            }
            return [
                "ok": sawStarted && cancelled && !finished && !system.isRunningTasks,
                "sawStarted": sawStarted,
                "cancelled": cancelled,
                "finished": finished,
                "running": system.isRunningTasks,
                "lines": lines.map { $0["text"] ?? "" },
                "notes": notes
            ]
        default:
            return ["ok": false, "error": "swiftCancel action must be import, reload, or stop"]
        }
    }

    private static func swiftSyncLabel(_ state: IDEProjectSyncState) -> String {
        switch state {
        case .notDetected:
            return "notDetected"
        case .awaitingTrust:
            return "awaitingTrust"
        case .untrusted:
            return "untrusted"
        case .syncing:
            return "syncing"
        case let .synced(modules, dependencies):
            return "synced:\(modules):\(dependencies)"
        case .failed(let summary):
            return "failed:\(summary)"
        }
    }

    private static func swiftConsoleLines(_ system: IDESwiftPMProjectSystem) -> [[String: String]] {
        system.console.lines.compactMap { line in
            switch line {
            case .process(let output):
                return ["stream": output.stream == .stdout ? "stdout" : "stderr", "text": output.text]
            case .note(let text):
                return ["stream": "note", "text": text]
            }
        }
    }

    /// The diagram tab Find Action opened: its state and the nodes and links the viewer draws.
    private static func diagram(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(step.seconds ?? 90)
        var session: IDEDiagramSession?
        while Date() < deadline {
            session = diagramSession(in: workspace)
            if let session, !session.isLoading { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let session else {
            return ["ok": false, "error": "no diagram tab"]
        }
        let document = session.document
        let titles = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.id, $0.title) })
        let edges = document.edges.map { "\(titles[$0.sourceID] ?? "") → \(titles[$0.destinationID] ?? "")" }
        let state: String
        switch session.state {
        case .loading:
            state = "loading"
        case .ready:
            state = "ready"
        case .empty(let message):
            state = "empty:\(message)"
        case .failed(let message):
            state = "failed:\(message)"
        }
        let selected = workspace.workbench.activePane.selectedDocument
        let nodes = document.nodes.map(\.title)
        let shown = selected?.contentKind == .diagram && session.request.id == IDESwiftPMProjectSystem.resolvedPackagesDiagramID
        return [
            "ok": shown && state == "ready" && !nodes.isEmpty,
            "state": state,
            "title": session.title,
            "nodes": nodes,
            "edges": edges,
            "selected": selected?.displayName ?? "",
            "notice": session.notice ?? ""
        ]
    }

    /// The JDK a Maven toolchain declaration selected, read after the POM import.
    private static func mavenToolchain(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(step.seconds ?? 30)
        while Date() < deadline {
            if workspace.maven.model != nil { break }
            if case .failed = workspace.maven.syncState { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let modules = workspace.maven.model?.modules ?? []
        let toolchains = modules.map { module in
            let version = module.compiler?.toolchainVersion.map(String.init) ?? "none"
            return "\(module.path):\(version)"
        }
        let releases = (workspace.maven.model?.javaProjectModel.platformReleases ?? []).sorted().map(String.init)
        let wanted = step.text ?? "8"
        return [
            "ok": toolchains.contains { $0.hasSuffix(":\(wanted)") } && releases.contains(wanted),
            "sync": swiftSyncLabel(workspace.maven.syncState),
            "toolchains": toolchains,
            "releases": releases
        ]
    }

    /// Reads a Maven reactor, opens its library diagram, then runs and cancels one module goal.
    private static func mavenReactor(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(min(step.seconds ?? 60, 60))
        while Date() < deadline {
            if workspace.maven.model != nil { break }
            if case .failed = workspace.maven.syncState { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let maven = workspace.maven
        let modules = (maven.model?.modules ?? []).map { "\($0.path):\($0.artifactId)" }.sorted()
        let tasks = maven.tasks.map(\.path).filter { $0.hasSuffix(":package") || $0.hasSuffix(":compile") }.sorted()
        let links = (maven.model?.modules ?? []).flatMap { module in
            module.compileProjectDependencies.map { "\(module.path) → \($0.projectPath)" }
        }
        let tree = maven.model.map { IDEMavenTree.flatten(IDEMavenTree.build($0), expanded: [], filter: "slf4j") } ?? []
        let dependencies = tree.map { "\($0.node.title)|\($0.node.detail)" }
        let modulePath = step.path ?? ":app"
        workspace.diagrams.showMavenDependencyDiagram(modulePath: modulePath)
        let drawn = Date().addingTimeInterval(20)
        var session: IDEDiagramSession?
        while Date() < drawn {
            session = diagramSession(in: workspace)
            if let session, !session.isLoading { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let document = session?.document
        let nodes = document?.nodes.map { "\($0.kind.rawValue)|\($0.title)|\($0.subtitle)" } ?? []
        let state: String
        switch session?.state {
        case .ready:
            state = "ready"
        case .empty(let message):
            state = "empty:\(message)"
        case .failed(let message):
            state = "failed:\(message)"
        case .loading, nil:
            state = session == nil ? "none" : "loading"
        }
        let shown = workspace.workbench.activePane.selectedDocument?.contentKind == .diagram
            && session?.request.id.hasPrefix("maven:libraries:") == true
        let goal = step.text ?? "exec:exec"
        let selector = step.name ?? "probe:app"
        let limit = step.seconds ?? 180
        let stream = await watchMavenGoal(goal, module: selector, in: workspace, seconds: limit, cancel: false)
        let cancel = await watchMavenGoal(goal, module: selector, in: workspace, seconds: limit, cancel: true)
        return [
            "ok": swiftSyncLabel(maven.syncState).hasPrefix("synced:") && modules.contains(":app:app") && modules.contains(":lib:lib"),
            "sync": swiftSyncLabel(maven.syncState),
            "modules": modules,
            "tasks": tasks,
            "links": links,
            "dependencies": dependencies,
            "state": state,
            "shown": shown,
            "nodes": nodes,
            "streamAFirst": stream.sawAFirst,
            "streamAWhileRunning": stream.sawAWhileRunning,
            "exitedZero": stream.exitedZero,
            "streamLog": String(stream.text.suffix(500)),
            "cancelSawA": cancel.sawAWhileRunning,
            "cancelNote": cancel.cancelled,
            "cancelSawB": cancel.sawB,
            "cancelLog": String(cancel.text.suffix(500))
        ]
    }

    /// Polls the Maven console. With `cancel`, stops the goal once the first marker has arrived.
    private static func watchMavenGoal(
        _ goal: String, module: String, in workspace: IDEWorkspace, seconds: Double, cancel: Bool
    ) async -> (sawAFirst: Bool, sawAWhileRunning: Bool, exitedZero: Bool, cancelled: Bool, sawB: Bool, text: String) {
        let idle = Date().addingTimeInterval(seconds)
        while Date() < idle, workspace.maven.isBusy {
            Self.answerTrustSheet(in: workspace)
            try? await Task.sleep(for: .milliseconds(40))
        }
        workspace.maven.runGoals([goal], module: module)
        let deadline = Date().addingTimeInterval(seconds)
        var sawAFirst = false
        var sawAWhileRunning = false
        var didCancel = false
        while Date() < deadline {
            Self.answerTrustSheet(in: workspace)
            let running = workspace.maven.isRunningGoals
            let text = Self.consoleText(workspace.maven.console)
            let hasA = text.contains("UMBRA_MAVEN_A")
            let hasB = text.contains("UMBRA_MAVEN_B")
            if hasA && !hasB { sawAFirst = true }
            if hasA && running { sawAWhileRunning = true }
            if cancel, sawAFirst, sawAWhileRunning, !didCancel {
                workspace.maven.cancelTasks()
                didCancel = true
            }
            let settled = !workspace.maven.isRunningGoals
                && (text.contains("Maven exited") || text.contains("Goal run cancelled") || text.contains("Not run:"))
            let failed = text.contains("Maven exited") && !text.contains("Maven exited 0")
            if cancel, settled {
                try? await Task.sleep(for: .milliseconds(200))
                break
            }
            if !cancel, settled, failed || text.contains("Not run:") {
                try? await Task.sleep(for: .milliseconds(200))
                break
            }
            if !cancel, hasA, hasB, settled, text.contains("Maven exited 0") { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let text = Self.consoleText(workspace.maven.console)
        return (
            sawAFirst, sawAWhileRunning,
            text.contains("Maven exited 0") && text.contains("UMBRA_MAVEN_B"),
            text.contains("Goal run cancelled"),
            text.contains("UMBRA_MAVEN_B"),
            text
        )
    }

    /// The library diagram the Gradle sidebar opens, including a version Gradle replaced.
    private static func gradleDiagram(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let project = step.name ?? ":app"
        workspace.diagrams.showGradleDependencyDiagram(projectPath: project)
        let deadline = Date().addingTimeInterval(step.seconds ?? 180)
        var session: IDEDiagramSession?
        while Date() < deadline {
            Self.answerTrustSheet(in: workspace)
            session = diagramSession(in: workspace)
            if let session, !session.isLoading { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let session else {
            return ["ok": false, "error": "no diagram tab"]
        }
        let document = session.document
        let titles = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.id, $0.title) })
        let nodes = document.nodes.map { "\($0.kind.rawValue)|\($0.title)|\($0.subtitle)" }
        let edges = document.edges.map { edge in
            "\(titles[edge.sourceID] ?? "") → \(titles[edge.destinationID] ?? "")|\(edge.kind.rawValue)|\(edge.label)"
        }
        let state: String
        switch session.state {
        case .loading:
            state = "loading"
        case .ready:
            state = "ready"
        case .empty(let message):
            state = "empty:\(message)"
        case .failed(let message):
            state = "failed:\(message)"
        }
        let selected = workspace.workbench.activePane.selectedDocument
        let shown = selected?.contentKind == .diagram && session.request.id.hasPrefix("gradle:libraries:")
        let replaced = nodes.contains { $0.hasPrefix("replacedLibrary|") }
        let asked = edges.contains { $0.contains("|replaced|asked ") }
        return [
            "ok": shown && state == "ready" && replaced && asked,
            "state": state,
            "title": session.title,
            "shown": shown,
            "nodes": nodes,
            "edges": edges,
            "notice": session.notice ?? ""
        ]
    }

    private static func diagramSession(in workspace: IDEWorkspace) -> IDEDiagramSession? {
        for pane in workspace.workbench.panes {
            for document in pane.documents where document.contentKind == .diagram {
                if let session = workspace.diagrams.store.session(for: document.id) {
                    return session
                }
            }
        }
        return nil
    }

    /// Sets a SwiftPM executable's arguments and working directory, then runs it the way Run does.
    private static func swiftLaunch(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard let provider = workspace.runProviders.provider(IDESwiftRunProvider.self) else {
            return ["ok": false, "error": "no Swift run provider"]
        }
        switch step.action {
        case "configure":
            guard let name = step.name else {
                return ["ok": false, "error": "configure needs a name"]
            }
            provider.setLaunchSettings(
                IDESwiftLaunchSettings(arguments: step.text ?? "", workingDirectory: step.path), for: name
            )
            let stored = provider.launchSettings(for: name)
            return ["ok": stored.arguments == (step.text ?? "") && stored.workingDirectory == step.path,
                    "arguments": stored.arguments, "directory": stored.workingDirectory ?? ""]
        case "run":
            guard let name = step.name else {
                return ["ok": false, "error": "run needs a name"]
            }
            let idleDeadline = Date().addingTimeInterval(30)
            while workspace.swiftPM.isRunningTasks, Date() < idleDeadline {
                try? await Task.sleep(for: .milliseconds(40))
            }
            provider.runExecutable(name)
            let deadline = Date().addingTimeInterval(step.seconds ?? 120)
            var log = ""
            var command = ""
            var directory = ""
            while Date() < deadline {
                if let session = workspace.runs.sessions.last(where: { $0.title == name }) {
                    log = session.log.plainText
                    command = session.commandLine ?? ""
                    directory = session.workingDirectory?.path ?? ""
                    if log.contains("args:") && log.contains("cwd:") { break }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return ["ok": log.contains("args:") && log.contains("cwd:"), "command": command,
                    "directory": directory, "log": String(log.suffix(500))]
        default:
            return ["ok": false, "error": "swiftLaunch action must be configure or run"]
        }
    }

    /// Opens the integrated terminal, asks the shell for its tty and size, resizes the pane, and asks again.
    private static func terminal(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        if step.action == "sessions" {
            return await terminalSessions(step, in: workspace)
        }
        if step.action == "colors" {
            return await terminalColors(step, in: workspace)
        }
        if step.action == "unicode" {
            return await terminalUnicode(step, in: workspace)
        }
        guard step.action == "pty" else {
            return ["ok": false, "error": "terminal action must be pty, sessions, colors, or unicode"]
        }
        workspace.terminal.showTerminal()
        let opened = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < opened {
            if let host = workspace.terminal.activeTerminalHost(), host.isShellRunning { break }
            workspace.window?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let host = workspace.terminal.activeTerminalHost(), host.isShellRunning else {
            return ["ok": false, "error": "the terminal shell did not start",
                    "visible": workspace.bottomPanel.isVisible]
        }
        await waitUntil(seconds: 3) { !(host.recentText(lines: 8) ?? "").isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        func screen() -> String { host.recentText(lines: 80) ?? "" }
        func send(_ command: String, until ready: () -> Bool) async -> Bool {
            host.sendToShell(command + "\r")
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            while Date() < deadline {
                if ready() {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        let sawDevice = await send("printf 'UMBRA_TTY:%s\\n' \"$(/usr/bin/tty)\"") { screen().contains("UMBRA_TTY:/dev/") }
        let sawFirst = await send("printf 'UMBRA_SIZE_A:%s\\n' \"$(/bin/stty size)\"") { size(after: "UMBRA_SIZE_A:", in: screen()) != nil }
        let before = host.terminalGrid
        let firstSize = size(after: "UMBRA_SIZE_A:", in: screen())
        let taller = workspace.bottomPanel.height < 280
        workspace.bottomPanel.height = taller ? 480 : 140
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let resized = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < resized {
            workspace.window?.contentView?.layoutSubtreeIfNeeded()
            if host.terminalGrid.rows != before.rows || host.terminalGrid.cols != before.cols { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        if host.terminalGrid.rows == before.rows && host.terminalGrid.cols == before.cols {
            let next = NSSize(width: max(host.bounds.width, 200), height: taller ? 480 : 140)
            host.setFrameSize(next)
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(200))
        }
        let after = host.terminalGrid
        let sawSecond = await send("printf 'UMBRA_SIZE_B:%s\\n' \"$(/bin/stty size)\"") { size(after: "UMBRA_SIZE_B:", in: screen()) != nil }
        let secondSize = size(after: "UMBRA_SIZE_B:", in: screen())
        let device = screen().split(separator: "\n").compactMap { line -> String? in
            guard let range = line.range(of: "UMBRA_TTY:") else {
                return nil
            }
            return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }.last ?? ""
        let gridChanged = after.rows != before.rows || after.cols != before.cols
        let shellMatches = secondSize.map { $0.rows == after.rows && $0.cols == after.cols } ?? false
        let sizeChanged = firstSize.map { left in
            secondSize.map { left.rows != $0.rows || left.cols != $0.cols } ?? false
        } ?? false
        return [
            "ok": sawDevice && device.hasPrefix("/dev/") && sawFirst && sawSecond && gridChanged && shellMatches && sizeChanged,
            "device": device,
            "sizeBefore": firstSize.map { "\($0.rows) \($0.cols)" } ?? "",
            "sizeAfter": secondSize.map { "\($0.rows) \($0.cols)" } ?? "",
            "rowsBefore": before.rows, "colsBefore": before.cols,
            "rowsAfter": after.rows, "colsAfter": after.cols,
            "height": workspace.bottomPanel.height,
            "text": String(screen().suffix(600))
        ]
    }

    /// Reads the synced Gradle model, runs one task until both markers stream, then cancels a second run.
    private static func gradleProject(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let gradle = workspace.gradle
        let modules = (gradle.model?.subprojects ?? []).map(\.path).sorted()
        let tasks = gradle.tasks.map(\.path).filter { path in
            path.hasSuffix(":compileJava") || path.hasSuffix(":classes") || path.hasSuffix(":probeSlow") || path.hasSuffix(":jar")
        }.sorted()
        let graph = gradle.moduleDependencyGraph
        let nodes = (graph?.components ?? []).map(\.projectPath).sorted()
        let edges = (graph?.edges ?? []).map { edge -> String in
            let from = graph?.components.first { $0.key == edge.from }?.projectPath ?? edge.from
            let to = graph?.components.first { $0.key == edge.to }?.projectPath ?? edge.to
            return "\(from) → \(to)"
        }
        let task = step.name ?? ":app:probeSlow"
        let limit = step.seconds ?? 120
        let stream = await watchGradleTask(task, in: workspace, seconds: limit, cancel: false)
        let cancel = await watchGradleTask(task, in: workspace, seconds: limit, cancel: true)
        let synced = swiftSyncLabel(gradle.syncState).hasPrefix("synced:")
        let linked = edges.contains(":app → :lib")
        let discovered = tasks.contains(":app:probeSlow") && tasks.contains { $0.hasPrefix(":lib:") }
        let streamed = stream.sawAFirst && stream.sawAWhileRunning && stream.exitedZero
        let stopped = cancel.sawAWhileRunning && cancel.cancelled && !cancel.sawB
        return [
            "ok": synced && modules.contains(":app") && modules.contains(":lib") && discovered && linked && streamed && stopped,
            "sync": swiftSyncLabel(gradle.syncState),
            "modules": modules,
            "tasks": tasks,
            "taskCount": gradle.tasks.count,
            "nodes": nodes,
            "edges": edges,
            "streamAFirst": stream.sawAFirst,
            "streamAWhileRunning": stream.sawAWhileRunning,
            "streamBWhileRunning": stream.sawBWhileRunning,
            "exitedZero": stream.exitedZero,
            "streamLog": String(stream.text.suffix(500)),
            "cancelSawA": cancel.sawAWhileRunning,
            "cancelNote": cancel.cancelled,
            "cancelSawB": cancel.sawB,
            "cancelLog": String(cancel.text.suffix(500))
        ]
    }

    /// Polls the Gradle session log. With `cancel`, stops the task once the first marker has arrived.
    private static func watchGradleTask(
        _ task: String, in workspace: IDEWorkspace, seconds: Double, cancel: Bool
    ) async -> (sawAFirst: Bool, sawAWhileRunning: Bool, sawBWhileRunning: Bool, exitedZero: Bool, cancelled: Bool, sawB: Bool, text: String) {
        let idle = Date().addingTimeInterval(seconds)
        while Date() < idle, workspace.gradle.isBusy {
            Self.answerTrustSheet(in: workspace)
            try? await Task.sleep(for: .milliseconds(40))
        }
        workspace.gradle.runTasks([task])
        let deadline = Date().addingTimeInterval(seconds)
        var sawAFirst = false
        var sawAWhileRunning = false
        var sawBWhileRunning = false
        var didCancel = false
        while Date() < deadline {
            Self.answerTrustSheet(in: workspace)
            let running = workspace.gradle.isRunningTasks
            let text = Self.consoleText(workspace.gradle.console)
            let hasA = text.contains("UMBRA_GRADLE_A")
            let hasB = text.contains("UMBRA_GRADLE_B")
            if hasA && !hasB { sawAFirst = true }
            if hasA && running { sawAWhileRunning = true }
            if hasB && running { sawBWhileRunning = true }
            if cancel, sawAFirst, sawAWhileRunning, !didCancel {
                workspace.gradle.cancelTasks()
                didCancel = true
            }
            if !cancel, hasA, hasB, !workspace.gradle.isBusy, text.contains("Gradle exited 0") { break }
            if cancel, didCancel, !workspace.gradle.isBusy { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let text = Self.consoleText(workspace.gradle.console)
        return (
            sawAFirst, sawAWhileRunning, sawBWhileRunning,
            text.contains("Gradle exited 0") && text.contains("UMBRA_GRADLE_B"),
            text.contains("Task run cancelled"),
            text.contains("UMBRA_GRADLE_B"),
            text
        )
    }

    /// Saves the Gradle run, Application, and JUnit configurations and launches each one.
    private static func runGradleConfigurations(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard let file = step.path else {
            return ["ok": false, "error": "gradle needs the main source path"]
        }
        workspace.run.editRunConfiguration()
        guard let editor = workspace.run.runConfigurationsEditor else {
            return ["ok": false, "error": "the run configuration editor did not open"]
        }
        var gradle = editor.add(kind: .gradle, target: .gradleRun(projectPath: ":", taskName: "run"), name: "Probe Gradle")
        gradle.programArguments = "gradle-marker"
        editor.selected = gradle
        var app = editor.add(kind: .application, target: .classpathMain(className: "probe.Main", sourceFile: file), name: "Probe App")
        app.programArguments = "classpath-marker"
        editor.selected = app
        editor.add(kind: .junit, target: .gradleTest(taskPath: ":test", filters: ["probe.MainTest.probeAdds"], sourceFile: file), name: "Probe JUnit")
        workspace.run.applyRunConfigurationEdits(editor.changes(), select: app.id)
        editor.markApplied()
        workspace.run.dismissRunConfigurationSheet()
        let limit = step.seconds ?? 180
        let gradleRun = await launchNamed("Probe Gradle", in: workspace, seconds: limit) { text, _ in text.contains("args:gradle-marker") }
        let appRun = await launchNamed("Probe App", in: workspace, seconds: limit) { _, session in session.contains("args:classpath-marker") }
        let tests = await launchNamed("Probe JUnit", in: workspace, seconds: limit) { text, _ in
            Self.junitPassed(in: workspace, console: text)
        }
        let presentation = Self.junitEvidence(in: workspace)
        let ok = gradleRun.found && appRun.found && tests.found
        return ["ok": ok, "gradle": gradleRun.detail, "application": appRun.detail,
                "junit": tests.detail + "\n" + presentation,
                "tests": Self.junitCases(in: workspace),
                "gradleLog": String(gradleRun.detail.suffix(400)),
                "appLog": String(appRun.detail.suffix(400)),
                "junitLog": String((tests.detail + "\n" + presentation).suffix(500))]
    }

    /// Saves a Gradle run configuration for one module's task and launches it.
    private static func gradleModuleRun(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let projectPath = step.path ?? ":app"
        let taskName = step.name ?? "probeApp"
        let marker = step.text ?? "UMBRA_APP_TASK"
        workspace.run.editRunConfiguration()
        guard let editor = workspace.run.runConfigurationsEditor else {
            return ["ok": false, "error": "the run configuration editor did not open"]
        }
        var config = editor.add(
            kind: .gradle, target: .gradleRun(projectPath: projectPath, taskName: taskName), name: "Probe Module"
        )
        config.storeAsProjectFile = true
        editor.selected = config
        let configID = config.id
        workspace.run.applyRunConfigurationEdits(editor.changes(), select: configID)
        editor.markApplied()
        workspace.run.dismissRunConfigurationSheet()
        let saved = workspace.run.runConfigurations.first { $0.id == configID }
        let target: String
        if case let .gradleRun(path, task) = saved?.target {
            target = "\(path) \(task ?? "run")"
        } else {
            target = ""
        }
        let folder = workspace.project.rootURL?.appendingPathComponent(".umbra/runConfigurations", isDirectory: true)
        let stored = folder.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }?
            .compactMap { name -> String? in
                guard let folder else {
                    return nil
                }
                return try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            }.joined(separator: "\n") ?? ""
        let taskPath = projectPath == ":" ? taskName : "\(projectPath):\(taskName)"
        let run = await launchNamed("Probe Module", in: workspace, seconds: step.seconds ?? 180) { text, _ in
            text.contains(marker) && text.contains(taskPath) && !workspace.gradle.isBusy
        }
        return [
            "ok": run.found && target == "\(projectPath) \(taskName)" && stored.contains(projectPath) && stored.contains(taskName),
            "target": target,
            "task": taskPath,
            "stored": stored.contains(projectPath) && stored.contains(taskName),
            "log": String(run.detail.suffix(700))
        ]
    }

    /// A Gradle JUnit launch shows its cases in the Test Results tab, not in the Gradle console notes.
    private static func junitPassed(in workspace: IDEWorkspace, console: String) -> Bool {
        let gradleTests = workspace.testResults.gradle
        let namedRow = gradleTests.rows.contains { $0.title.contains("probeAdds") && $0.outcome == .passed }
        let namedReport = gradleTests.reports.rows.contains {
            $0.result.name.contains("probeAdds") && $0.result.status == .passed
        }
        let namedCase = !workspace.testResults.isRunning
            && workspace.testResults.cases.contains { $0.name.contains("probeAdds") && $0.status == .passed }
        let namedLog = !workspace.gradle.isBusy && console.contains("probeAdds") && console.contains("BUILD SUCCESSFUL")
        return namedRow || namedReport || namedCase || namedLog
    }

    private static func junitCases(in workspace: IDEWorkspace) -> [String] {
        let fromStore = workspace.testResults.cases.map { "\($0.className).\($0.name):\($0.status.rawValue)" }
        let fromRows = workspace.testResults.gradle.rows.compactMap { row -> String? in
            guard let outcome = row.outcome else {
                return nil
            }
            return "\(row.title):\(outcome.rawValue)"
        }
        let fromReports = workspace.testResults.gradle.reports.rows.map {
            "\($0.result.className).\($0.result.name):\($0.result.status.rawValue)"
        }
        return fromStore + fromRows + fromReports
    }

    private static func junitEvidence(in workspace: IDEWorkspace) -> String {
        let gradleTests = workspace.testResults.gradle
        let state = gradleTests.summary?.state.rawValue ?? "none"
        return "tests-tab:\(state) \(gradleTests.status ?? "") passed:\(gradleTests.count(for: .passed))"
    }

    /// Saves a Maven package configuration and launches it.
    private static func runMavenConfiguration(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        workspace.run.editRunConfiguration()
        guard let editor = workspace.run.runConfigurationsEditor else {
            return ["ok": false, "error": "the run configuration editor did not open"]
        }
        let goals = step.text?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
        let goalList = goals.isEmpty ? ["package"] : goals
        let module = step.path.flatMap { $0.isEmpty ? nil : $0 }
        var config = editor.add(kind: .maven, target: .mavenGoals(module: module, goals: goalList), name: "Probe Maven")
        config.storeAsProjectFile = true
        editor.selected = config
        let configID = config.id
        workspace.run.applyRunConfigurationEdits(editor.changes(), select: configID)
        editor.markApplied()
        workspace.run.dismissRunConfigurationSheet()
        let marker = step.name ?? "BUILD SUCCESS"
        let run = await launchNamed("Probe Maven", in: workspace, seconds: step.seconds ?? 180) { text, _ in
            guard text.contains(marker), !workspace.maven.isRunningGoals else {
                return false
            }
            if marker == "BUILD FAILURE" {
                return text.contains("Maven exited") && !text.contains("Maven exited 0")
            }
            return marker == "BUILD SUCCESS" || text.contains("Maven exited 0")
        }
        let saved = workspace.run.runConfigurations.first { $0.id == configID }
        let target: String
        if case let .mavenGoals(savedModule, savedGoals) = saved?.target {
            target = "\(savedModule ?? "reactor") \(savedGoals.joined(separator: " "))"
        } else {
            target = ""
        }
        let folder = workspace.project.rootURL?
            .appendingPathComponent(".umbra/runConfigurations", isDirectory: true)
        let stored = folder.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }?
            .compactMap { name -> String? in
                guard let folder else {
                    return nil
                }
                return try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            }.joined(separator: "\n") ?? ""
        return ["ok": run.found && target.contains(goalList.joined(separator: " ")),
                "target": target, "stored": stored.contains(goalList[0]),
                "log": String(run.detail.suffix(500))]
    }

    /// Launches the saved configuration `name` and waits until `ready` sees it in the consoles or the run log.
    private static func launchNamed(
        _ name: String, in workspace: IDEWorkspace, seconds: Double,
        ready: (String, String) -> Bool
    ) async -> (found: Bool, detail: String) {
        guard let configuration = workspace.run.runConfigurations.first(where: { $0.displayName == name }) else {
            return (false, "missing \(name)")
        }
        let idle = Date().addingTimeInterval(seconds)
        while Date() < idle, workspace.gradle.isBusy || workspace.maven.isRunningGoals {
            Self.answerTrustSheet(in: workspace)
            try? await Task.sleep(for: .milliseconds(50))
        }
        workspace.javaRun.launch(configuration, mode: .run)
        let deadline = Date().addingTimeInterval(seconds)
        var detail = ""
        while Date() < deadline {
            Self.answerTrustSheet(in: workspace)
            let consoles = Self.consoleText(workspace.gradle.console) + "\n" + Self.consoleText(workspace.maven.console)
            let session = workspace.runs.sessions.last?.log.plainText ?? ""
            detail = consoles + "\n" + session
            if ready(consoles, session) {
                return (true, detail)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return (false, detail)
    }

    /// Maven asks whether to trust the project when the goal starts, after the folder has already opened.
    private static func answerTrustSheet(in workspace: IDEWorkspace) {
        guard let sheet = workspace.window?.attachedSheet, let content = sheet.contentView else {
            return
        }
        var buttons: [NSButton] = []
        func collect(_ view: NSView) {
            if let button = view as? NSButton { buttons.append(button) }
            view.subviews.forEach(collect)
        }
        collect(content)
        buttons.first { $0.title == "Trust Project" }?.performClick(nil)
    }

    /// Notes plus the task's own stdout and stderr, which the Gradle console keeps in its session log.
    private static func consoleText(_ console: IDEProjectConsoleLog) -> String {
        var text = console.lines.map(\.text).joined(separator: "\n")
        if let log = console.sessionLog {
            let end = log.snapshot.bytes
            if end > 0, let lines = try? log.displayLines(in: 0..<end) {
                text += "\n" + lines.map(\.text).joined(separator: "\n")
            }
        }
        return text
    }

    /// Creates run configurations through the Edit Configurations editor, writes them the way OK does,
    /// and runs the Java file configuration.
    private static func runConfig(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        guard step.action == "save" || step.action == "gradle" || step.action == "maven", step.action == "save" ? step.path != nil : true else {
            return ["ok": false, "error": "runConfig action must be save, gradle, or maven"]
        }
        if step.action == "gradle" {
            return await runGradleConfigurations(step, in: workspace)
        }
        if step.action == "maven" {
            return await runMavenConfiguration(step, in: workspace)
        }
        let file = step.path!
        let arguments = step.text ?? ""
        workspace.run.editRunConfiguration()
        guard let editor = workspace.run.runConfigurationsEditor else {
            return ["ok": false, "error": "the run configuration editor did not open"]
        }
        editor.add(kind: .application, target: .classpathMain(className: "ProbeMain", sourceFile: file), name: "Probe App")
        editor.add(kind: .gradle, target: .gradleRun(projectPath: ":", taskName: "run"), name: "Probe Gradle")
        editor.add(kind: .junit, target: .gradleTest(taskPath: ":test", filters: [], sourceFile: nil), name: "Probe JUnit")
        editor.add(kind: .maven, target: .mavenGoals(module: nil, goals: ["package"]), name: "Probe Maven")
        var fileConfig = editor.add(kind: .javaFile, target: .singleFile(path: file), name: "Probe File")
        fileConfig.programArguments = arguments
        fileConfig.storeAsProjectFile = true
        editor.selected = fileConfig
        let fileID = fileConfig.id
        workspace.run.applyRunConfigurationEdits(editor.changes(), select: fileID)
        editor.markApplied()
        workspace.run.dismissRunConfigurationSheet()
        guard let saved = workspace.run.runConfigurations.first(where: { $0.id == fileID }) else {
            return ["ok": false, "error": "the Java file configuration was not saved",
                    "names": workspace.run.runConfigurations.map(\.displayName)]
        }
        let folder = URL(fileURLWithPath: file).deletingLastPathComponent()
            .appendingPathComponent(".umbra/runConfigurations", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let stored = files.compactMap { name -> String? in
            let url = folder.appendingPathComponent(name)
            return try? String(contentsOf: url, encoding: .utf8)
        }.joined(separator: "\n")
        let kinds = Set(workspace.run.runConfigurations.map { $0.kind.rawValue }).sorted()
        workspace.javaRun.launch(saved, mode: .run)
        let deadline = Date().addingTimeInterval(step.seconds ?? 90)
        var log = ""
        var status = ""
        while Date() < deadline {
            if let session = workspace.runs.sessions.last {
                log = session.log.plainText
                status = session.statusText
                if log.contains("args:\(arguments)") { break }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let ran = log.contains("args:\(arguments)")
        return [
            "ok": ran && stored.contains("Probe File") && stored.contains(arguments) && kinds.count == 5,
            "kinds": kinds, "files": files, "status": status,
            "command": workspace.runs.sessions.last?.commandLine ?? "",
            "log": String(log.suffix(500))
        ]
    }

    /// Prints CJK, a combining character, and an emoji, checks column alignment, then copies and pastes them.
    private static func terminalUnicode(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let sample = "あe\u{0301}😀Z"
        workspace.terminal.showTerminal()
        let opened = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < opened {
            if let host = workspace.terminal.activeTerminalHost(), host.isShellRunning { break }
            workspace.window?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let host = workspace.terminal.activeTerminalHost(), host.isShellRunning else {
            return ["ok": false, "error": "the terminal shell did not start"]
        }
        await waitUntil(seconds: 3) { !(host.recentText(lines: 8) ?? "").isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        host.sendToShell("printf 'UMBRA_UNI:%s\\n' '\(sample)'\r")
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        var grid = host.renderedGrid()
        var rowIndex: Int?
        while Date() < deadline {
            grid = host.renderedGrid()
            rowIndex = grid.firstIndex { row in
                let joined = row.map { String($0.split(separator: "/", maxSplits: 1).first ?? "") }.joined()
                return joined.contains("UMBRA_UNI:") && joined.contains("😀")
            }
            if rowIndex != nil { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let rowIndex, rowIndex < grid.count else {
            let visible = grid.prefix(4).map { $0.prefix(20).joined(separator: " ") }.joined(separator: "\n")
            return ["ok": false, "error": "the unicode line was not painted",
                    "grid": visible, "text": String((host.recentText(lines: 20) ?? "").suffix(400))]
        }
        let row = grid[rowIndex]
        func text(of cell: String) -> String { String(cell.split(separator: "/", maxSplits: 1).first ?? "") }
        func width(of cell: String) -> String { String(cell.split(separator: "/", maxSplits: 1).last ?? "") }
        guard let start = row.firstIndex(where: { text(of: $0) == "あ" }) else {
            return ["ok": false, "error": "the CJK cell was not found", "row": row.prefix(24).joined(separator: " ")]
        }
        let slice = Array(row[start...].prefix(8))
        let layout = slice.map { "\(text(of: $0))/\(width(of: $0))" }.joined(separator: " ")
        let combining = text(of: slice[2])
        let aligned = slice.count >= 6
            && text(of: slice[0]) == "あ" && width(of: slice[0]) == "wide" && width(of: slice[1]) == "spacer"
            && (combining == "e\u{0301}" || combining == "é") && width(of: slice[2]) == "narrow"
            && text(of: slice[3]) == "😀" && width(of: slice[3]) == "wide" && width(of: slice[4]) == "spacer"
            && text(of: slice[5]) == "Z" && width(of: slice[5]) == "narrow"
        let copied = host.copyCells(row: rowIndex, fromCol: start, toCol: start + 5) ?? ""
        host.sendToShell("printf 'UMBRA_PASTE:%s\\n' '")
        host.pasteIntoShell()
        host.sendToShell("'\r")
        let pastedDeadline = Date().addingTimeInterval(step.seconds ?? 8)
        var screen = ""
        while Date() < pastedDeadline {
            screen = host.recentText(lines: 30) ?? ""
            if !copied.isEmpty && screen.contains("UMBRA_PASTE:\(copied)") { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let pasted = !copied.isEmpty && screen.contains("UMBRA_PASTE:\(copied)")
        return [
            "ok": aligned && (copied == sample || copied == "あé😀Z") && pasted,
            "layout": layout, "copied": copied, "pasted": pasted,
            "text": String(screen.suffix(500))
        ]
    }

    /// Prints 16-color, 256-color, and truecolor samples and reads the colors the terminal paints.
    private static func terminalColors(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        workspace.terminal.showTerminal()
        let opened = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < opened {
            if let host = workspace.terminal.activeTerminalHost(), host.isShellRunning { break }
            workspace.window?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let host = workspace.terminal.activeTerminalHost(), host.isShellRunning else {
            return ["ok": false, "error": "the terminal shell did not start"]
        }
        await waitUntil(seconds: 3) { !(host.recentText(lines: 8) ?? "").isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        host.sendToShell("printf '\\033[31mR\\033[0m \\033[38;5;196mC\\033[0m \\033[38;2;10;20;30mT\\033[0m\\n'\r")
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        var cells: [String] = []
        while Date() < deadline {
            cells = host.renderedColoredCells()
            if cells.contains("T:10,20,30") { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        func last(_ letter: String) -> String {
            cells.last { $0.hasPrefix(letter + ":") } ?? ""
        }
        let red = last("R")
        let cube = last("C")
        let truth = last("T")
        return [
            "ok": red == "R:204,102,102" && cube == "C:255,0,0" && truth == "T:10,20,30",
            "red": red, "cube": cube, "truecolor": truth,
            "text": String((host.recentText(lines: 12) ?? "").suffix(400))
        ]
    }

    /// Opens two terminal tabs, gives each shell its own variable, switches between them, and closes one.
    private static func terminalSessions(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        func running() -> [IDETerminalHostView] { workspace.terminal.terminalHosts().filter(\.isShellRunning) }
        func waitRunning(_ count: Int) async -> Bool {
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            while Date() < deadline {
                workspace.window?.contentView?.layoutSubtreeIfNeeded()
                if running().count >= count {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        func mark(_ host: IDETerminalHostView, name: String) async -> Bool {
            host.sendToShell("UMBRA_TAB=\(name); printf 'UMBRA_MARK:%s\\n' \"$UMBRA_TAB\"\r")
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            while Date() < deadline {
                if (host.recentText(lines: 40) ?? "").contains("UMBRA_MARK:\(name)") {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        func again(_ host: IDETerminalHostView, name: String, marker: String) async -> Bool {
            host.sendToShell("printf '\(marker):%s\\n' \"$UMBRA_TAB\"\r")
            let deadline = Date().addingTimeInterval(step.seconds ?? 8)
            while Date() < deadline {
                if (host.recentText(lines: 40) ?? "").contains("\(marker):\(name)") {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }

        workspace.terminal.showTerminal()
        guard await waitRunning(1), let first = workspace.terminal.activeTerminalHost() else {
            return ["ok": false, "error": "the first shell did not start", "tabs": workspace.bottomPanel.tabs.count]
        }
        await waitUntil(seconds: 3) { !(first.recentText(lines: 8) ?? "").isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        let firstPid = first.shellPid
        let firstMarked = await mark(first, name: "one")
        let firstID = workspace.bottomPanel.selectedTabID
        workspace.terminal.addTerminalTab()
        guard await waitRunning(2) else {
            return ["ok": false, "error": "the second shell did not start", "running": running().count,
                    "tabs": workspace.bottomPanel.tabs.count]
        }
        await waitUntil(seconds: step.seconds ?? 8) {
            let host = workspace.terminal.activeTerminalHost()
            return host?.isShellRunning == true && host?.shellPid != firstPid
        }
        guard let second = workspace.terminal.activeTerminalHost(), second.shellPid != firstPid else {
            return ["ok": false, "error": "the second shell did not become active", "running": running().count]
        }
        await waitUntil(seconds: 3) { !(second.recentText(lines: 8) ?? "").isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        let secondPid = second.shellPid
        let secondID = workspace.bottomPanel.selectedTabID
        let secondMarked = await mark(second, name: "two")
        if let firstID { workspace.terminal.selectTerminalTab(firstID) }
        await waitUntil(seconds: 2) { workspace.terminal.activeTerminalHost()?.shellPid == firstPid }
        let back = await again(first, name: "one", marker: "UMBRA_BACK")
        if let secondID { workspace.terminal.selectTerminalTab(secondID) }
        await waitUntil(seconds: 2) { workspace.terminal.activeTerminalHost()?.shellPid == secondPid }
        let switched = await again(second, name: "two", marker: "UMBRA_SWITCH")
        if let secondID { workspace.terminal.closeTerminalTab(secondID) }
        let closed = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < closed {
            workspace.window?.contentView?.layoutSubtreeIfNeeded()
            workspace.window?.displayIfNeeded()
            let state = Self.processState(secondPid)
            if state == "gone" || state == "zombie" { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let survivor = workspace.terminal.activeTerminalHost()
        let continued: Bool
        if let survivor {
            continued = await again(survivor, name: "one", marker: "UMBRA_LEFT")
        } else {
            continued = false
        }
        let secondState = Self.processState(secondPid)
        let secondGone = secondState == "gone" || secondState == "zombie"
        let tabs = workspace.bottomPanel.tabs.count
        return [
            "ok": firstMarked && secondMarked && back && switched && continued && secondGone
                && survivor?.shellPid == firstPid && survivor?.isShellRunning == true && tabs == 1,
            "firstPid": Int(firstPid), "secondPid": Int(secondPid),
            "tabs": tabs, "secondGone": secondGone, "secondState": secondState,
            "firstText": String((survivor?.recentText(lines: 30) ?? "").suffix(500)),
            "secondText": String((second.recentText(lines: 30) ?? "").suffix(500))
        ]
    }

    /// `gone` when the pid is not in the process table, otherwise a short state name.
    private static func processState(_ pid: pid_t) -> String {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = mib.withUnsafeMutableBufferPointer { buffer in
            sysctl(buffer.baseAddress, u_int(buffer.count), &info, &size, nil, 0)
        }
        if rc != 0 || size < MemoryLayout<kinfo_proc>.stride {
            return "gone"
        }
        switch Int32(info.kp_proc.p_stat) {
        case SZOMB:
            return "zombie"
        case SRUN:
            return "run"
        case SSTOP:
            return "stop"
        default:
            return "sleep"
        }
    }

    private static func size(after marker: String, in text: String) -> (rows: Int, cols: Int)? {
        for line in text.split(separator: "\n").reversed() {
            guard let range = line.range(of: marker) else { continue }
            let parts = line[range.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: " ")
                .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            guard parts.count == 2 else { continue }
            return (parts[0], parts[1])
        }
        return nil
    }

    /// Points SwiftPM at one `swift` executable, the same key the Swift settings field stores, and
    /// waits until that executable's log contains `text`.
    private static func swiftToolchain(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        switch step.action {
        case "select":
            guard let path = step.path else {
                return ["ok": false, "error": "select needs a path"]
            }
            UserDefaults.standard.set(path, forKey: IDESwiftToolchain.pathKey)
            if let package = step.text {
                IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: URL(fileURLWithPath: package).standardizedFileURL)
            }
            let resolved = IDESwiftPMProjectSystem.resolveSwift(environment: workspace.swiftPM.launchEnvironment) ?? ""
            return ["ok": resolved == path, "resolved": resolved]
        case "wait":
            guard let path = step.path, let needle = step.text else {
                return ["ok": false, "error": "wait needs a path and text"]
            }
            let deadline = Date().addingTimeInterval(step.seconds ?? 20)
            var contents = ""
            while Date() < deadline {
                contents = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                if contents.contains(needle) { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return ["ok": contents.contains(needle), "log": contents]
        default:
            return ["ok": false, "error": "swiftToolchain action must be select or wait"]
        }
    }

    /// Runs Extract Method or Extract Variable through the editor action. The probe answers the name
    /// prompt and applies a preview plan the same way the rename probe does.
    private static func refactor(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let controller = host.intelligenceController, let action = step.action, let newName = step.name else {
            return ["ok": false, "error": "refactor needs action and name"]
        }
        guard let offset = offset(of: step, in: host.textView) else {
            return ["ok": false, "error": "marker not found"]
        }
        let length = min(max(0, step.count ?? 0), host.textView.documentLength - offset)
        host.textView.selectedRange = NSRange(location: offset, length: length)
        let originalName = controller.onRequestRefactoringName
        let originalPresent = controller.onPresentWorkspaceEditPlan
        let originalFailed = controller.onRenameFailed
        var promptAnswered = false
        var previewShown = false
        var failure: String?
        controller.onRenameFailed = { message in
            failure = message
            originalFailed?(message)
        }
        controller.onRequestRefactoringName = { _, _, _, completion in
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
            controller.onRequestRefactoringName = originalName
            controller.onPresentWorkspaceEditPlan = originalPresent
            controller.onRenameFailed = originalFailed
        }
        let before = host.textView.text
        _ = host.textView.perform(EditorActionID(action))
        let deadline = Date().addingTimeInterval(step.seconds ?? 8)
        while Date() < deadline, host.textView.text == before, failure == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return [
            "ok": host.textView.text != before && failure == nil,
            "promptAnswered": promptAnswered,
            "previewSheetBypassed": previewShown,
            "failure": failure ?? "",
            "changed": host.textView.text != before,
            "path": "TextView.perform(\(action)); the probe answers the refactoring name prompt"
        ]
    }

    /// Runs the window's own rename: the controller prepares it and plans it, the probe answers the name
    /// prompt (by wrapping `onRequestRename`) and the preview sheet (`onPresentWorkspaceEditPlan` applies),
    /// and the edit goes through `IDERefactoringController.apply`, which records the undo transaction.
    private static func rename(_ step: Step, in workspace: IDEWorkspace) async -> [String: Any] {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        guard let controller = host.intelligenceController, let newName = step.name else {
            return ["ok": false, "error": "no controller or name"]
        }
        guard let offset = offset(of: step, in: host.textView) else {
            return ["ok": false, "error": "marker not found"]
        }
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
        controller.onRequestRename = { _, completion in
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
        let before = workspace.refactorings.history.undoStack.count
        _ = host.textView.perform(.rename)
        let deadline = Date().addingTimeInterval(step.seconds ?? 10)
        while Date() < deadline, workspace.refactorings.history.undoStack.count == before {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let transaction = workspace.refactorings.history.undoStack.last
        return [
            "ok": workspace.refactorings.history.undoStack.count > before,
            "transactionName": transaction?.name ?? "",
            "transactionFiles": transaction?.changes.map { ($0.original.lastPathComponent as NSString) as String } ?? [],
            "notifications": workspace.notifications.items.suffix(5).map { "\($0.title) \($0.detail ?? "")" },
            "renameFailure": failure ?? "",
            "promptAnswered": promptAnswered,
            "previewSheetBypassed": previewShown,
            "path": "TextView.perform(.rename) → controller → IDERefactoringController.apply (prompt answered by the probe)"
        ]
    }

    // MARK: - Helpers

    private static func offset(of step: Step, in textView: TextView) -> Int? {
        let text = textView.text as NSString
        let base: Int
        if let marker = step.after {
            let range = text.range(of: marker)
            guard range.location != NSNotFound else {
                return nil
            }
            base = range.location + range.length
        } else if let marker = step.before {
            let range = text.range(of: marker)
            guard range.location != NSNotFound else {
                return nil
            }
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
            "lineText": String(window.prefix { !$0.isNewline })
        ]
    }

    private static func firstWorkspace() async -> IDEWorkspace {
        while true {
            if let workspace = IDEWindowRegistry.shared.workspaces.first {
                return workspace
            }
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
        guard result == KERN_SUCCESS else {
            return []
        }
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
        labelLog.last { $0.at <= time }?.label ?? ""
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
            guard let self else {
                return
            }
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
                "busyEvents": busyEvents.suffix(50).map { ["label": $0.label, "ms": $0.ms, "atMs": $0.atMs] as [String: Any] }
            ]
        }
    }
}

#endif
