import EditorIntelligence
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The Structure tree is rebuilt only while the Structure tab shows, once typing pauses, and a
/// caret move inside unchanged text reselects a node without building the tree again.
@MainActor
final class IDEStructureRefreshTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private let source = """
    class Alpha {
        void one() {}
        void two() {}
    }
    """

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("structure-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.bootstrap()
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.windowWillClose()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func eventually(_ message: String, seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail(message)
    }

    private func openJavaFile() async throws -> TextView {
        let url = directory.appendingPathComponent("Alpha.java")
        try source.write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        return workspace.host(for: workspace.workbench.activePaneID).textView
    }

    func testAnEditBuildsNothingWhileTheStructureTabIsHidden() async throws {
        let textView = try await openJavaFile()
        workspace.sidebar.isSidebarVisible = false
        XCTAssertFalse(workspace.sidebar.showsStructureSidebar)

        textView.replace(NSRange(location: textView.documentLength, length: 0), withText: "\n// edit")
        workspace.structure.noteEdited()
        try await Task.sleep(nanoseconds: 800_000_000)

        XCTAssertNil(workspace.structure.store.root, "a hidden Structure tab must cost no parse")
    }

    func testShowingTheStructureTabBuildsTheTree() async throws {
        _ = try await openJavaFile()

        workspace.sidebar.showSidebarTab(.structure)

        await eventually("the Structure tree never appeared") { workspace.structure.store.root != nil }
        XCTAssertEqual(workspace.structure.store.root?.title.contains("Alpha"), true)
    }

    func testACaretMoveInsideUnchangedTextReselectsWithoutRebuilding() async throws {
        let textView = try await openJavaFile()
        workspace.sidebar.showSidebarTab(.structure)
        await eventually("the Structure tree never appeared", seconds: 8) { workspace.structure.store.root != nil }
        let rootBefore = workspace.structure.store.root
        let twoOffset = (source as NSString).range(of: "two").location

        textView.selectedRange = NSRange(location: twoOffset + 1, length: 0)
        workspace.structure.noteCaretMoved(in: textView)

        let selected = workspace.structure.store.selectedID.flatMap { workspace.structure.store.node(withID: $0) }
        XCTAssertEqual(selected?.title.contains("two"), true, "selected \(String(describing: selected?.title))")
        XCTAssertEqual(workspace.structure.store.root?.id, rootBefore?.id)
    }

    /// With no tree built yet (the first build is still running, say) every caret move used to start
    /// a rebuild that the next one cancelled; on a large file the tree never arrived. They now wait
    /// for the pause like an edit does.
    func testCaretMovesBeforeAnyTreeIsBuiltStartOneRebuildAfterThePause() async throws {
        let textView = try await openJavaFile()
        workspace.sidebar.isSidebarVisible = true
        workspace.sidebar.selectedSidebarTab = .structure
        XCTAssertNil(workspace.structure.store.root)
        let before = workspace.structure.refreshesStarted

        for step in 0..<60 {
            textView.selectedRange = NSRange(location: step, length: 0)
            workspace.structure.noteCaretMoved(in: textView)
            try await Task.sleep(nanoseconds: 4_000_000)
        }

        XCTAssertEqual(workspace.structure.refreshesStarted - before, 0, "a caret move started a rebuild before the pause")
        await eventually("the tree never appeared after the pause", seconds: 8) { workspace.structure.store.root != nil }
        XCTAssertLessThanOrEqual(workspace.structure.refreshesStarted - before, 1, "more than one rebuild for one pause")
    }

    /// F-16: a language with no dedicated provider (Python — pylsp is down in tests, so the
    /// registry yields nil) falls back to the workspace symbol index, reading through the shared
    /// parser when the index has not landed yet. Either way the tab shows an outline.
    func testALanguageWithoutAProviderFallsBackToTheIndex() async throws {
        XCTAssertNil(workspace.languages.structure(for: "python"), "pylsp must be down in tests")
        let url = directory.appendingPathComponent("tools.py")
        try "def greet(name):\n    return name\n".write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        workspace.sidebar.showSidebarTab(.structure)
        await eventually("no fallback outline for Python", seconds: 10) { workspace.structure.store.root != nil }
        // The generic declaration table also outlines the module root, so `greet` nests under it.
        func titles(_ node: StructureNode) -> [String] {
            [node.title] + node.children.flatMap(titles)
        }
        let shown = workspace.structure.store.root.map(titles) ?? []
        XCTAssertTrue(shown.contains("greet"), "outline shows \(shown)")
    }

    func testAnEditRebuildsTheTreeAfterThePause() async throws {
        let textView = try await openJavaFile()
        workspace.sidebar.showSidebarTab(.structure)
        await eventually("the Structure tree never appeared") { workspace.structure.store.root != nil }

        textView.replace(NSRange(location: (source as NSString).range(of: "}\n}").location + 2, length: 0),
                         withText: "    void three() {}\n")
        workspace.structure.noteEdited()

        await eventually("the new member never showed up", seconds: 8) {
            workspace.structure.store.root?.children.contains { $0.title.contains("three") } == true
        }
    }

    /// The index of the JDK lands while the first outline is being built, and refreshes the gutter
    /// markers. That used to cancel the build, and nothing asked for the outline again.
    func testNewGutterMarkersWhileTheTreeIsBuiltDoNotLoseIt() async throws {
        let methods = (0..<3_000).map { "    int method\($0)(int a) { return a + \($0); }\n" }.joined()
        let url = directory.appendingPathComponent("Big.java")
        try "class Big {\n\(methods)}\n".write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        await eventually("opening never settled", seconds: 60) { !workspace.documentSettle.isPending(for: textView) }

        let before = workspace.structure.refreshesStarted
        workspace.sidebar.showSidebarTab(.structure)
        // A tight wait: the markers have to arrive before the build ends.
        let deadline = Date().addingTimeInterval(60)
        while workspace.structure.refreshesStarted == before, Date() < deadline { await Task.yield() }
        XCTAssertNil(workspace.structure.store.root, "the build ended before the markers were refreshed")
        workspace.javaGutterIconsPreferenceChanged()

        await eventually("the outline was lost", seconds: 60) { workspace.structure.store.root != nil }
    }
}
