import XCTest
@testable import Umbra

/// Symlinked folders in the Explorer: they browse like folders, are read only when expanded, and no
/// file operation follows one out of the project.
@MainActor
final class IDEExplorerSymlinkTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var root: URL!
    private var outside: URL!

    override func setUp() async throws {
        try await MainActor.run {
            try makeFixture(in: FileManager.default.temporaryDirectory)
        }
    }

    private func makeFixture(in parent: URL) throws {
        let created = parent.appendingPathComponent("explorer-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        // The model spells paths the way the folder does on disk (`/private/var`, not `/var`).
        base = URL(fileURLWithPath: String(cString: realpath(created.path, nil)))
        root = base.appendingPathComponent("project")
        outside = base.appendingPathComponent("outside")
        try makeFile(root.appendingPathComponent("real/inside.txt"))
        try makeFile(outside.appendingPathComponent("nested/deep.txt"))
        try link("linked", to: outside)
    }

    override func tearDown() async throws {
        await MainActor.run {
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeFile(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    private func link(_ name: String, to destination: URL) throws {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(name), withDestinationURL: destination)
    }

    private func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }

    private func expand(_ relative: String, in model: IDEProjectModel) throws {
        model.toggleExpanded(try XCTUnwrap(model.node(at: path(relative))))
    }

    private func waitForNode(_ relative: String, in model: IDEProjectModel) async throws -> IDEFileNode {
        for _ in 0 ..< 300 {
            if let node = model.node(at: path(relative)) { return node }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(model.node(at: path(relative)), relative)
    }

    // MARK: - Browsing

    func testALinkedFolderExpandsWhenTheRootIsSpelledWithoutPrivate() async throws {
        try XCTSkipUnless(root.path.hasPrefix("/private/"), "the temporary folder is not under /private on this machine")
        let spelled = URL(fileURLWithPath: String(root.path.dropFirst("/private".count)), isDirectory: true)
        let model = IDEProjectModel()
        model.setRoot(spelled)
        let linked = spelled.appendingPathComponent("linked")
        XCTAssertEqual(model.node(at: linked.path)?.isLinked, true)
        model.toggleExpanded(try XCTUnwrap(model.node(at: linked.path)))
        for _ in 0 ..< 300 {
            if model.node(at: linked.appendingPathComponent("nested").path) != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("linked/nested never appeared under \(spelled.path)")
    }

    func testLinkedFolderIsAFolderThatIsNotReadUntilExpanded() async throws {
        let model = IDEProjectModel()
        model.setRoot(root)

        XCTAssertEqual(model.node(at: path("linked"))?.isDirectory, true)
        XCTAssertNil(model.node(at: path("linked/nested")))

        try expand("linked", in: model)
        let nested = try await waitForNode("linked/nested", in: model)
        XCTAssertTrue(nested.isDirectory)
        XCTAssertNil(model.node(at: path("linked/nested/deep.txt")), "a folder under a link is lazy too")

        try expand("linked/nested", in: model)
        _ = try await waitForNode("linked/nested/deep.txt", in: model)
    }

    func testLinkToAnAncestorDoesNotRecurse() async throws {
        try link("loop", to: root)
        let model = IDEProjectModel()
        model.setRoot(root)
        model.expandAll()

        XCTAssertEqual(model.node(at: path("loop"))?.isDirectory, true)
        XCTAssertNil(model.node(at: path("loop/real")))

        try expand("loop", in: model)
        _ = try await waitForNode("loop/real", in: model)
        XCTAssertNil(model.node(at: path("loop/real/inside.txt")))
    }

    func testReexpandingReadsTheLinkedFolderAgain() async throws {
        let model = IDEProjectModel()
        model.setRoot(root)
        try expand("linked", in: model)
        _ = try await waitForNode("linked/nested", in: model)

        // The project watcher sees nothing outside the project, so expanding is what refreshes.
        try expand("linked", in: model)
        try makeFile(outside.appendingPathComponent("later.txt"))
        try expand("linked", in: model)
        _ = try await waitForNode("linked/later.txt", in: model)
    }

    func testRevealExpandsThroughALink() async throws {
        // `reveal` standardizes paths, which spells temporary folders inconsistently (`/private`). Use a
        // folder spelled like a real project's.
        try FileManager.default.removeItem(at: base)
        try makeFixture(in: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build"))
        let model = IDEProjectModel()
        model.setRoot(root)
        model.reveal(url: root.appendingPathComponent("linked/nested/deep.txt"))
        _ = try await waitForNode("linked/nested/deep.txt", in: model)
    }

    func testBrokenLinkAndFileLinkStayFiles() throws {
        try link("broken", to: base.appendingPathComponent("missing"))
        try link("file-link", to: root.appendingPathComponent("real/inside.txt"))
        let model = IDEProjectModel()
        model.setRoot(root)
        XCTAssertEqual(model.node(at: path("broken"))?.isDirectory, false)
        XCTAssertEqual(model.node(at: path("file-link"))?.isDirectory, false)
    }

    // MARK: - File operations

    private func assertOutsideProject(_ body: () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) { error in
            guard case IDEFileOperations.Failure.outsideProject = error else {
                return XCTFail("\(error)", line: line)
            }
        }
    }

    func testNothingIsWrittenThroughALinkThatLeavesTheProject() throws {
        let operations = IDEFileOperations(rootURL: root)
        let linked = root.appendingPathComponent("linked")
        let deep = linked.appendingPathComponent("nested/deep.txt")
        let inside = root.appendingPathComponent("real/inside.txt")

        assertOutsideProject { try operations.createFile(in: linked, name: "new.txt") }
        assertOutsideProject { try operations.createDirectory(in: linked, name: "new") }
        assertOutsideProject { try operations.rename(deep, to: "renamed.txt") }
        assertOutsideProject { try operations.duplicate(deep) }
        assertOutsideProject { try operations.trash(deep) }
        assertOutsideProject { try operations.move(inside, to: linked.appendingPathComponent("moved.txt")) }
        assertOutsideProject { try operations.move(inside, to: linked.appendingPathComponent("made/moved.txt")) }
        assertOutsideProject { try operations.move(deep, to: root.appendingPathComponent("taken.txt")) }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["nested"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.appendingPathComponent("nested").path), ["deep.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: inside.path))
    }

    func testTheLinkItselfCanBeRenamedAndItsTargetIsUntouched() throws {
        let operations = IDEFileOperations(rootURL: root)
        let renamed = try operations.rename(root.appendingPathComponent("linked"), to: "alias")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: renamed.path), outside.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("nested/deep.txt").path))
    }

    func testALinkThatStaysInTheProjectWorks() throws {
        try makeFile(root.appendingPathComponent("real/sub/kept.txt"))
        try link("shortcut", to: root.appendingPathComponent("real"))
        let operations = IDEFileOperations(rootURL: root)
        try operations.createFile(in: root.appendingPathComponent("shortcut"), name: "new.txt")
        try operations.createFile(in: root.appendingPathComponent("shortcut/sub"), name: "new.txt")
        try operations.move(root.appendingPathComponent("shortcut/new.txt"),
                            to: root.appendingPathComponent("shortcut/made/moved.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("real/made/moved.txt")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("real/sub/new.txt")))
    }

    func testDotDotAfterALinkIsRefused() throws {
        let operations = IDEFileOperations(rootURL: root)
        let escape = URL(fileURLWithPath: path("linked") + "/..")
        assertOutsideProject { try operations.createFile(in: escape, name: "new.txt") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("new.txt").path))
    }
}
