import EditorIntelligence
import XCTest
@testable import Penumbra

final class EditorConfigTests: XCTestCase {
    func testClosestFileWinsAndStarMatchesNestedNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try """
        root = true
        [*]
        indent_style = tab
        indent_size = 8
        """.write(to: root.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
        try """
        [*.swift]
        indent_style = space
        indent_size = 2
        trim_trailing_whitespace = true
        insert_final_newline = true
        end_of_line = lf
        """.write(to: root.appendingPathComponent("src/.editorconfig"), atomically: true, encoding: .utf8)
        let file = root.appendingPathComponent("src/App.swift")
        try "let x = 1".write(to: file, atomically: true, encoding: .utf8)
        let settings = EditorConfig.settings(for: file)
        XCTAssertEqual(settings.indentStyle, .space)
        XCTAssertEqual(settings.indentSize, 2)
        XCTAssertEqual(settings.trimTrailingWhitespace, true)
        XCTAssertEqual(settings.insertFinalNewline, true)
        XCTAssertEqual(settings.endOfLine, .lf)
        let saved = EditorConfig.transformForSave("a  \nb\t", trimTrailingWhitespace: true, insertFinalNewline: true, lineEnding: .lf)
        XCTAssertEqual(saved, "a\nb\n")
        try? FileManager.default.removeItem(at: root)
    }

    func testMaxLineLengthClosestSectionWinsAndOffClearsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        root = true
        [*]
        max_line_length = 100
        [*.swift]
        max_line_length = 72
        [*.txt]
        max_line_length = off
        """.write(to: root.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
        XCTAssertEqual(EditorConfig.settings(for: root.appendingPathComponent("App.swift")).maxLineLength, .characters(72))
        XCTAssertEqual(EditorConfig.settings(for: root.appendingPathComponent("notes.txt")).maxLineLength, .off)
        XCTAssertEqual(EditorConfig.settings(for: root.appendingPathComponent("Makefile")).maxLineLength, .characters(100))
    }

    func testFormattingStyleFollowsTheIndentStrategy() {
        XCTAssertEqual(IndentStrategy.tab(length: 8).formattingStyle, DocumentFormattingStyle(tabSize: 8, insertSpaces: false))
        XCTAssertEqual(IndentStrategy.space(length: 2).formattingStyle, DocumentFormattingStyle(tabSize: 2, insertSpaces: true))
    }
}
