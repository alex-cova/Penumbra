import EditorIntelligence
import Penumbra
import XCTest
@testable import Umbra

/// The breadcrumb header and what a click does, over a recording host.
@MainActor
final class IDEStructureControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDEStructureHost {
        var isStructureShowing = false
        var settleDelay: Duration { .zero }
        var statusLanguage = ""
        var dedicatedStructureProvider: (any StructureProviding)? { nil }
        var outlineProvider: any StructureProviding { fatalError("not asked by these tests") }
        var editorDocument: EditorIntelligence.Document? { nil }
        var sourceRootPaths: Set<String> = []
        var projectTree: IDEFileNode? { nil }
        var sidebarReveals: [URL] = []
        var jumps: [NSRange] = []

        func projectNode(atPath path: String) -> IDEFileNode? { nil }
        func openBreadcrumbFile(_ url: URL) {}
        func revealInSidebar(_ url: URL) { sidebarReveals.append(url) }
        func jumpToSymbol(_ range: EditorIntelligence.TextRange) {}
        func jumpToSymbol(_ range: NSRange) { jumps.append(range) }
    }

    private var host: FakeHost!
    private var structure: IDEStructureController!

    override func setUp() async throws {
        host = FakeHost(root: URL(fileURLWithPath: "/tmp/umbra-structure"))
        structure = IDEStructureController(settle: DocumentSettleCoordinator())
        structure.attach(host: host)
    }

    private func document(_ path: String) -> WorkbenchDocument {
        let document = WorkbenchDocument(displayName: URL(fileURLWithPath: path).lastPathComponent)
        document.url = URL(fileURLWithPath: path)
        return document
    }

    func testAFileInTheProjectGetsItsFoldersAsCrumbs() {
        structure.showHeader(for: document("/tmp/umbra-structure/docs/a.txt"))

        XCTAssertEqual(structure.headerContext.pathItems.last?.title, "a.txt")
        XCTAssertTrue(structure.headerContext.pathItems.contains { $0.title == "docs" })

        structure.showHeader(for: nil)
        XCTAssertEqual(structure.headerContext, IDEHeaderContext())
    }

    func testSymbolCrumbsStayWithTheirDocument() {
        let first = document("/tmp/umbra-structure/A.java")
        structure.showHeader(for: first)
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        structure.applySymbolBreadcrumbs([
            BreadcrumbSegment(title: "A", range: EditorIntelligence.TextRange(start: position, end: position)),
        ])

        structure.showHeader(for: first)
        XCTAssertEqual(structure.headerContext.symbolItems.map(\.title), ["A"])

        structure.showHeader(for: document("/tmp/umbra-structure/B.java"))
        XCTAssertTrue(structure.headerContext.symbolItems.isEmpty)
    }

    func testTheDirtyMarkPublishesOnce() {
        let shown = document("/tmp/umbra-structure/A.java")
        structure.showHeader(for: shown)
        shown.isDirty = true

        XCTAssertTrue(structure.publishDirtyMark(of: shown))
        XCTAssertTrue(structure.headerContext.isDirty)
        XCTAssertFalse(structure.publishDirtyMark(of: shown))
    }

    func testAFolderCrumbRevealsItInTheSidebar() {
        let folder = URL(fileURLWithPath: "/tmp/umbra-structure/docs")
        structure.selectBreadcrumb(IDEBreadcrumbItem(id: "folder", title: "docs", target: .folder(folder)))

        XCTAssertEqual(host.sidebarReveals, [folder])
    }
}
