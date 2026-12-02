import AppKit
import Foundation
import Penumbra

#if DEBUG

/// Debug-only driver for the full-app recovery harness (`Scripts/recovery-harness.sh`). It runs the
/// real app with normal session persistence and recovery, opens and edits disposable files through
/// the editor, and writes what it saw to a JSON report; the script kills the process with SIGKILL and
/// relaunches it to check what came back.
///
/// It refuses to run unless every user store points into the harness root: `HOME` and
/// `CFFIXED_USER_HOME` (Application Support, caches, trust files, local history), `--session-dir`
/// (session and recovery files), and a process name starting with `UmbraRecoveryHarness`, which is
/// the `UserDefaults` domain of an unbundled executable. Release builds compile this file out.
///
/// Edits go through `TextView.insertText`, the text-input path a keystroke takes after the input
/// method; no keyboard events are synthesized (System Events UI scripting is not available here).
@MainActor
enum IDERecoveryHarness {
    struct Step: Decodable {
        struct Edit: Decodable {
            var location: Int
            var length: Int
            var text: String
        }

        struct File: Decodable {
            var path: String
            var edits: [Edit]
            var selection: [Int]?
        }

        /// `edit` opens and edits; `inspect` reports what a launch restored; `editMore` restores,
        /// then edits the restored tabs again (to watch a write fail).
        var phase: String
        var report: String
        var files: [File] = []
        var untitled: [String] = []
        var waitSeconds: Double = 3
        /// Seconds to wait after the launch settles before editing (the script changes the disk meanwhile).
        var delayBeforeEdit: Double = 0

        private enum CodingKeys: String, CodingKey {
            case phase, report, files, untitled, waitSeconds, delayBeforeEdit
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            phase = try container.decode(String.self, forKey: .phase)
            report = try container.decode(String.self, forKey: .report)
            files = try container.decodeIfPresent([File].self, forKey: .files) ?? []
            untitled = try container.decodeIfPresent([String].self, forKey: .untitled) ?? []
            waitSeconds = try container.decodeIfPresent(Double.self, forKey: .waitSeconds) ?? 3
            delayBeforeEdit = try container.decodeIfPresent(Double.self, forKey: .delayBeforeEdit) ?? 0
        }
    }

    nonisolated static var stepPath: String? {
        ProcessInfo.processInfo.environment["UMBRA_RECOVERY_HARNESS_STEP"]
    }

    /// Checked before AppKit starts: anything not isolated stops the process.
    static func installIfRequested() {
        guard let stepPath else { return }
        guard let problem = isolationProblem() else {
            IDEWorkspace.suppressesFirstRunGuide = true
            Task { @MainActor in await run(stepPath: stepPath) }
            return
        }
        FileHandle.standardError.write(Data("UmbraRecoveryHarness refused to start: \(problem)\n".utf8))
        exit(64)
    }

