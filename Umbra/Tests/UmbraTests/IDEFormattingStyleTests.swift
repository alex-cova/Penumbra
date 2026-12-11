import AppKit
import EditorIntelligence
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// How a Java file is laid out when it is reformatted: EditorConfig first, then the editor's settings.
@MainActor
final class IDEFormattingStyleTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var saved: (spaces: Bool, tab: Int, guide: Int, wrap: Bool, chop: Bool, imports: Bool)!

    override func setUp() async throws {
        try await MainActor.run {
            let p = IDEPreferences.shared
            saved = (p.useSpacesForTab, p.tabWidth, p.pageGuideColumn, p.javaWrapLongLines, p.javaChopDownLists, p.javaReformatOptimizesImports)
            p.useSpacesForTab = true
            p.tabWidth = 4
            p.pageGuideColumn = 100
            p.javaWrapLongLines = false
            p.javaChopDownLists = false
            p.javaReformatOptimizesImports = false
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("style-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            let p = IDEPreferences.shared
            (p.useSpacesForTab, p.tabWidth, p.pageGuideColumn, p.javaWrapLongLines, p.javaChopDownLists, p.javaReformatOptimizesImports) = saved
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func config(_ text: String) throws {
        try text.write(to: directory.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
    }

    private var file: URL { directory.appendingPathComponent("A.java") }

    func testWithNoEditorConfigTheEditorsSettingsApply() async {
        IDEPreferences.shared.tabWidth = 3
        var style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "   ")
        IDEPreferences.shared.useSpacesForTab = false
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "\t")
        XCTAssertEqual(style.tabWidth, 3)
        XCTAssertNil(style.wrapColumn, "wrapping is off until the setting says so")
        XCTAssertFalse(style.optimizesImports)
    }

    func testEditorConfigIndentWinsOverTheEditorsSettings() async throws {
        try config("root = true\n[*.java]\nindent_style = space\nindent_size = 2\n")
        var style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "  ", "the formatter used to ignore this and lay a 2-space file out with 4")
        try config("root = true\n[*.java]\nindent_style = tab\nindent_size = 8\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "\t")
        XCTAssertEqual(style.tabWidth, 8)
        try config("root = true\n[*.java]\nindent_size = 2\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "  ", "a size alone applies to the editor's own kind of indent")
        try config("root = true\n[*.kt]\nindent_size = 2\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.indentUnit, "    ", "a section for other files does not")
    }

    func testTheWrapColumnIsTheEditorConfigMarginElseThePageGuide() async throws {
        IDEPreferences.shared.javaWrapLongLines = true
        var style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.wrapColumn, 100, "the page guide")
        try config("root = true\n[*.java]\nmax_line_length = 72\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertEqual(style.wrapColumn, 72)
        try config("root = true\n[*.java]\nmax_line_length = off\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertNil(style.wrapColumn, "the project turned its limit off")
        IDEPreferences.shared.javaWrapLongLines = false
        try config("root = true\n[*.java]\nmax_line_length = 72\n")
        style = await IDEPreferences.currentFormattingStyle(for: file)
        XCTAssertNil(style.wrapColumn, "a margin alone does not turn wrapping on")
    }

    func testTheOtherReformatSettingsPassThrough() async {
        IDEPreferences.shared.javaWrapLongLines = true
        IDEPreferences.shared.javaChopDownLists = true
        IDEPreferences.shared.javaReformatOptimizesImports = true
        let style = await IDEPreferences.currentFormattingStyle(for: nil)
        XCTAssertTrue(style.chopsDownLists)
        XCTAssertTrue(style.optimizesImports)
        XCTAssertEqual(style.wrapColumn, 100)
    }
}

/// Reformat Code through a real window: the file's EditorConfig and the wrap setting reach the formatter.
@MainActor
final class IDEReformatWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var savedWrap = false

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedWrap = IDEPreferences.shared.javaWrapLongLines
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("reformat-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.bootstrap()
            workspace.openProjectFolder(directory)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.teardown()
            IDEPreferences.shared.javaWrapLongLines = savedWrap
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func eventually(_ message: String, seconds: Double = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition(), message)
    }

    func testReformatUsesTheFilesIndentAndWrapsAtItsMargin() async throws {
        try "root = true\n[*.java]\nindent_style = space\nindent_size = 2\nmax_line_length = 40\n"
            .write(to: directory.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
        IDEPreferences.shared.javaWrapLongLines = true
        let source = "class A{\nvoid f(){\ndoSomething(alpha, beta, gamma, delta, epsilon);\n}\n}\n"
        let url = directory.appendingPathComponent("A.java")
        try source.write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == source }

        _ = host.textView.perform(.reformatCode)
        let expected = "class A {\n  void f() {\n    doSomething(alpha, beta, gamma,\n        delta, epsilon);\n  }\n}\n"
        await eventually("not reformatted: \(host.textView.text)") { host.textView.text == expected }
        XCTAssertEqual(host.textView.text, expected)
    }

    func testWithoutTheWrapSettingLongLinesStayAsTheyAre() async throws {
        try "root = true\n[*.java]\nindent_size = 2\nmax_line_length = 40\n"
            .write(to: directory.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
        IDEPreferences.shared.javaWrapLongLines = false
        let source = "class A{\nvoid f(){\ndoSomething(alpha, beta, gamma, delta, epsilon);\n}\n}\n"
        let url = directory.appendingPathComponent("A.java")
        try source.write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == source }
        _ = host.textView.perform(.reformatCode)
        let expected = "class A {\n  void f() {\n    doSomething(alpha, beta, gamma, delta, epsilon);\n  }\n}\n"
        await eventually("not reformatted: \(host.textView.text)") { host.textView.text == expected }
        XCTAssertEqual(host.textView.text, expected)
    }
}
