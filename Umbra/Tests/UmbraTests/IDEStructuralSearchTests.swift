import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import XCTest
@testable import Umbra

/// The state behind the Search Structurally dialog.
@MainActor
final class IDEStructuralSearchModelTests: XCTestCase, @unchecked Sendable {
    func testSwiftPatternsAreReadAsSwift() {
        let model = IDEStructuralSearchModel()
        model.language = .swift
        for template in model.templatesForLanguage {
            model.apply(template)
            XCTAssertNil(model.problem, template.title)
            XCTAssertTrue(model.canSearch, template.title)
        }
        model.pattern = "$x$.count == 0"
        XCTAssertEqual(model.rows.map(\.name), ["x"])
        XCTAssertEqual(model.swiftQuery.variables.map(\.name), ["x"])
    }

    func testThePatternIsReadAndItsVariablesBecomeRows() {
        let model = IDEStructuralSearchModel()
        model.pattern = "$x$.equals($y$)"
        XCTAssertEqual(model.kind, "expression")
        XCTAssertEqual(model.rows.map(\.name), ["x", "y"])
        XCTAssertTrue(model.canSearch)
        model.pattern = "foo("
        XCTAssertNil(model.kind)
        XCTAssertNotNil(model.patternProblem)
        XCTAssertFalse(model.canSearch)
        model.pattern = ""
        XCTAssertNil(model.problem)
        XCTAssertFalse(model.canSearch)
    }

    func testAConstraintSurvivesEditsToThePatternThatKeepTheVariable() throws {
        let model = IDEStructuralSearchModel()
        model.pattern = "foo($a$)"
        model.rows[0].minText = "0"
        model.rows[0].maxText = ""
        model.rows[0].textPattern = "x.*"
        model.pattern = "foo($a$, $b$)"
        XCTAssertEqual(model.rows.map(\.name), ["a", "b"])
        XCTAssertEqual(model.rows[0].minText, "0", "the constraint of $a$ stays")
        XCTAssertEqual(model.rows[1].minText, "1", "a new variable starts at one")
        let variable = try XCTUnwrap(model.query.variables.first { $0.name == "a" })
        XCTAssertEqual(variable.minCount, 0)
        XCTAssertNil(variable.maxCount)
        XCTAssertEqual(variable.textPattern, "x.*")
    }

    func testBadConstraintsBlockTheSearchWithTheReason() {
        let model = IDEStructuralSearchModel()
        model.pattern = "foo($a$)"
        model.rows[0].minText = "two"
        XCTAssertNotNil(model.constraintProblem)
        XCTAssertFalse(model.canSearch)
        model.rows[0].minText = "3"
        model.rows[0].maxText = "2"
        XCTAssertTrue(model.constraintProblem?.contains("below the minimum") == true)
        model.rows[0].minText = "0"
        model.rows[0].maxText = "∞"
        XCTAssertNil(model.constraintProblem, "an infinity sign means no limit")
        model.rows[0].textPattern = "("
        XCTAssertTrue(model.constraintProblem?.contains("regular expression") == true)
        XCTAssertFalse(model.canSearch)
    }

    func testAReplacementIsCheckedAgainstThePattern() {
        let model = IDEStructuralSearchModel()
        model.pattern = "$x$.equals($y$)"
        model.isReplacing = true
        XCTAssertEqual(model.replacementProblem, "Enter a replacement.")
        XCTAssertFalse(model.canReplace)
        model.replacement = "same($x$, $z$)"
        XCTAssertTrue(model.replacementProblem?.contains("$z$") == true)
        model.replacement = "same($x$, $y$)"
        XCTAssertNil(model.replacementProblem)
        XCTAssertTrue(model.canReplace)
        XCTAssertEqual(model.query.replacement, "same($x$, $y$)")
        model.isReplacing = false
        XCTAssertNil(model.query.replacement, "nothing is replaced when the box is off")
    }

    func testEveryTemplateIsAValidPatternAndItsCountsAreApplied() throws {
        for template in IDEStructuralSearchModel.templates {
            let model = IDEStructuralSearchModel()
            model.apply(template)
            XCTAssertNil(model.problem, "\(template.title): \(model.problem ?? "")")
            XCTAssertNotNil(model.kind, template.title)
            for (name, minimum, maximum) in template.counts {
                let row = try XCTUnwrap(model.rows.first { $0.name == name }, template.title)
                XCTAssertEqual(row.minCount, minimum)
                XCTAssertEqual(row.maxCount, .some(maximum))
            }
            XCTAssertEqual(model.isReplacing, template.replacement != nil)
        }
    }
}

