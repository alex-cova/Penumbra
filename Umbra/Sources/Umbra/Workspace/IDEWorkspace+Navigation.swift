import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import SwiftIntelligence

/// Going to a place: locations, problems, symbols, build messages and test results.
extension IDEWorkspace {

    /// Opens a Go to Definition target. A file already open is focused without reloading it, so a
    /// dirty buffer keeps the user's edits. JDK and dependency sources extracted into the index
    /// cache are ordinary files the read-only check in ``applyState`` then locks.
    @discardableResult
    func openNavigationLocation(_ location: Location) -> Bool {
        switch location.target {
        case .source:
            break
        case .directory:
            if let url = location.url { revealInExplorer(url) }
            return true
        case .package(let name):
            showLibraryPackage(name)
            return true
        case let .databaseRelation(name, column):
            openDatabaseDeclaration(name: name, column: column, documentID: location.documentID)
            return true
        }
        let current = host(for: workbench.activePaneID)
        current.textView.recordNavigationCheckpoint()
        let nsRange = NSRange(
            location: location.range.start.utf16Offset,
            length: max(0, location.range.end.utf16Offset - location.range.start.utf16Offset)
        )
        if let url = location.url,
           url.standardizedFileURL.path != current.textView.documentURL?.standardizedFileURL.path {
            if let (pane, document) = paneAndDocument(matching: url) {
                document.selectedRange = nsRange
                // Through `selectTab`, so the tab strip and the active pane follow the jump.
                selectTab(document.id, in: pane.id)
                reveal(nsRange, of: document.id, in: host(for: pane.id))
                return true
            }
            Task { await openDocument(from: url, selecting: nsRange) }
            return true
        }
        current.textView.selectedRange = nsRange
        current.textView.scrollRangeToCenter(nsRange)
        _ = current.textView.focusTextInput()
        return true
    }

    /// Opens the file behind a Problems row with the problem selected. The range comes from the
    /// diagnostic's line and column resolved against the file's text, not its `utf16Offset`, which
    /// providers don't all fill in as an absolute offset.
    func openProblem(_ row: ProblemRow) {
        let text = openBufferText(for: row.url)
            ?? (try? String(contentsOf: row.url, encoding: .utf8))
            ?? ""
        let nsRange = ProblemLocator.nsRange(for: row.diagnostic.range, in: text)
        let rangeStart = row.diagnostic.range.start
        let rangeEnd = row.diagnostic.range.end
        let start = TextPosition(line: rangeStart.line, column: rangeStart.column, utf16Offset: nsRange.location)
        let end = TextPosition(line: rangeEnd.line, column: rangeEnd.column, utf16Offset: nsRange.location + nsRange.length)
        let document = workbench.allDocuments().first { $0.url?.standardizedFileURL == row.url.standardizedFileURL }
        _ = openNavigationLocation(Location(
            documentID: document?.documentID ?? DocumentID(),
            url: row.url,
            range: EditorIntelligence.TextRange(start: start, end: end),
            displayName: row.url.lastPathComponent
        ))
    }

    /// Jumps to the next (or previous) error or warning after the caret, across files, wrapping
    /// around (F2 / ⇧F2 in the IntelliJ keymap). It walks the same list the Problems tab shows.
    func goToProblem(forward: Bool) {
        let host = host(for: workbench.activePane.id)
        let textView = host.textView
        let location = textView.textLocation(at: textView.selectedRange.location)
        let position = ProblemNavigator.Position(
            url: workbench.activePane.selectedDocument?.url?.standardizedFileURL,
            line: location?.lineNumber ?? 0,
            column: location?.column ?? 0
        )
        let severities = ProblemNavigator.severities(for: preferences.nextErrorScope, in: problems.files)
        guard let row = ProblemNavigator.step(from: position, forward: forward, in: problems.files, severities: severities) else {
            host.intelligenceController?.showHint(problems.errorCount + problems.warningCount == 0
                                                  ? "No problems" : "No more problems")
            return
        }
        openProblem(row)
    }

