import EditorIntelligence
import Penumbra
import XCTest
@testable import Umbra

/// Where results go, over a real `EditorWorkbench` and `IDEProblemsStore` and a recording host.
@MainActor
final class IDEDiagnosticsControllerTests: XCTestCase {
    private final class FakeHost: IDEDiagnosticsHost {
        var serviceDocuments: [EditorIntelligence.Document] = []
        var editorURLs: [UUID: URL] = [:]
        var refreshed: [UUID] = []
        var compiled: [[String]] = []
        var swiftRestarts: [Int] = []

        func editorDocumentURL(inPane paneID: UUID) -> URL? { editorURLs[paneID] }
        func refreshDiagnostics(inPane paneID: UUID) { refreshed.append(paneID) }
        func resolutionStatus(for url: URL) async -> IDEResolutionStatus { .complete }
        func isInspectionResultFresh(_ document: EditorIntelligence.Document) async -> Bool { true }
        func isCompilerResultFresh(_ document: EditorIntelligence.Document) async -> Bool { true }
        func publishBuildDiagnostics(texts: [URL: String], diagnostics: [URL: [Diagnostic]], source: String) async {}
        func clearPublishedBuildDiagnostics() async {}
        func compileNow(_ documents: [EditorIntelligence.Document]) { compiled.append(documents.map(\.displayName)) }
        func restartSwiftIndexInspections(_ documents: [EditorIntelligence.Document]) { swiftRestarts.append(documents.count) }
    }

    private var workbench: EditorWorkbench!
    private var host: FakeHost!
    private var diagnostics: IDEDiagnosticsController!
    private let shown = URL(fileURLWithPath: "/tmp/umbra-diagnostics/A.java")

    override func setUp() async throws {
        workbench = EditorWorkbench()
        let document = WorkbenchDocument(displayName: "A.java")
        document.url = shown
        workbench.openDocument(document)
        host = FakeHost()
        diagnostics = IDEDiagnosticsController(workbench: workbench, problems: IDEProblemsStore())
        diagnostics.attach(host: host)
    }

    private func document(_ name: String, language: String) -> EditorIntelligence.Document {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return EditorIntelligence.Document(
            url: URL(fileURLWithPath: "/tmp/umbra-diagnostics/\(name)"), displayName: name,
            contentSnapshot: TextSnapshot(version: 0, text: ""),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: language
        )
    }

    func testACompileRefreshesTheActivePaneOnlyWhenItShowsTheFile() {
        diagnostics.applyCompilerDiagnostics([], for: URL(fileURLWithPath: "/tmp/umbra-diagnostics/B.java"))
        XCTAssertTrue(host.refreshed.isEmpty)

        diagnostics.applyCompilerDiagnostics([], for: shown)
        XCTAssertEqual(host.refreshed, [workbench.activePaneID])
    }

    func testOpenDocumentsPutTheActiveOneFirst() {
        host.serviceDocuments = [document("B.java", language: "java"), document("A.java", language: "java"),
                                 document("C.swift", language: "swift")]

        XCTAssertEqual(diagnostics.openJavaDocuments().map(\.displayName), ["A.java", "B.java"])
        XCTAssertEqual(diagnostics.openSwiftDocuments().map(\.displayName), ["C.swift"])
    }

    func testSwiftSettingsRepaintOnlyWhenASwiftFileIsOpen() {
        diagnostics.swiftInspectionPreferencesChanged()
        XCTAssertEqual(host.swiftRestarts, [0])
        XCTAssertTrue(host.refreshed.isEmpty)

        host.serviceDocuments = [document("C.swift", language: "swift")]
        diagnostics.swiftInspectionPreferencesChanged()
        XCTAssertEqual(host.swiftRestarts, [0, 1])
        XCTAssertEqual(host.refreshed, [workbench.activePaneID])
    }

    func testAReconfiguredCompilerRecompilesTheOpenJavaFiles() {
        host.serviceDocuments = [document("A.java", language: "java")]
        diagnostics.compilerDidReconfigure()
        XCTAssertEqual(host.compiled, [["A.java"]])
    }

    func testNothingRefreshesAfterStop() async throws {
        host.editorURLs[workbench.activePaneID] = shown
        diagnostics.refreshCoalesceInterval = .zero
        diagnostics.stop()

        diagnostics.refreshEditors(matching: shown.absoluteString)
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(host.refreshed.isEmpty)
    }
}