/// Search and replace through a real window: the project's files, unsaved buffers, the Usages tab, the preview.
@MainActor
final class IDEStructuralSearchWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var savedAutosave = true

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedAutosave = IDEPreferences.shared.saveWhenIdle
            IDEPreferences.shared.saveWhenIdle = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("structural-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("src"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("build/gen"), withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.bootstrap()
            workspace.openProjectFolder(directory)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.teardown()
            IDEPreferences.shared.saveWhenIdle = savedAutosave
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func eventually(_ message: String, seconds: Double = 8, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), message)
    }

    @discardableResult
    private func write(_ relative: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(relative)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func java(_ statements: String) -> String {
        "class T {\n    void f() {\n        \(statements)\n    }\n}\n"
    }

    func testSwiftSearchTakesOnlySwiftFiles() async throws {
        try write("src/A.swift", "let a = list.count == 0\n")
        try write("src/B.java", java("list.count == 0;"))
        let model = workspace.structuralSearch
        model.language = .swift
        model.pattern = "$x$.count == 0"
        workspace.runStructuralSearch()
        await eventually("never finished") { !model.isRunning && !workspace.usages.files.isEmpty }
        XCTAssertEqual(workspace.usages.files.map { $0.url.lastPathComponent }, ["A.swift"])
    }

    func testSearchListsMatchesInTheUsagesTabAndSkipsBuildOutput() async throws {
        try write("src/A.java", java("a.equals(b);"))
        try write("src/B.java", java("c.equals(d); e.equals(f);"))
        try write("build/gen/G.java", java("g.equals(h);"))
        let model = workspace.structuralSearch
        model.pattern = "$x$.equals($y$)"
        model.isPresented = true
        workspace.runStructuralSearch()
        await eventually("never finished") { !model.isRunning && !workspace.usages.files.isEmpty }
        XCTAssertEqual(workspace.usages.count, 3)
        XCTAssertEqual(workspace.usages.files.map { $0.url.lastPathComponent }, ["A.java", "B.java"], "build output is not searched")
        let first = try XCTUnwrap(workspace.usages.files.first?.usages.first)
        XCTAssertEqual(first.usage?.kindLabel, "match")
        XCTAssertEqual(first.usage?.lineText.trimmingCharacters(in: .whitespaces), "a.equals(b);")
        XCTAssertFalse(model.isPresented, "the dialog closes when there is something to look at")
        XCTAssertTrue(model.status.contains("3 matches in 2 files"), model.status)
    }

    func testNoMatchesKeepsTheDialogOpenWithTheCount() async throws {
        try write("src/A.java", java("nothing();"))
        let model = workspace.structuralSearch
        model.pattern = "$x$.equals($y$)"
        model.isPresented = true
        workspace.runStructuralSearch()
        await eventually("never finished") { !model.isRunning && model.status.contains("No matches") }
        XCTAssertTrue(model.isPresented)
        XCTAssertTrue(model.status.contains("1 file"), model.status)
    }

    func testAnUnsavedBufferIsSearchedAsTheEditorHasIt() async throws {
        let url = try write("src/A.java", java("nothing();"))
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == self.java("nothing();") }
        let edited = java("p.equals(q);")
        host.textView.replace(NSRange(location: 0, length: (host.textView.text as NSString).length), withText: edited)
        document.isDirty = true

        let model = workspace.structuralSearch
        model.pattern = "$x$.equals($y$)"
        model.scope = .currentFile
        workspace.runStructuralSearch()
        await eventually("never finished") { !model.isRunning && !workspace.usages.files.isEmpty }
        XCTAssertEqual(workspace.usages.count, 1)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), java("nothing();"), "searching never saves")
    }

    func testReplaceShowsAPreviewAndApplyingItRewritesTheFiles() async throws {
        let a = try write("src/A.java", java("if (a.equals(b)) { go(); }"))
        let b = try write("src/B.java", java("c.equals(d);"))
        let model = workspace.structuralSearch
        model.pattern = "$x$.equals($y$)"
        model.isReplacing = true
        model.replacement = "java.util.Objects.equals($x$, $y$)"
        model.isPresented = true
        workspace.replaceStructurally()
        await eventually("no preview") { self.workspace.refactorings.preview != nil }
        let preview = try XCTUnwrap(workspace.refactorings.preview)
        XCTAssertEqual(preview.plan.entries.count, 2)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), java("if (a.equals(b)) { go(); }"), "nothing changes before Apply")
        let applied = await preview.apply()
        XCTAssertTrue(applied)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), java("if (java.util.Objects.equals(a, b)) { go(); }"))
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), java("java.util.Objects.equals(c, d);"))
    }

    func testTheSelectionSeedsThePattern() async throws {
        let url = try write("src/A.java", java("a.equals(b);"))
        await workspace.openDocument(from: url)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == self.java("a.equals(b);") }
        let text = host.textView.text as NSString
        host.textView.selectedRange = text.range(of: "a.equals(b)")
        workspace.showStructuralSearch(replace: true)
        XCTAssertEqual(workspace.structuralSearch.pattern, "a.equals(b)")
        XCTAssertTrue(workspace.structuralSearch.isReplacing)
        XCTAssertTrue(workspace.structuralSearch.isPresented)
        workspace.dismissStructuralSearch()
        XCTAssertFalse(workspace.structuralSearch.isPresented)
    }
}
