import AppKit
import SwiftUI
import XCTest
@testable import Umbra

/// What makes SwiftUI re-evaluate `IDERootView.body` (F21). The root reads about thirty workspace
/// properties; every one of them that changes during ordinary editing re-diffs the whole window.
/// Counts evaluations (`IDERootViewDiagnostics`) while a real document is typed in, scrolled and
/// navigated in a real (offscreen) window.
///
/// Needs a window server, so it runs only with `UMBRA_UI_TESTS=1`:
/// `UMBRA_UI_TESTS=1 swift test --filter IDERootViewInvalidationTests`
@MainActor
final class IDERootViewInvalidationTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var window: NSWindow!
    private var keeper: IDEWorkspace!

    override func setUp() async throws {
        try await MainActor.run {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["UMBRA_UI_TESTS"] == "1",
                "set UMBRA_UI_TESTS=1 to run tests that need a window server"
            )
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("root-view-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Another window is open, so this workspace starts empty instead of restoring a session.
            keeper = IDEWorkspace()
            IDEWindowRegistry.shared.register(keeper)
            workspace = IDEWorkspace()
            workspace.bootstrap()
            IDEWindowRegistry.shared.register(workspace)
            window = NSWindow(
                contentRect: NSRect(x: -4000, y: -4000, width: 1200, height: 800),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            // The same minimum as `IDEWindowScene`: without it the window's minimum size follows the
            // content and SwiftUI re-sets the window frame on every tick of a resize.
            window.contentView = NSHostingView(rootView: IDERootView().environment(workspace).frame(minWidth: 960, minHeight: 640))
            window.orderFront(nil)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            if let workspace {
                workspace.windowWillClose()
                window?.contentView = nil
                window?.close()
                workspace.teardown()
                IDEWindowRegistry.shared.unregister(workspace)
            }
            if let keeper { IDEWindowRegistry.shared.unregister(keeper) }
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    private func settle(_ seconds: Double = 0.4) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func testFirstExplorerReveal() async throws {
        workspace.showsFirstRunGuide = false
        await workspace.openDocument(from: try write("First.java"))
        let editor = workspace.host(for: workspace.workbench.activePaneID).textView
        await settle(1)
        XCTAssertFalse(workspace.sidebar.showsSidebar)
        let initial = editor.visibleRect.width
        workspace.sidebar.toggleSidebarTab(.explorer)
        await settle(1)
        XCTAssertTrue(workspace.sidebar.showsSidebar)
        XCTAssertLessThanOrEqual(editor.visibleRect.width, initial - workspace.sidebar.sidebarWidth + 1)
    }

    func testFirstHTTPReveal() async throws {
        try await assertFirstPanelReveal(.http) { workspace.sendActiveHTTPRequest() }
    }

    func testFirstHTTPStripeReveal() async throws {
        try await assertFirstPanelReveal(.http) { workspace.bottomTabs.toggleToolWindow(.http) }
    }

    func testFirstProblemsReveal() async throws {
        workspace.openProjectFolder(directory)
        try await assertFirstPanelReveal(.problems) { workspace.bottomTabs.show(.problems) }
    }

    func testFirstRestoredTerminalReveal() async throws {
        // A read-only command tab exercises the restored-tab path without launching a shell.
        let tab = IDETerminalTab(id: UUID(), title: "Command", workingDirectory: directory, agentCommandID: UUID())
        workspace.bottomPanel.tabs = [tab]
        workspace.bottomPanel.selectedTabID = tab.id
        try await assertFirstPanelReveal(.terminal) { workspace.bottomTabs.toggleToolWindow(.terminal) }
    }

    func testFirstDockerReveal() async throws {
        try await assertFirstPanelReveal(.docker) { workspace.bottomTabs.toggleToolWindow(.docker) }
    }

    private func assertFirstPanelReveal(_ tab: IDEBottomPanelTab, reveal: () -> Void) async throws {
        workspace.showsFirstRunGuide = false
        let url = directory.appendingPathComponent("request.http")
        // Fail template resolution locally so the send never needs a network connection.
        try "GET {{missing}}".write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        let editor = workspace.host(for: workspace.workbench.activePaneID).textView
        await settle(1)
        let initial = editor.visibleRect.height
        XCTAssertFalse(workspace.bottomPanel.isVisible)
        reveal()
        await settle(1)
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        XCTAssertEqual(workspace.bottomPanel.selectedTab, tab)
        XCTAssertLessThanOrEqual(editor.visibleRect.height, initial - workspace.bottomPanel.height + 1)
        let content = try XCTUnwrap(window.contentView)
        let inset = workspace.bottomPanel.height / 2
        let point = NSPoint(x: content.bounds.midX, y: content.isFlipped ? content.bounds.height - inset : inset)
        let hit = content.hitTest(content.convert(point, to: content.superview))
        XCTAssertNotNil(hit)
        XCTAssertFalse(hit?.isDescendant(of: editor) == true)
        if tab == .http {
            XCTAssertTrue(hit is IDEHTTPResponseTextView, "Hit \(String(describing: hit))")
        }
        workspace.bottomTabs.toggleToolWindow(tab)
        await settle(1)
        XCTAssertFalse(workspace.bottomPanel.isVisible)
        XCTAssertEqual(editor.visibleRect.height, initial, accuracy: 1)
        workspace.bottomTabs.toggleToolWindow(tab)
        await settle(1)
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(tab))
        XCTAssertLessThanOrEqual(editor.visibleRect.height, initial - workspace.bottomPanel.height + 1)
    }

    func testDockedAgentResizesWithOnlyAFolderOpen() async throws {
        let opensAsPage = workspace.agent.settings.opensAsPage
        defer { workspace.agent.settings.opensAsPage = opensAsPage }
        workspace.agent.settings.opensAsPage = false
        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        window.contentView?.layoutSubtreeIfNeeded()
        await settle()
        workspace.agentEntry.togglePanel()
        window.contentView?.layoutSubtreeIfNeeded()
        await settle()

        XCTAssertFalse(workspace.hasOpenDocuments)
        XCTAssertTrue(workspace.agent.isPanelVisible)
        let initialWidth = workspace.agentPanelWidth
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let gap = IDEAppearance.Spacing.panelGap
        // Grab the inside edge of the card, just beyond the gap between panels.
        let seam = content.convert(
            NSPoint(x: content.bounds.maxX - initialWidth - gap + 2, y: content.bounds.midY),
            to: nil
        )
        let distance = 120.0
        for (type, offset) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, -distance), (.leftMouseUp, -distance)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: seam.x + offset, y: seam.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
        await settle()

        XCTAssertEqual(workspace.agentPanelWidth, initialWidth + distance, accuracy: 1)
    }

    func testSidePanelCannotBeDraggedPastTheWindow() async throws {
        let opensAsPage = workspace.agent.settings.opensAsPage
        defer { workspace.agent.settings.opensAsPage = opensAsPage }
        workspace.agent.settings.opensAsPage = false
        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        window.contentView?.layoutSubtreeIfNeeded()
        await settle()
        workspace.agentEntry.togglePanel()
        workspace.sidebar.isSidebarVisible = true
        window.contentView?.layoutSubtreeIfNeeded()
        await settle()

        XCTAssertTrue(workspace.sidebar.showsSidebar)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let gap = IDEAppearance.Spacing.panelGap
        let seam = content.convert(
            NSPoint(x: content.bounds.maxX - workspace.agentPanelWidth - gap + 2, y: content.bounds.midY),
            to: nil
        )
        let distance = 2_000.0
        for (type, offset) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, -distance), (.leftMouseUp, -distance)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: seam.x + offset, y: seam.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
        await settle()

        // Outer gaps, the sidebar's handle and the agent's gap, plus the editor's minimum.
        let limit = content.bounds.width - 4 * gap
            - workspace.sidebar.sidebarWidth - IDEAppearance.Spacing.editorMinLength
        XCTAssertEqual(workspace.agentPanelWidth, limit, accuracy: 1)

        // A smaller window draws the panel narrower without forgetting its width, so its edge
        // is 200 pt further right and a drag starts from there.
        window.setContentSize(NSSize(width: content.bounds.width - 200, height: content.bounds.height))
        content.layoutSubtreeIfNeeded()
        await settle()
        window.displayIfNeeded()
        XCTAssertEqual(workspace.agentPanelWidth, limit, accuracy: 1)
        let drawn = limit - 200
        let narrowSeam = content.convert(
            NSPoint(x: content.bounds.maxX - drawn - gap + 2, y: content.bounds.midY),
            to: nil
        )
        for (type, offset) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, 100.0), (.leftMouseUp, 100.0)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: narrowSeam.x + offset, y: narrowSeam.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
        await settle()
        XCTAssertEqual(workspace.agentPanelWidth, drawn - 100, accuracy: 1)
    }

    private func write(_ name: String, lines: Int = 3_000) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let text = (0..<lines).map { "    int value\($0) = \($0); // line \($0)" }.joined(separator: "\n")
        try ("class C {\n" + text + "\n}\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static let watched = [
        "IDERootView", "IDEToolbarPanel", "IDELeftSidebar", "IDEEditorLayoutNode", "IDEStatusBarPanel",
        "IDETerminalPanel", "IDEStatusToast", "IDEStatusPositionLabel",
    ]

    /// Body evaluations of every watched view while `work` runs.
    private func evaluations(_ label: String, _ work: () async -> Void) async -> [String: Int] {
        await settle()
        let before = IDEBodyDiagnostics.counts
        await work()
        await settle()
        var deltas: [String: Int] = [:]
        for name in Self.watched { deltas[name] = IDEBodyDiagnostics.count(name) - (before[name] ?? 0) }
        print("ROOTBODY \(label): " + Self.watched.map { "\($0)=\(deltas[$0] ?? 0)" }.joined(separator: " "))
        return deltas
    }

    /// While the user edits, only the position text follows the caret: nothing else is re-evaluated,
    /// and it is re-evaluated at most once per event.
    private func assertOnlyThePositionLabelMoves(
        _ deltas: [String: Int], events: Int, _ what: String, allowFirstEditChrome: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for (view, count) in deltas where view != "IDEStatusPositionLabel" {
            // The first edit marks the document modified, which the toolbar and the breadcrumb show.
            let allowed = allowFirstEditChrome && (view == "IDEToolbarPanel" || view == "IDEStatusBarPanel") ? 1 : 0
            XCTAssertLessThanOrEqual(count, allowed, "\(what): \(view) was re-evaluated \(count) times", file: file, line: line)
        }
        XCTAssertLessThanOrEqual(deltas["IDEStatusPositionLabel"] ?? 0, events + 1, "\(what): the label more than once per event", file: file, line: line)
    }

    func testEditingDoesNotReEvaluateTheRootView() async throws {
        let first = try write("First.java")
        await workspace.openDocument(from: first)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await settle(1.0)
        let textView = host.textView

        let typing = await evaluations("typing 40 characters") {
            for _ in 0..<40 { textView.insertText("x"); await Task.yield() }
        }
        assertOnlyThePositionLabelMoves(typing, events: 40, "typing", allowFirstEditChrome: true)
        XCTAssertGreaterThanOrEqual(typing["IDEStatusPositionLabel"] ?? 0, 40, "the position text follows every keystroke")

        var expectedColumn = 0
        let caret = await evaluations("moving the caret 40 times") {
            for index in 0..<40 {
                textView.selectedRange = NSRange(location: 200 + index * 37, length: 0)
                await Task.yield()
            }
            expectedColumn = workspace.statusColumn
        }
        assertOnlyThePositionLabelMoves(caret, events: 40, "caret moves")
        XCTAssertGreaterThanOrEqual(caret["IDEStatusPositionLabel"] ?? 0, 30, "the position text follows the caret")
        XCTAssertEqual(workspace.position.column, expectedColumn)
        XCTAssertEqual(workspace.statusColumn, workspace.position.column, "the forwarding properties read the same state")

        let scrolling = await evaluations("scrolling 60 steps") {
            for step in 0..<60 {
                textView.contentOffset = CGPoint(x: 0, y: CGFloat(step) * 120)
                textView.layoutIfNeeded()
                await Task.yield()
            }
        }
        assertOnlyThePositionLabelMoves(scrolling, events: 0, "scrolling")

        let enter = await evaluations("Enter 20 times") {
            for _ in 0..<20 { textView.insertText("\n"); await Task.yield() }
        }
        assertOnlyThePositionLabelMoves(enter, events: 20, "Enter")

        let selecting = await evaluations("selecting 20 ranges") {
            for index in 0..<20 {
                textView.selectedRange = NSRange(location: 300 + index * 53, length: 17)
                await Task.yield()
            }
        }
        assertOnlyThePositionLabelMoves(selecting, events: 20, "selections")
        XCTAssertEqual(workspace.position.selectionLength, 17)
    }

    /// Build output belongs to the console alone: the panel that holds it (with the shells, Problems and
    /// History) and the tab strip are not evaluated for a line.
    func testBuildOutputDoesNotReEvaluateTheBottomPanel() async throws {
        let syncs = IDEPreferences.shared.javaGradleAutoSync
        IDEPreferences.shared.javaGradleAutoSync = false
        defer { IDEPreferences.shared.javaGradleAutoSync = syncs }
        try "plugins { id 'java' }".write(
            to: directory.appendingPathComponent("build.gradle"), atomically: true, encoding: .utf8)
        workspace.projectSystems.projectDidChange(root: directory)
        try XCTSkipUnless(workspace.gradle.isActive, "the folder was not recognized as a Gradle project")
        workspace.gradle.appendConsoleNote("first")
        workspace.bottomTabs.show(.gradle)
        await settle(1)

        let views = ["IDETerminalPanel", "IDETerminalTabsBar", "IDERootView"]
        let before = IDEBodyDiagnostics.counts
        let contentBefore = IDEBodyDiagnostics.count("IDEBottomTabContributionView")
        for index in 0..<40 {
            workspace.gradle.appendConsoleNote("line \(index)")
            try? await Task.sleep(for: .milliseconds(20))
        }
        await settle()
        for view in views {
            XCTAssertLessThanOrEqual(
                IDEBodyDiagnostics.count(view) - (before[view] ?? 0), 1, "\(view) follows the build output")
        }
        XCTAssertGreaterThan(IDEBodyDiagnostics.count("IDEBottomTabContributionView"), contentBefore, "the console must still follow it")
    }

    /// Baseline for the events that legitimately change the chrome, to see what each costs.
    func testStructuralChangesAndWhatTheyCost() async throws {
        let first = try write("First.java", lines: 200)
        let second = try write("Second.java", lines: 200)
        await workspace.openDocument(from: first)
        await settle(1.0)
        var epoch = workspace.editorHosts.layoutEpoch
        _ = await evaluations("opening a second tab") { await workspace.openDocument(from: second) }
        print("EPOCH opening a second tab bumped layoutEpoch by \(workspace.editorHosts.layoutEpoch - epoch)")
        epoch = workspace.editorHosts.layoutEpoch
        _ = await evaluations("switching back to the first tab") { await workspace.openDocument(from: first) }
        print("EPOCH switching back bumped layoutEpoch by \(workspace.editorHosts.layoutEpoch - epoch)")
        // The common way to change tab is a click, which does not rebuild the layout.
        let pane = workspace.workbench.activePane
        let firstTab = try XCTUnwrap(pane.documents.first { $0.url?.standardizedFileURL == first.standardizedFileURL })
        let secondTab = try XCTUnwrap(pane.documents.first { $0.url?.standardizedFileURL == second.standardizedFileURL })
        let epochBeforeClicks = workspace.editorHosts.layoutEpoch
        let clicks = await evaluations("clicking between two tabs 6 times") {
            for index in 0..<6 {
                workspace.selectTab(index % 2 == 0 ? firstTab.id : secondTab.id)
                await Task.yield()
            }
        }
        print("EPOCH clicking tabs bumped layoutEpoch by \(workspace.editorHosts.layoutEpoch - epochBeforeClicks)")
        XCTAssertEqual(workspace.editorHosts.layoutEpoch, epochBeforeClicks, "a tab click does not rebuild the layout")
        XCTAssertEqual(clicks["IDERootView"], 0, "a tab click does not re-evaluate the root")
        XCTAssertEqual(clicks["IDEEditorLayoutNode"], 0, "or the editor layout")
        _ = await evaluations("toggling the sidebar") { workspace.sidebar.isSidebarVisible.toggle() }
        _ = await evaluations("toggling the bottom terminal") { workspace.bottomPanel.isVisible.toggle() }
    }

    /// A live window resize: every tick is a synchronous layout of the whole window. Prints the body
    /// evaluations per watched view and the main-thread time per tick (`RESIZECOST`).
    func testLiveResizeCost() async throws {
        let file = try write("Resize.java", lines: 3_000)
        await workspace.openDocument(from: file)
        await settle(1.5)
        let ticks = Int(ProcessInfo.processInfo.environment["RESIZE_TICKS"] ?? "") ?? 60
        var tickTimes: [Double] = []
        let deltas = await evaluations("live resize, \(ticks) ticks") {
            let origin = window.frame.origin
            for tick in 0..<ticks {
                let width = 1200 + Double(tick % 2 == 0 ? tick : -tick) * 3
                let start = DispatchTime.now().uptimeNanoseconds
                window.setFrame(NSRect(x: origin.x, y: origin.y, width: width, height: 800), display: true)
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                tickTimes.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                await Task.yield()
            }
        }
        let sorted = tickTimes.sorted()
        print(String(
            format: "RESIZECOST ticks=%d median=%.2fms p90=%.2fms max=%.2fms",
            ticks, sorted[ticks / 2], sorted[ticks * 9 / 10], sorted.last ?? 0
        ))
        XCTAssertEqual(deltas["IDEStatusPositionLabel"] ?? 0, 0, "a resize does not move the caret")
        XCTAssertEqual(deltas["IDERootView"] ?? 0, 0, "a resize that leaves the side panels fitting does not re-render the shell")
        var toggle: [Double] = []
        for _ in 0..<6 {
            let start = DispatchTime.now().uptimeNanoseconds
            workspace.sidebar.isSidebarVisible.toggle()
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            toggle.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            await settle(0.2)
        }
        print("RESIZECOST sidebar toggles ms: " + toggle.map { String(format: "%.2f", $0) }.joined(separator: " "))
    }

    /// Showing and hiding the left sidebar in a project of 600 files with one editor open: the
    /// main-thread time of each, separately (`SIDEBARCOST`). `SIDEBAR_TOGGLES` repeats it for
    /// profiling.
    func testSidebarToggleCost() async throws {
        for folder in 0..<20 {
            let sub = directory.appendingPathComponent("src/package\(folder)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            for file in 0..<30 {
                try Data().write(to: sub.appendingPathComponent("SomeReasonablyNamedClass\(file).java"))
            }
        }
        workspace.openProjectFolder(directory)
        let file = try write("Main.java", lines: 2_000)
        await workspace.openDocument(from: file)
        workspace.project.expandAll()
        await settle(1.5)
        XCTAssertTrue(workspace.sidebar.showsSidebar)
        let toggles = Int(ProcessInfo.processInfo.environment["SIDEBAR_TOGGLES"] ?? "") ?? 12
        var show: [Double] = []
        var hide: [Double] = []
        for _ in 0..<toggles {
            for _ in 0..<2 {
                let showing = !workspace.sidebar.isSidebarVisible
                let start = DispatchTime.now().uptimeNanoseconds
                workspace.sidebar.isSidebarVisible.toggle()
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                if showing { show.append(ms) } else { hide.append(ms) }
                await settle(0.05)
            }
        }
        func summary(_ times: [Double]) -> String {
            let sorted = times.sorted()
            return String(format: "median=%.2fms p90=%.2fms max=%.2fms",
                          sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last ?? 0)
        }
        print("SIDEBARCOST show " + summary(show))
        print("SIDEBARCOST hide " + summary(hide))
    }

    /// Chrome follows a new colour scheme because its tokens are read from the observable
    /// `IDEThemeStore`, with no epoch counter and no `.id` to bump.
    func testChangingTheColourSchemeRepaintsTheChromeThroughObservation() async throws {
        let store = IDEThemeStore.shared
        let original = store.scheme
        defer { store.setScheme(original) }
        let other = original.id == IDEUmbraLightUIColorScheme.shared.id
            ? IDEUmbraUIColorScheme.shared : IDEUmbraLightUIColorScheme.shared
        await workspace.openDocument(from: try write("Scheme.java", lines: 200))
        await settle(1.0)

        let changed = await evaluations("switching the colour scheme") { store.setScheme(other) }

        // The toolbar's own body does not read a token (its buttons and labels are views that do), so
        // it is the root, which paints the window, and the status bar that are re-evaluated.
        XCTAssertGreaterThanOrEqual(changed["IDERootView"] ?? 0, 1, "the window repaints")
        XCTAssertGreaterThanOrEqual(changed["IDEStatusBarPanel"] ?? 0, 1, "so does the status bar")
        XCTAssertEqual(changed["IDEEditorLayoutNode"], 0, "the editor layout is not rebuilt for it")
    }
}