    /// Why this process is not isolated, or nil when it is.
    nonisolated static func isolationProblem(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments,
        processName: String = ProcessInfo.processInfo.processName
    ) -> String? {
        guard let root = environment["UMBRA_RECOVERY_HARNESS_ROOT"], root.hasPrefix("/"), root.count > 8 else {
            return "UMBRA_RECOVERY_HARNESS_ROOT must be an absolute disposable folder"
        }
        // `/tmp` and `/private/tmp` are one folder; `standardizedFileURL` writes an existing path
        // the short way and a path not created yet the long way, so both are made short.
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
            return "HOME and CFFIXED_USER_HOME must be inside the harness root"
        }
        guard let session = IDESessionFiles.sessionDirectoryOverride(arguments: arguments), inside(session.path) else {
            return "--session-dir must be inside the harness root (root \(rootPath), arguments \(arguments))"
        }
        guard processName.hasPrefix("UmbraRecoveryHarness") else {
            return "the executable must be a copy named UmbraRecoveryHarness… (its own UserDefaults domain)"
        }
        guard !arguments.contains("--acp-ui-test") else {
            return "--acp-ui-test turns session persistence off"
        }
        return nil
    }

    private static func run(stepPath: String) async {
        guard let data = FileManager.default.contents(atPath: stepPath),
              let step = try? JSONDecoder().decode(Step.self, from: data) else {
            FileHandle.standardError.write(Data("UmbraRecoveryHarness: unreadable step \(stepPath)\n".utf8))
            exit(65)
        }
        let workspace = await firstWorkspace()
        await workspace.sessionRestoreTask?.value
        var report: [String: Any] = [
            "phase": step.phase,
            "pid": Int(getpid()),
            "processName": ProcessInfo.processInfo.processName,
            "home": NSHomeDirectory(),
            "applicationSupport": FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ?? "",
            "sessionDirectory": IDESessionFiles.standard.directory.path,
            "isSessionPersistenceEnabled": IDEWorkspace.isSessionPersistenceEnabled,
            "windowID": workspace.windowID.uuidString,
        ]
        if let restore = workspace.lastRecoveryRestore {
            report["restoredIntoTabs"] = restore.restoredIntoTabs.map(\.uuidString)
            report["reopened"] = restore.reopened.map(\.uuidString)
            report["conflicts"] = restore.conflicts
            report["invalid"] = restore.invalid
            report["failed"] = restore.failed.map(\.uuidString)
        }
        if step.delayBeforeEdit > 0 { try? await Task.sleep(for: .seconds(step.delayBeforeEdit)) }
        switch step.phase {
        case "edit":
            await edit(step, in: workspace, report: &report)
        case "editMore":
            await editRestored(step, in: workspace, report: &report)
        default:
            break
        }
        try? await Task.sleep(for: .seconds(step.waitSeconds))
        report["documents"] = await describeDocuments(in: workspace)
        report["accessibility"] = accessibilityPathToText(in: workspace)
        report["notifications"] = workspace.notifications.items.map {
            ["title": $0.title, "detail": $0.detail ?? "", "severity": "\($0.severity)"]
        }
        report["recoveryFailure"] = workspace.recoveryJournal.currentFailure?.localizedDescription ?? NSNull()
        report["sessionFailure"] = IDESessionWriteReporter.shared.currentFailure?.localizedDescription ?? NSNull()
        report["recoveryEntries"] = workspace.recoveryStore?.documentIDs().map(\.uuidString).sorted() ?? []
        report["ready"] = true
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: URL(fileURLWithPath: step.report), options: .atomic)
        }
        // Stays running: the script ends the process (SIGKILL, as a crash would).
    }

    private static func firstWorkspace() async -> IDEWorkspace {
        while true {
            if let workspace = IDEWindowRegistry.shared.workspaces.first { return workspace }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func edit(_ step: Step, in workspace: IDEWorkspace, report: inout [String: Any]) async {
        var opened: [[String: Any]] = []
        for file in step.files {
            let url = URL(fileURLWithPath: file.path)
            await workspace.openDocument(from: url)
            let host = workspace.host(for: workspace.workbench.activePaneID)
            await waitUntil { host.loadedDocumentID != nil && host.textView.documentLength > 0 }
            apply(file.edits, selection: file.selection, to: host.textView)
            let document = workspace.workbench.activePane.selectedDocument
            opened.append([
                "path": file.path,
                "id": document?.id.uuidString ?? "",
                "isFileBacked": document?.isFileBacked ?? false,
                "dirtyAfterTyping": document?.isDirty ?? false,
            ])
        }
        for text in step.untitled {
            workspace.newFile()
            let host = workspace.host(for: workspace.workbench.activePaneID)
            host.textView.insertText(text)
            opened.append([
                "untitled": true,
                "id": workspace.workbench.activePane.selectedDocument?.id.uuidString ?? "",
                "dirtyAfterTyping": workspace.workbench.activePane.selectedDocument?.isDirty ?? false,
            ])
        }
        report["edited"] = opened
    }

    private static func editRestored(_ step: Step, in workspace: IDEWorkspace, report: inout [String: Any]) async {
        guard let edit = step.files.first else { return }
        guard let document = workspace.workbench.allDocuments().first(where: {
            $0.url?.standardizedFileURL.path == URL(fileURLWithPath: edit.path).standardizedFileURL.path
        }), let pane = workspace.workbench.panes.first(where: { $0.documents.contains { $0 === document } }) else {
            report["editMoreError"] = "no restored tab for \(edit.path)"
            return
        }
        workspace.selectTab(document.id, in: pane.id)
        let host = workspace.host(for: pane.id)
        await waitUntil { host.loadedDocumentID == document.id }
        apply(edit.edits, selection: edit.selection, to: host.textView)
        report["editedMore"] = document.id.uuidString
    }

    /// Each edit as typing: select the range, then insert the text.
    private static func apply(_ edits: [Step.Edit], selection: [Int]?, to textView: TextView) {
        for edit in edits {
            textView.selectedRange = NSRange(location: edit.location, length: edit.length)
            textView.insertText(edit.text)
        }
        if let selection, selection.count == 2 {
            textView.selectedRange = NSRange(location: selection[0], length: selection[1])
        }
    }

    private static func describeDocuments(in workspace: IDEWorkspace) async -> [[String: Any]] {
        var described: [[String: Any]] = []
        for document in workspace.workbench.allDocuments() where document.contentKind == .text {
            guard let pane = workspace.workbench.panes.first(where: { $0.documents.contains { $0 === document } }) else { continue }
            workspace.selectTab(document.id, in: pane.id)
            let host = workspace.host(for: pane.id)
            await waitUntil { host.loadedDocumentID == document.id }
            // The tab's caret is applied after the switch; let it land before reading it.
            try? await Task.sleep(for: .milliseconds(400))
            let selection = host.textView.selectedRange
            described.append([
                "id": document.id.uuidString,
                "path": document.url?.path ?? NSNull(),
                "displayName": document.displayName,
                "isDirty": document.isDirty,
                "encoding": document.encoding.id,
                "text": host.textView.text,
                "selection": [selection.location, selection.length],
                "externalChange": "\(workspace.externalChangeState(of: document))",
            ])
        }
        return described
    }

    /// The window's accessibility tree as an assistive app walks it (`accessibilityChildren` from
    /// the window down, in this process), to the first text area: the roles on the way and what the
    /// text area says. Not an AX client: the harness has no Accessibility permission (`AXIsProcessTrusted`
    /// is false here), so this checks what AppKit exposes, not what VoiceOver does with it.
    private static func accessibilityPathToText(in workspace: IDEWorkspace) -> [String: Any] {
        guard let window = workspace.window else { return ["error": "no window"] }
        var visited = 0
        // The `NSAccessibility` protocol methods, which AppKit views, Penumbra's text area and
        // SwiftUI's own elements all answer.
        func attribute(_ element: NSObject, _ name: NSAccessibility.Attribute) -> Any? {
            guard let accessible = element as? NSAccessibilityProtocol else { return nil }
            switch name {
            case .role: return accessible.accessibilityRole()?.rawValue
            case .children: return accessible.accessibilityChildren()
            case .parent: return accessible.accessibilityParent()
            case .value: return accessible.accessibilityValue()
            case .numberOfCharacters: return accessible.accessibilityNumberOfCharacters()
            case .selectedTextRange: return NSValue(range: accessible.accessibilitySelectedTextRange())
            case .description: return accessible.accessibilityLabel()
            case .title: return accessible.accessibilityTitle()
            case .insertionPointLineNumber: return accessible.accessibilityInsertionPointLineNumber()
            case .focused: return accessible.isAccessibilityFocused()
            default: return nil
            }
        }
        func walk(_ element: Any, path: [String]) -> [String: Any]? {
            visited += 1
            guard visited < 20_000, let node = element as? NSObject else { return nil }
            let role = attribute(node, .role) as? String ?? "?"
            let here = path + [role]
            if role == NSAccessibility.Role.textArea.rawValue {
                let value = attribute(node, .value) as? String ?? ""
                let selected = (attribute(node, .selectedTextRange) as? NSValue)?.rangeValue ?? NSRange(location: NSNotFound, length: 0)
                return [
                    "path": here,
                    "label": attribute(node, .description) as? String ?? (attribute(node, .title) as? String ?? ""),
                    "valuePrefix": String(value.prefix(40)),
                    "characters": (attribute(node, .numberOfCharacters) as? Int) ?? -1,
                    "selectedRange": [selected.location, selected.length],
                    "insertionLine": (attribute(node, .insertionPointLineNumber) as? Int) ?? -1,
                    "focused": (attribute(node, .focused) as? Bool) ?? false,
                ]
            }
            for child in attribute(node, .children) as? [Any] ?? [] {
                if let found = walk(child, path: here) { return found }
            }
            return nil
        }
        var roles: [String] = []
        func walkAll(_ element: Any, depth: Int) {
            guard roles.count < 400, depth < 60, let node = element as? NSObject else { return }
            roles.append(String(repeating: " ", count: depth) + (attribute(node, .role) as? String ?? "?"))
            for child in attribute(node, .children) as? [Any] ?? [] { walkAll(child, depth: depth + 1) }
        }
        if let found = walk(window, path: []) { return found }
        walkAll(window, depth: 0)
        // Upward from the editor's own text area: what `accessibilityParent` reports, up to the window.
        var upward: [String] = []
        if let textView = workspace.host(for: workspace.workbench.activePaneID).textView as TextView? {
            upward.append("TextView children: " + (textView.accessibilityChildren() ?? []).map { ($0 as? NSObject).flatMap { attribute($0, .role) as? String } ?? "?" }.joined(separator: ","))
            var element: Any? = textView
            while let node = element as? NSObject, upward.count < 60 {
                upward.append(attribute(node, .role) as? String ?? "?")
                element = attribute(node, .parent)
            }
        }
        return ["error": "no text area in the window's accessibility tree", "visited": visited, "tree": roles, "upwardFromTextArea": upward]
    }

    private static func waitUntil(seconds: Double = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

#endif
