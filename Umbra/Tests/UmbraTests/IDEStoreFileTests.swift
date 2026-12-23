import DatabaseKit
import XCTest
@testable import Umbra

/// The JSON files of user data: a damaged one is set aside before it is written over, and a save that
/// fails is reported once. `IDEExcludedFoldersTests` covers the same through the excluded-folder store.
@MainActor
final class IDEStoreFileTests: XCTestCase, @unchecked Sendable {
    private final class Reports { var titles: [String] = [] }

    private var folder: URL!
    private let project = URL(fileURLWithPath: "/work/alpha")
    private let source = URL(fileURLWithPath: "/work/alpha/A.java")

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-file-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated { try? FileManager.default.removeItem(at: folder) }
    }

    private func damage(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try "{ damaged".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func copy(_ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    func testDamagedBreakpointsAreKept() throws {
        let url = try damage("breakpoints.json")
        let reports = Reports()
        let store = JavaBreakpointStore(storeURL: url) { title, _ in reports.titles.append(title) }
        store.toggle(atLine: 4, file: source, project: project)

        XCTAssertEqual(try copy("breakpoints.damaged.json"), "{ damaged")
        XCTAssertEqual(JavaBreakpointStore(storeURL: url).breakpoints(forProject: project).map(\.line), [4])
        XCTAssertEqual(reports.titles, ["Breakpoints Could Not Be Read"])
    }

    func testDamagedDataSourcesAreKept() throws {
        let url = try damage("database-connections.json")
        let reports = Reports()
        let catalog = IDEDatabaseCatalog(storeURL: url) { title, _ in reports.titles.append(title) }
        catalog.remove(id: UUID())

        XCTAssertEqual(try copy("database-connections.damaged.json"), "{ damaged")
        XCTAssertEqual(reports.titles, ["Data Sources Could Not Be Read"])
    }

    func testASecondDamagedFileDoesNotReplaceTheFirstCopy() throws {
        let url = try damage("list.json")
        var file = IDEStoreFile<[String]>(url: url, title: "List") { _, _ in }
        _ = file.load()
        XCTAssertTrue(file.save(["a"]))
        try "again".write(to: url, atomically: true, encoding: .utf8)
        guard case .damaged = file.load() else { return XCTFail("the file is damaged again") }
        XCTAssertTrue(file.save(["b"]))
        XCTAssertEqual(try copy("list.damaged.json"), "{ damaged")
        XCTAssertEqual(try copy("list.damaged-2.json"), "again")
    }

    func testAFailedSaveIsReportedOnce() throws {
        // A file where the folder should be: the store cannot create its directory.
        let blocker = folder.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let reports = Reports()
        var file = IDEStoreFile<[String]>(url: blocker.appendingPathComponent("list.json"), title: "List") { title, _ in
            reports.titles.append(title)
        }
        XCTAssertFalse(file.save(["a"]))
        XCTAssertFalse(file.save(["b"]))
        XCTAssertEqual(reports.titles, ["List Not Saved"])
    }
}