    /// A file's directory relative to the open project (or abbreviated home) for compact display.
    func displayDirectory(of url: URL) -> String {
        let directory = url.deletingLastPathComponent().standardizedFileURL.path
        if let root = project.rootURL?.standardizedFileURL.path, directory.hasPrefix(root) {
            let relative = String(directory.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return relative.isEmpty ? "" : relative
        }
        return (directory as NSString).abbreviatingWithTildeInPath
    }

    func presentNavigationChoices(_ locations: [Location], kind: NavigationKind = .definition) {
        if kind == .references, locations.contains(where: { $0.usage != nil }) {
            usages.show(locations)
            bottomTabs.show(.usages)
            return
        }
        guard let paletteController = palette.current else {
            if let first = locations.first {
                _ = openNavigationLocation(first)
            }
            return
        }
        var items = locations.map { location -> (title: String, subtitle: String?) in
            // The file with its folder, so two classes named alike in different packages are told apart.
            let subtitle = location.target != .source ? nil : location.url.map { url in
                let folder = url.deletingLastPathComponent().lastPathComponent
                return folder.isEmpty ? url.lastPathComponent : "\(folder)/\(url.lastPathComponent)"
            }
            return (location.displayName, subtitle)
        }
        // Several files to go through: one more row opens them all in a multibuffer. Usages have
        // their own button for it.
        let offersMultiBuffer = kind != .references && Self.canOpenInMultiBuffer(locations)
        if offersMultiBuffer {
            items.append((title: "Open All \(locations.count) in a Multibuffer", subtitle: nil))
        }
        paletteController.presentList(title: Self.navigationChoicesTitle(for: kind), items: items) { [weak self] index in
            guard let self else {
                return
            }
            if offersMultiBuffer, index == locations.count {
                self.openNavigationChoicesInMultiBuffer(locations, title: Self.multiBufferTitle(for: kind))
                return
            }
            guard locations.indices.contains(index) else {
                return
            }
            _ = self.openNavigationLocation(locations[index])
        }
    }

    private static func multiBufferTitle(for kind: NavigationKind) -> String {
        switch kind {
        case .definition: "Definitions"
        case .implementation: "Implementations"
        case .superMethod: "Super Methods"
        case .typeDefinition: "Type Declarations"
        case .siblings: "Siblings"
        case .references: "Usages"
        }
    }

    private static func navigationChoicesTitle(for kind: NavigationKind) -> String {
        switch kind {
        case .definition:
            return "Go to Definition"
        case .implementation:
            return "Go to Implementation"
        case .superMethod:
            return "Go to Super Method"
        case .typeDefinition:
            return "Go to Type Declaration"
        case .siblings:
            return "Show Siblings"
        case .references:
            return "Find Usages"
        }
    }

    /// Selects and centers `range` in `document` once `host` shows it: now when it is loaded,
    /// otherwise when its text is applied.
    func reveal(_ range: NSRange, of documentID: UUID, in host: IDEEditorPaneHost) {
        guard host.loadedDocumentID == documentID else {
            host.pendingReveal = (documentID, range)
            return
        }
        host.pendingReveal = nil
        host.textView.selectedRange = range
        host.textView.scrollRangeToCenter(range)
        _ = host.textView.focusTextInput()
    }

    /// The tab showing `url`, in the active pane first so a jump stays in the pane it started from.
    func paneAndDocument(matching url: URL) -> (EditorPane, WorkbenchDocument)? {
        let path = url.standardizedFileURL.path
        let panes = workbench.panes.sorted { lhs, _ in lhs.id == workbench.activePaneID }
        for pane in panes {
            if let document = pane.documents.first(where: { $0.url?.standardizedFileURL.path == path }) {
                return (pane, document)
            }
        }
        return nil
    }

    /// Focuses a file that is already open, without reloading it, so a dirty buffer keeps the
    /// user's edits. Selects `range` when given. Returns false when no tab shows `url`.
    @discardableResult
    func focusOpenDocument(_ url: URL, selecting range: NSRange?) -> Bool {
        guard let (pane, document) = paneAndDocument(matching: url) else {
            return false
        }
        if let range { document.selectedRange = range }
        let alreadyVisible = pane.id == workbench.activePaneID && pane.selectedDocumentID == document.id
        if alreadyVisible {
            agent.dismissPage()
            mode.leaveTerminalModeForEditor()
            mode.leaveGitModeForEditor()
            showsWelcome = false
        } else {
            selectTab(document.id, in: pane.id)
        }
        if let range {
            reveal(range, of: document.id, in: host(for: pane.id))
        } else if alreadyVisible {
            focusActiveEditor()
        }
        return true
    }

    /// Opens a member found by project-wide Go to Symbol. The index holds no positions, so the file
    /// as it is now (the editor's text when it is open) is searched by owner, name and parameter
    /// types; a member that has since gone opens its class instead.
    func openJavaMember(_ member: JavaMemberMatch, inRightSplit: Bool) {
        let live = openBufferText(for: member.url)
        Task {
            let range = await Task.detached { Self.memberSelection(member, liveText: live) }.value
            await openDocument(from: member.url, selecting: range, inRightSplit: inRightSplit)
        }
    }

    nonisolated private static func memberSelection(_ member: JavaMemberMatch, liveText: String?) -> NSRange? {
        guard let source = liveText ?? (try? String(contentsOf: member.url, encoding: .utf8)),
              let bytes = JavaMemberLocator.nameRange(of: member, in: source) else { return nil }
        let utf8 = Array(source.utf8)
        guard bytes.upperBound <= utf8.count else {
            return nil
        }
        // swiftlint:disable:next optional_data_string_conversion
        let location = String(decoding: utf8[..<bytes.lowerBound], as: UTF8.self).utf16.count
        // swiftlint:disable:next optional_data_string_conversion
        let length = String(decoding: utf8[bytes], as: UTF8.self).utf16.count
        return NSRange(location: location, length: length)
    }

    /// Opens a declaration the TypeScript index reported, selecting its name. The byte range is UTF-8.
    func openIndexedDeclaration(in url: URL, utf8NameRange: Range<Int>, inRightSplit: Bool) {
        openClassDeclaration(in: url, utf8NameRange: utf8NameRange, inRightSplit: inRightSplit)
    }

    /// Opens `url` with the caret at a place a language server named: a zero-based line and a UTF-16
    /// offset in it, as `workspace/symbol` reports them.
    func openServerSymbol(in url: URL, line: Int, character: Int, inRightSplit: Bool) {
        Task {
            let range = await Task.detached { Self.utf16Range(ofLine: line + 1, column: character + 1, in: url) }.value
            await openDocument(from: url, selecting: range, inRightSplit: inRightSplit)
        }
    }

    func openClassDeclaration(in url: URL, utf8NameRange: Range<Int>, inRightSplit: Bool) {
        Task {
            let range = await Task.detached { Self.utf16Range(fromUTF8: utf8NameRange, in: url) }.value
            await openDocument(from: url, selecting: range, inRightSplit: inRightSplit)
        }
    }

    nonisolated private static func utf16Range(fromUTF8 range: Range<Int>, in url: URL) -> NSRange? {
        guard let data = try? Data(contentsOf: url), range.upperBound <= data.count else {
            return nil
        }
        // swiftlint:disable:next optional_data_string_conversion
        let location = String(decoding: data.prefix(range.lowerBound), as: UTF8.self).utf16.count
        // swiftlint:disable:next optional_data_string_conversion
        let length = String(decoding: data[range], as: UTF8.self).utf16.count
        return NSRange(location: location, length: length)
    }

    /// An empty range at a 1-based line and column, clamped to the file's last line and to the
    /// line's end; `nil` when the file can't be read as text.
    nonisolated static func utf16Range(ofLine line: Int, column: Int, in url: URL) -> NSRange? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        // swiftlint:disable:next optional_data_string_conversion
        return utf16Range(ofLine: line, column: column, in: String(decoding: data, as: UTF8.self))
    }

