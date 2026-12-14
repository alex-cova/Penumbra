import XCTest
@testable import Penumbra

final class ThemeCatalogFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        ThemeCatalog.resetToBundled()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("themes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ThemeCatalog.resetToBundled()
        try? FileManager.default.removeItem(at: directory)
    }

    private let minimal: [String: Any] = [
        "id": "mine", "name": "Mine", "isDark": true,
        "background": "#101010", "text": "#F0F0F0", "comment": "#808080",
        "constant": "#111111", "type": "#222222", "function": "#333333", "keyword": "#444444",
        "number": "#555555", "property": "#666666", "string": "#777777", "variableBuiltin": "#888888"
    ]

    private func write(_ theme: [String: Any], as name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: theme)
        try data.write(to: directory.appendingPathComponent(name))
    }

    func testEveryShippedThemeLoads() {
        XCTAssertEqual(ThemeCatalog.all.map(\.id), ThemeCatalog.bundledIDs)
        XCTAssertEqual(ThemeCatalog.palette(id: ThemeCatalog.defaultDarkID, fallbackDark: true).name, "Armada Dark")
        XCTAssertEqual(ThemeCatalog.palette(id: ThemeCatalog.defaultLightID, fallbackDark: false).name, "Hextech")
        XCTAssertEqual(ThemeCatalog.palette(id: ThemeCatalog.defaultDarkID, fallbackDark: true).selectionColor, 0x225090)
    }

    func testShippedThemesRoundTrip() throws {
        for palette in ThemeCatalog.all {
            let data = try JSONEncoder().encode(palette)
            XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: data), palette, palette.id)
        }
    }

    func testAMinimalThemeDerivesItsChrome() throws {
        try write(minimal, as: "mine.json")
        XCTAssertTrue(ThemeCatalog.load(contentsOf: directory).isEmpty)
        let palette = ThemeCatalog.palette(id: "mine", fallbackDark: false)
        XCTAssertEqual(palette.gutterBackground, 0x101010)
        XCTAssertEqual(palette.lineNumber, 0x808080)
        XCTAssertEqual(palette.punctuation, 0x808080)
        XCTAssertEqual(palette.selectedLinesLineNumber, 0xF0F0F0)
        XCTAssertEqual(palette.pageGuideBackground, palette.selectedLineBackground)
        XCTAssertNotEqual(palette.selectedLineBackground, palette.background)
        XCTAssertNil(palette.selectionColor)
        XCTAssertEqual(ThemeCatalog.all.last?.id, "mine")
    }

    func testAUserThemeReplacesAShippedOneInPlace() throws {
        var theme = minimal
        theme["id"] = "nord"
        theme["name"] = "My Nord"
        try write(theme, as: "nord.json")
        ThemeCatalog.load(contentsOf: directory)
        XCTAssertEqual(ThemeCatalog.all.map(\.id), ThemeCatalog.bundledIDs)
        XCTAssertEqual(ThemeCatalog.palette(id: "nord", fallbackDark: true).name, "My Nord")
        ThemeCatalog.resetToBundled()
        XCTAssertEqual(ThemeCatalog.palette(id: "nord", fallbackDark: true).name, "Nord")
    }

    func testBadFilesNameTheProblemAndDoNotStopTheOthers() throws {
        var missing = minimal
        missing["keyword"] = nil
        try write(missing, as: "a.json")
        var badColor = minimal
        badColor["string"] = "red"
        try write(badColor, as: "b.json")
        try Data("not json".utf8).write(to: directory.appendingPathComponent("c.json"))
        try write(minimal, as: "d.json")
        try Data().write(to: directory.appendingPathComponent("notes.txt"))

        let errors = ThemeCatalog.load(contentsOf: directory)
        XCTAssertEqual(errors.map(\.file.lastPathComponent), ["a.json", "b.json", "c.json"])
        XCTAssertTrue(errors[0].reason.contains("keyword"), errors[0].reason)
        XCTAssertTrue(errors[1].reason.contains("string"), errors[1].reason)
        XCTAssertEqual(ThemeCatalog.all.last?.id, "mine")
    }

    func testUnknownKeysAreIgnoredAndAMissingFolderIsNotAnError() throws {
        var theme = minimal
        theme["author"] = "me"
        try write(theme, as: "mine.json")
        XCTAssertTrue(ThemeCatalog.load(contentsOf: directory).isEmpty)
        XCTAssertTrue(ThemeCatalog.load(contentsOf: directory.appendingPathComponent("none")).isEmpty)
        XCTAssertEqual(ThemeCatalog.palette(id: "unknown", fallbackDark: true).id, ThemeCatalog.defaultDarkID)
    }
}
