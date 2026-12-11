import EditorIntelligence
import XCTest
@testable import Umbra

/// Mark as Excluded: the per-project list, and what leaves excluded folders out.
@MainActor
final class IDEExcludedFoldersTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var root: URL!

    override func setUp() async throws {
        try await MainActor.run {
            let created = FileManager.default.temporaryDirectory.appendingPathComponent("excluded-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: String(cString: realpath(created.path, nil)))
            root = base.appendingPathComponent("project")
            for file in ["src/keep.txt", "generated/drop.txt", "generated/deep/drop2.txt", "generated-not/keep2.txt"] {
                try makeFile(root.appendingPathComponent(file))
            }
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeFile(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("needle\n".utf8).write(to: url)
    }

    private func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    private func makeStore() -> IDEExcludedFolderStore {
        IDEExcludedFolderStore(storeURL: base.appendingPathComponent("excluded-folders.json"))
    }

    // MARK: - Store

    func testMarksArePerProjectAndSurviveANewStore() {
        let store = makeStore()
        store.setExcluded(true, folder: url("generated"), project: root)

        XCTAssertEqual(makeStore().folders(project: root), ["generated"])
        XCTAssertEqual(makeStore().folders(project: base), [])
        store.setExcluded(false, folder: url("generated"), project: root)
        XCTAssertEqual(makeStore().folders(project: root), [])
    }

    func testTheProjectItselfAndFoldersOutsideItAreNotMarked() {
        let store = makeStore()
        store.setExcluded(true, folder: root, project: root)
        store.setExcluded(true, folder: base.appendingPathComponent("elsewhere"), project: root)
        XCTAssertEqual(store.folders(project: root), [])
    }

    func testARenamedFolderKeepsItsMarkAndThoseInside() {
        let store = makeStore()
        store.setExcluded(true, folder: url("generated"), project: root)
        store.setExcluded(true, folder: url("generated/deep"), project: root)
        store.setExcluded(true, folder: url("generated-not"), project: root)
        store.didMove(from: url("generated"), to: url("out2"), project: root)
        XCTAssertEqual(store.folders(project: root), ["generated-not", "out2", "out2/deep"])
    }

    // MARK: - Store failures

    private var storeURL: URL { base.appendingPathComponent("excluded-folders.json") }

    private func reportingStore(_ reports: Reports) -> IDEExcludedFolderStore {
        IDEExcludedFolderStore(storeURL: storeURL) { title, _ in reports.titles.append(title) }
    }

    private final class Reports { var titles: [String] = [] }

    private func keptCopies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: base.path)
            .filter { $0.hasPrefix("excluded-folders.damaged") }
            .sorted()
            .map { try String(contentsOf: base.appendingPathComponent($0), encoding: .utf8) }
    }

    func testADamagedFileIsKeptBeforeAnythingIsWrittenOverIt() throws {
        let damaged = #"{"/other/project":["gen"]} <<<<<<< conflict"#
        try damaged.write(to: storeURL, atomically: true, encoding: .utf8)
        let reports = Reports()
        let store = reportingStore(reports)

        XCTAssertEqual(store.folders(project: root), [])
        XCTAssertEqual(try String(contentsOf: storeURL, encoding: .utf8), damaged, "reading changes nothing")
        store.setExcluded(true, folder: url("generated"), project: root)

        XCTAssertEqual(try keptCopies(), [damaged])
        XCTAssertEqual(makeStore().folders(project: root), ["generated"])
        XCTAssertEqual(reports.titles, ["Excluded Folders Could Not Be Read"])
    }

    func testAFileDamagedWhileOpenKeepsTheMarksInMemory() throws {
        let reports = Reports()
        let store = reportingStore(reports)
        store.setExcluded(true, folder: url("generated"), project: root)
        try "not json".write(to: storeURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(store.folders(project: root), ["generated"])
        store.setExcluded(true, folder: url("src"), project: root)

        XCTAssertEqual(makeStore().folders(project: root), ["generated", "src"])
        XCTAssertEqual(try keptCopies(), ["not json"])
        XCTAssertEqual(reports.titles.count, 1)
    }

    func testAFailedSaveIsReportedOnceAndSavedWhenItCanBe() throws {
        let reports = Reports()
        let store = reportingStore(reports)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path) }

        store.setExcluded(true, folder: url("generated"), project: root)
        store.setExcluded(true, folder: url("src"), project: root)
        XCTAssertEqual(store.folders(project: root), ["generated", "src"], "the marks hold for this session")
        XCTAssertEqual(reports.titles, ["Excluded Folders Not Saved"])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
        store.setExcluded(true, folder: url("generated-not"), project: root)
        XCTAssertEqual(makeStore().folders(project: root), ["generated", "generated-not", "src"])
        XCTAssertEqual(reports.titles.count, 1)
    }

    func testAMissingFileIsNotAFailure() {
        let reports = Reports()
        XCTAssertEqual(reportingStore(reports).folders(project: root), [])
        XCTAssertEqual(reports.titles, [])
    }

    // MARK: - Explorer

    func testMarkedFoldersAreDimmedOrHiddenAndNeverCompactedAway() {
        func folder(_ relative: String, _ children: [IDEFileNode] = []) -> IDEFileNode {
            IDEFileNode(url: url(relative), isDirectory: true, children: children)
        }
        let generated = folder("generated", [folder("generated/deep")])
        let rows = [generated, folder("generated/flattened.sub"), folder("generated-not")]
        let marked = IDEExplorerPresentation.marking(rows, userExcluded: [url("generated").path])

        XCTAssertEqual(marked.map(\.isExcluded), [true, true, false])
        XCTAssertEqual(
            IDEExplorerPresentation.ordered(marked, options: .init(showExcluded: false)).map(\.name),
            ["generated-not"]
        )
        let compacted = IDEExplorerPresentation.compacted(marked[0]) { $0.children ?? [] }
        XCTAssertEqual(compacted.id, url("generated").path)
        XCTAssertTrue(compacted.isExcluded)
    }

    // MARK: - Go to File

    func testGoToFileLeavesExcludedFoldersOutAndBringsThemBack() async throws {
        let indexer = IDEPaletteFileIndexer()
        indexer.setRoot(root)
        try await wait { indexer.index.entry(forPath: self.url("generated/drop.txt").path) != nil }

        indexer.setExcludedFolders(["generated"])
        try await wait { indexer.index.entry(forPath: self.url("generated/drop.txt").path) == nil
            && indexer.index.entry(forPath: self.url("src/keep.txt").path) != nil }
        XCTAssertNil(indexer.index.entry(forPath: url("generated/deep/drop2.txt").path))
        XCTAssertNotNil(indexer.index.entry(forPath: url("generated-not/keep2.txt").path))

        indexer.setExcludedFolders([])
        try await wait { indexer.index.entry(forPath: self.url("generated/drop.txt").path) != nil }
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    // MARK: - Find in Files

    private func searched(_ filter: ProjectSearchFilter, visible: Set<String>? = nil) async -> [String] {
        await ProjectSearchEngine()
            .files(under: root, filter: filter, visibleRelativePaths: visible)
            .map { String($0.resolvingSymlinksInPath().path.dropFirst(root.resolvingSymlinksInPath().path.count + 1)) }
            .sorted()
    }

    func testSearchSkipsExcludedFoldersWithAndWithoutAGitFileList() async {
        let filter = ProjectSearchFilter(excludedDirectories: ["generated"])
        let walked = await searched(filter)
        XCTAssertEqual(walked, ["generated-not/keep2.txt", "src/keep.txt"])
        let listed = await searched(filter, visible: ["src/keep.txt", "generated/drop.txt", "generated/deep/drop2.txt"])
        XCTAssertEqual(listed, ["src/keep.txt"])
    }

    func testExclusionAppliesToProjectAndFolderScopesButNotToWhatWasAskedFor() {
        let model = IDEFindInFilesModel()
        let excluded: Set<String> = ["generated", "src/tmp"]
        func filtered(_ scope: IDEFindInFilesScope) -> Set<String> {
            model.scope = scope
            return model.filter(openFilePaths: [], changedFilePaths: [], excludedFolders: excluded, root: root).excludedDirectories
        }
        XCTAssertEqual(filtered(.project), excluded)
        XCTAssertEqual(filtered(.directory(url("src"))), excluded)
        XCTAssertEqual(filtered(.directory(url("generated/deep"))), ["src/tmp"], "Find in Files Here on an excluded folder searches it")
        XCTAssertEqual(filtered(.openFiles), [])
        XCTAssertEqual(filtered(.changedFiles), [])
    }

    // MARK: - Workspace

    func testExcludingTakesClassesOutOfTheLanguageIndexesAndBack() async throws {
        let previous = IDEWorkspace.isSessionPersistenceEnabled
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = previous }
        try Data("package a; public class KeptThing {}\n".utf8).write(to: url("src/KeptThing.java"))
        try Data("package b; public class DroppedThing {}\n".utf8).write(to: url("generated/DroppedThing.java"))
        try Data("struct DroppedSwift {}\n".utf8).write(to: url("generated/DroppedSwift.swift"))
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(root)
        let opened = try XCTUnwrap(workspace.project.rootURL)
        let swiftFile = opened.appendingPathComponent("generated/DroppedSwift.swift")
        let java = workspace.javaSupport
        func javaState() async -> [Bool] {
            [
                await !java.javaIndex.classes(simpleName: "KeptThing").isEmpty,
                await !java.javaIndex.classes(simpleName: "DroppedThing").isEmpty,
                await !java.nameIndex.candidateFiles(containing: "DroppedThing", in: [opened]).isEmpty,
                await workspace.swiftSupport.index.contains(swiftFile),
            ]
        }
        func expect(_ expected: [Bool], _ message: String) async throws {
            var state = await javaState()
            for _ in 0 ..< 600 where state != expected {
                try await Task.sleep(for: .milliseconds(20))
                state = await javaState()
            }
            XCTAssertEqual(state, expected, message)
        }

        try await expect([true, true, true, true], "indexed")
        workspace.setExcluded(true, folder: opened.appendingPathComponent("generated"))
        try await expect([true, false, false, false], "excluded")
        workspace.setExcluded(false, folder: opened.appendingPathComponent("generated"))
        try await expect([true, true, true, true], "back")
    }

    func testMarkingThroughTheWorkspaceReachesTheTreeTheIndexAndSearch() async throws {
        let previous = IDEWorkspace.isSessionPersistenceEnabled
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = previous }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(root)
        try await wait { workspace.paletteFileIndex.entry(forPath: self.url("generated/drop.txt").path) != nil }

        let folder = try XCTUnwrap(workspace.project.rootURL).appendingPathComponent("generated")
        workspace.setExcluded(true, folder: folder)
        let opened = try XCTUnwrap(workspace.project.rootURL)
        XCTAssertEqual(workspace.project.userExcludedPaths, [opened.appendingPathComponent("generated").path])
        XCTAssertEqual(workspace.findInFilesFilter.excludedDirectories, ["generated"])
        try await wait { workspace.paletteFileIndex.entry(forPath: self.url("generated/drop.txt").path) == nil }

        workspace.setExcluded(false, folder: folder)
        XCTAssertEqual(workspace.project.userExcludedPaths, [])
    }

    func testExclusionsStayInSyncAcrossWindowsAndSurviveClosingOne() throws {
        let previous = IDEWorkspace.isSessionPersistenceEnabled
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = previous }
        let first = IDEWorkspace()
        let second = IDEWorkspace()
        let registry = IDEWindowRegistry.shared
        registry.register(first, restoredFromJob: true)
        registry.register(second, restoredFromJob: true)
        var firstClosed = false
        defer {
            if !firstClosed {
                registry.unregister(first)
                first.teardown()
            }
            registry.unregister(second)
            second.teardown()
        }
        first.openProjectFolder(root)
        second.openProjectFolder(root)
        let folder = try XCTUnwrap(first.project.rootURL).appendingPathComponent("generated")

        first.setExcluded(true, folder: folder)
        XCTAssertEqual(second.project.userExcludedPaths, [folder.path])
        second.setExcluded(false, folder: folder)
        XCTAssertTrue(first.project.userExcludedPaths.isEmpty)
        XCTAssertFalse(ExcludedSourceFolders.shared.contains(folder.path))

        second.setExcluded(true, folder: folder)
        registry.unregister(first)
        first.teardown()
        firstClosed = true
        XCTAssertTrue(ExcludedSourceFolders.shared.contains(folder.path))
        second.setExcluded(false, folder: folder)
        XCTAssertFalse(ExcludedSourceFolders.shared.contains(folder.path))
    }
}