    /// An empty range at a 1-based line and column of `text`, clamped to the last line and to that
    /// line's end. A line past the end lands on the last line.
    nonisolated static func utf16Range(ofLine line: Int, column: Int, in text: String) -> NSRange {
        let text = text as NSString
        var lineStart = 0
        var currentLine = 1
        while currentLine < line {
            let lineRange = text.lineRange(for: NSRange(location: lineStart, length: 0))
            let next = NSMaxRange(lineRange)
            guard next < text.length, next > lineStart else { break }
            lineStart = next
            currentLine += 1
        }
        var contentEnd = 0
        text.getLineStart(nil, end: nil, contentsEnd: &contentEnd, for: NSRange(location: lineStart, length: 0))
        let location = min(lineStart + max(column - 1, 0), contentEnd)
        return NSRange(location: location, length: 0)
    }

    func openTestResult(_ result: IDETestCaseResult) {
        guard let file = result.sourceFile else {
            return
        }
        Task {
            await openDocument(from: file)
            if let line = result.line {
                host(for: workbench.activePaneID).textView.goToLine(line - 1, select: .beginning)
            }
        }
    }

    /// A project-level Problems row was clicked: the test summary shows the results, a message
    /// with a file opens it at its line.
    func openBuildMessage(_ message: GradleProblem) {
        if message.kind == .testFailures { problems.onShowTestResults?() }
        guard let url = message.file else {
            return
        }
        let position = TextPosition(line: max(0, (message.line ?? 1) - 1), column: 0, utf16Offset: 0)
        let document = workbench.allDocuments().first { $0.url?.standardizedFileURL == url.standardizedFileURL }
        _ = openNavigationLocation(Location(
            documentID: document?.documentID ?? DocumentID(),
            url: url,
            range: EditorIntelligence.TextRange(start: position, end: position),
            displayName: url.lastPathComponent
        ))
    }

    func openHistoryEntry(_ entry: NavigationEntry) -> Bool {
        guard let documentID = entry.documentID,
              let pane = workbench.panes.first(where: { $0.documents.contains { $0.id == documentID } }) else {
            return false
        }
        let host = host(for: pane.id)
        workbench.activatePane(pane.id)
        pane.selectDocument(documentID)
        showDocument(in: pane, host: host)
        refreshPresentation()
        guard pane.selectedDocument?.contentKind == .text else {
            if pane.selectedDocument?.contentKind == .image {
                host.imageViewerController.focusForInteraction()
            } else if pane.selectedDocument?.contentKind == .diagram {
                host.diagramViewer.focus()
            } else if pane.selectedDocument?.contentKind == .profile {
                host.profileViewer.focus()
            } else if pane.selectedDocument?.contentKind == .heapDump {
                host.heapDumpViewer.focus()
            } else if pane.selectedDocument?.contentKind == .binary {
                host.hexViewer.focus()
            } else if pane.selectedDocument?.contentKind == .multiBuffer {
                host.multiBufferViewer.focus()
            } else {
                host.diffViewer.focus()
            }
            return true
        }
        if let location = host.textView.location(at: entry.location) {
            host.textView.selectedRange = NSRange(location: location, length: 0)
            host.textView.scrollRangeToVisible(NSRange(location: location, length: 0))
        }
        _ = host.textView.focusTextInput()
        return true
    }
}
