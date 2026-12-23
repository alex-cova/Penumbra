import Penumbra
import XCTest
@testable import Umbra

/// The recent lists over their own `app.json` and a recording host.
@MainActor
final class IDERecentsControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDERecentsHost {
        var documents: [URL] = []
        var folders: [URL] = []
        var closedPaths: [String] = []
        var saves = 0

        func openRecentDocument(_ url: URL) { documents.append(url) }
        func openRecentFolder(_ url: URL) { folders.append(url) }
        func closeCleanTabs(atPath path: String) { closedPaths.append(path) }
        func saveSession() { saves += 1 }
    }

    private var directory: URL!
    private var workbench: EditorWorkbench!
    private var host: FakeHost!
    private var recents: IDERecentsController!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-recents-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        workbench = EditorWorkbench()
        host = FakeHost()
        recents = IDERecentsController(
            workbench: workbench,
            appState: IDEAppState(files: IDESessionFiles(directory: directory), preferences: nil)
        )
        recents.attach(host: host)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/umbra-recents/\(name)") }

    func testAFileMovesToTheFrontAndTheListIsCapped() {
        for index in 0..<20 { recents.recordFile(file("\(index)")) }
        recents.recordFile(file("10"))

        XCTAssertEqual(recents.files.count, 15)
        XCTAssertEqual(recents.files.prefix(2).map(\.lastPathComponent), ["10", "19"])
    }

    func testTheActiveDocumentIsRecordedAsEdited() {
        let document = WorkbenchDocument(displayName: "A.java")
        document.url = file("A.java")
        workbench.openDocument(document)

        recents.recordEdited()
        recents.recordEdited()

        XCTAssertEqual(recents.editedFiles, [file("A.java")])
    }

    func testForgettingAFileDropsItAndClosesItsTabs() {
        recents.recordFile(file("A.java"))

        recents.forgetFile(file("A.java"))

        XCTAssertTrue(recents.files.isEmpty)
        XCTAssertEqual(host.closedPaths, [file("A.java").path])
        XCTAssertEqual(host.saves, 1)
    }

    func testARenameRetargetsTheLists() {
        recents.recordFile(file("A.java"))

        recents.retarget { _ in self.file("B.java") }

        XCTAssertEqual(recents.files, [file("B.java")])
    }
}
