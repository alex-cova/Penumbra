import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest
@testable import Umbra

/// Inspect Code over Swift: the same results tree, run tab and fixes as Java's, fed by the Swift engine.
@MainActor
final class IDESwiftInspectCodeTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var window: IDEWorkspace?
    private var savedSettings: [String: Any?] = [:]

    private static let settingsKeys = [
        IDESwiftInspectionSettings.disabledKey, IDESwiftInspectionSettings.enabledKey,
        IDESwiftInspectionSettings.severitiesKey, IDESwiftInspectionSettings.limitsKey,
        IDEInspectionProfiles.swiftSectionKey, "com.umbra.editor.inspectionProfile",
    ]

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            // The Swift settings live in `UserDefaults.standard`; put back what the developer had.
            for key in Self.settingsKeys { savedSettings[key] = UserDefaults.standard.object(forKey: key) }
            for key in Self.settingsKeys { UserDefaults.standard.removeObject(forKey: key) }
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("swift-inspect-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: directory.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            if let window { IDEWindowRegistry.shared.unregister(window) }
            try? FileManager.default.removeItem(at: directory)
            for key in Self.settingsKeys { UserDefaults.standard.set(savedSettings[key] ?? nil, forKey: key) }
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
        super.tearDown()
    }

    private func finding(_ rule: SwiftInspectionRule, _ message: String, line: Int) -> SwiftLocatedInspection {
        let start = TextPosition(line: line, column: 4, utf16Offset: line * 20 + 4)
        let end = TextPosition(line: line, column: 9, utf16Offset: line * 20 + 9)
        return SwiftLocatedInspection(
            inspection: SwiftInspection(id: rule.code, message: message, severity: rule.defaultSeverity, bytes: 0 ..< 1, fixes: []),
            range: EditorIntelligence.TextRange(start: start, end: end)
        )
    }

    private func makeWorkspace() async throws -> IDEWorkspace {
        let workspace = IDEWorkspace()
        workspace.bootstrap()
        IDEWindowRegistry.shared.register(workspace)
        window = workspace
        workspace.openProjectFolder(directory)
        try await Task.sleep(for: .milliseconds(300))
        return workspace
    }

    private func waitForRun(_ run: IDEInspectionRun) async throws {
        for _ in 0..<200 where run.state == .running { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotEqual(run.state, .running)
    }

    // MARK: - Tree

    func testTreeGroupsASwiftRunByRuleWithSwiftTitlesAndSeverities() {
        let root = URL(fileURLWithPath: "/proj")
        let a = root.appendingPathComponent("Sources/A.swift")
        let run = IDEInspectionRun(language: .swift, scopeTitle: "Whole project", onlyRuleCodes: nil, includeProjectRules: false, profileName: "Swift settings")
        run.begin(total: 1)
        run.record([
            IDEInspectionFinding(finding(.redundantVoidReturn, "`-> Void` is redundant", line: 1)),
            IDEInspectionFinding(finding(.emptyCatch, "Empty catch", line: 7)),
            IDEInspectionFinding(finding(.redundantVoidReturn, "`-> ()` is redundant", line: 9)),
        ], for: a)
        run.finish(cancelled: false)

        var options = IDEInspectionResultsTree.Options(grouping: .inspection, projectRoot: root)
        options.language = .swift
        let nodes = IDEInspectionResultsTree.build(entries: run.entries, resolved: [], excluded: [], options: options)
        XCTAssertEqual(nodes.map(\.title), [SwiftInspectionRule.emptyCatch.title, SwiftInspectionRule.redundantVoidReturn.title].sorted())
        let redundant = nodes.first { $0.ruleCode == "redundant-void-return" }
        XCTAssertEqual(redundant?.count, 2)
        XCTAssertEqual(redundant?.subtitle, "Redundant code")
        XCTAssertEqual(run.entries.first?.inspection.language, .swift)

        options.grouping = .severity
        let bySeverity = IDEInspectionResultsTree.build(entries: run.entries, resolved: [], excluded: [], options: options)
        XCTAssertEqual(bySeverity.map(\.title), ["Warnings", "Weak warnings"])
        XCTAssertEqual(run.title, "Inspection: Whole project")
    }

    func testARunByNameTitlesItWithTheSwiftRule() {
        let run = IDEInspectionRun(
            language: .swift, scopeTitle: "A.swift", onlyRuleCodes: ["force-unwrap"], includeProjectRules: false, profileName: "Swift settings"
        )
        XCTAssertEqual(run.title, "\(SwiftInspectionRule.forceUnwrap.title): A.swift")
    }

    func testCatalogsAreKeptPerLanguage() {
        XCTAssertNotNil(IDEInspectionLanguage.swift.rule(code: "force-unwrap"))
        XCTAssertNil(IDEInspectionLanguage.java.rule(code: "force-unwrap"))
        XCTAssertEqual(IDEInspectionLanguage.swift.rules.count, SwiftInspectionRule.allCases.count)
        XCTAssertEqual(IDEInspectionRuleInfo(SwiftInspectionRule.redundantVoidReturn).hasQuickFix, true)
        XCTAssertEqual(IDEInspectionRuleInfo(SwiftInspectionRule.emptyCatch).hasQuickFix, false)
    }

    // MARK: - Entry points

    func testExplorerAndContextMenuRouteByExtension() async throws {
        let workspace = try await makeWorkspace()
        let swift = directory.appendingPathComponent("Sources/A.swift")
        try "let a = 1\n".write(to: swift, atomically: true, encoding: .utf8)

        workspace.inspectCode(forExplorerItem: swift)
        XCTAssertEqual(workspace.inspectionRuns.pendingScopeRequest?.language, .swift)
        XCTAssertEqual(workspace.inspectionRuns.pendingScopeRequest?.selectedFiles, [swift])

        workspace.inspectionRuns.pendingScopeRequest = nil
        XCTAssertEqual(workspace.inspectionContextMenuItems(url: swift).map(\.title), ["Inspect Code…"])
        XCTAssertEqual(workspace.inspectionContextMenuItems(url: directory.appendingPathComponent("A.java")).map(\.title), ["Inspect Code…"])
        XCTAssertTrue(workspace.inspectionContextMenuItems(url: directory.appendingPathComponent("notes.txt")).isEmpty)

        workspace.presentRunInspectionByName(rule: IDEInspectionRuleInfo(SwiftInspectionRule.forceTry))
        XCTAssertEqual(workspace.inspectionRuns.pendingScopeRequest?.language, .swift)
        XCTAssertEqual(workspace.inspectionRuns.pendingScopeRequest?.rule?.code, "force-try")
    }

    // MARK: - A real run

    func testRunFindsProblemsInClosedFilesFixAllRewritesThemAndTheReportListsThem() async throws {
        let file = directory.appendingPathComponent("Sources/T.swift")
        let source = "func a() -> Void { }\nfunc b() -> () { }\nfunc c(x: Int?) {\n    let y = x!\n    _ = y\n}\n"
        try source.write(to: file, atomically: true, encoding: .utf8)
        try "let ok = 1\n".write(to: directory.appendingPathComponent("Sources/Clean.swift"), atomically: true, encoding: .utf8)
        try "// not Swift\n".write(to: directory.appendingPathComponent("Sources/Other.java"), atomically: true, encoding: .utf8)
        let workspace = try await makeWorkspace()

        var options = SwiftInspectionOptions()
        options.enabled = ["force-unwrap"]
        let run = workspace.startInspection(IDEInspectionLaunch(
            swiftScope: SwiftInspectionScope(kind: .project), options: options, onlyRules: nil
        ))
        try await waitForRun(run)
        XCTAssertEqual(run.language, .swift)
        XCTAssertEqual(run.results.keys.map(\.lastPathComponent), ["T.swift"])
        XCTAssertEqual(run.entries.map(\.inspection.id).sorted(), ["force-unwrap", "redundant-void-return", "redundant-void-return"])
        XCTAssertEqual(workspace.inspectionRuns.selection, .run(run.id))

        // The result's own fixes, from the file's current text.
        let entry = try XCTUnwrap(run.entries.first { $0.inspection.id == "redundant-void-return" })
        let fixes = await workspace.quickFixes(for: entry)
        XCTAssertEqual(fixes.first?.title, "Remove return type")
        XCTAssertTrue(fixes.contains { $0.title.hasPrefix("Suppress") })

        let report = IDEWorkspace.inspectionReport(for: run, root: directory)
        XCTAssertEqual(report.entries.map(\.path), Array(repeating: "Sources/T.swift", count: 3))
        XCTAssertEqual(report.entries.map(\.line), [1, 2, 4])
        // The export says it is Swift's, with Swift's rule titles, not "Umbra Java Inspections" and bare codes.
        let sarif = String(decoding: report.sarif(), as: UTF8.self)
        XCTAssertTrue(sarif.contains("Umbra Swift Inspections"), sarif)
        XCTAssertFalse(sarif.contains("Umbra Java Inspections"))
        XCTAssertTrue(sarif.contains(SwiftInspectionRule.redundantVoidReturn.title), sarif)
        XCTAssertTrue(sarif.contains(SwiftInspectionRule.redundantVoidReturn.group.title), sarif)
        XCTAssertTrue(report.html().contains(SwiftInspectionRule.forceUnwrap.title))

        await workspace.applyInspectionFixAll(ruleCode: "redundant-void-return", in: run)
        let fixed = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(fixed, "func a() { }\nfunc b() { }\nfunc c(x: Int?) {\n    let y = x!\n    _ = y\n}\n")
        XCTAssertEqual(run.entries.map(\.inspection.id), ["force-unwrap"])
        XCTAssertEqual(run.resolved.count, 2)
    }

    func testDisablingASwiftInspectionFromAResultTurnsItOffInSettings() async throws {
        let workspace = try await makeWorkspace()
        workspace.disableInspection(code: "redundant-void-return", language: .swift)
        XCTAssertFalse(workspace.inspections.activeSwiftProfile.isEnabled(.redundantVoidReturn))
        XCTAssertFalse(workspace.swiftInspectionOptions(for: nil).isEnabled(.redundantVoidReturn), "the editor's analysis follows the profile")
        workspace.inspectionCommands.showInspectionSettings(code: "redundant-void-return", language: .swift)
        XCTAssertEqual(workspace.requestedSettingsDomain, .swift)
        XCTAssertEqual(workspace.inspections.focusedRuleCode, "redundant-void-return")
    }

    func testTheMenusCommandsTurnTheRuleOffAndOpenItsSettings() async throws {
        let workspace = try await makeWorkspace()
        workspace.inspectionCommands.performCodeActionCommand(CodeActionCommand(id: SwiftInspectionCommand.disable, arguments: ["redundant-void-return"]))
        XCTAssertFalse(workspace.inspections.activeSwiftProfile.isEnabled(.redundantVoidReturn))
        workspace.inspectionCommands.performCodeActionCommand(CodeActionCommand(id: SwiftInspectionCommand.configure, arguments: ["redundant-void-return"]))
        XCTAssertEqual(workspace.requestedSettingsDomain, .swift)

        workspace.inspectionCommands.performCodeActionCommand(CodeActionCommand(id: SwiftInspectionCommand.quiet, arguments: ["empty-catch"]))
        XCTAssertEqual(workspace.inspections.activeSwiftProfile.resolution(of: .emptyCatch).severity, .noHighlighting)
    }

    func testProjectWideInspectionsAskTheIndexAndOnlyRunWhenAsked() async throws {
        try "func used() {}\nfunc orphan() {}\n".write(to: directory.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
        try "func caller() { used() }\nprivate func hidden() {}\n".write(to: directory.appendingPathComponent("Sources/B.swift"), atomically: true, encoding: .utf8)
        let workspace = try await makeWorkspace()
        let wide = workspace.startInspection(IDEInspectionLaunch(
            swiftScope: SwiftInspectionScope(kind: .project), profile: .standard, profileName: "Default",
            root: directory, onlyRules: nil, includeProjectRules: true
        ))
        try await waitForRun(wide)
        let messages = wide.entries.map(\.inspection.message).sorted()
        XCTAssertEqual(messages, [
            "'caller' is never used in the project.", "'hidden' is private and nothing else in this file mentions it.",
            "'orphan' is never used in the project.",
        ])

        let plain = workspace.startInspection(IDEInspectionLaunch(
            swiftScope: SwiftInspectionScope(kind: .project), profile: .standard, profileName: "Default",
            root: directory, onlyRules: nil, includeProjectRules: false
        ))
        try await waitForRun(plain)
        XCTAssertEqual(plain.entries.map(\.inspection.message), ["'hidden' is private and nothing else in this file mentions it."],
                       "the private one needs only its file; the project-wide one waits to be asked")
    }

    func testSavingRunsTheIndexBackedInspectionsAndAnotherFilesCallClearsThem() async throws {
        let a = directory.appendingPathComponent("Sources/A.swift")
        let b = directory.appendingPathComponent("Sources/B.swift")
        let aText = "func orphan() {}\n"
        try aText.write(to: a, atomically: true, encoding: .utf8)
        try "func other() {}\n".write(to: b, atomically: true, encoding: .utf8)
        let workspace = try await makeWorkspace()
        await workspace.swiftSupport.waitForIndex()
        for _ in 0..<200 {
            let hasA = await workspace.swiftSupport.index.contains(a)
            let hasB = await workspace.swiftSupport.index.contains(b)
            if hasA, hasB { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        await workspace.openDocument(from: a)
        workspace.host(for: workspace.workbench.activePaneID).textView.text = aText
        let savedA = await workspace.saveActiveDocument()
        XCTAssertTrue(savedA, "saving A runs the index-backed pass")
        let shown = await pollInspection(of: aText, at: a, in: workspace, present: true)
        XCTAssertTrue(shown, "saving A shows that nobody calls orphan")

        // A call added in another file clears A's finding after that file's save. The edit goes
        // through `replace` (as typing does), so the adapter's snapshot follows on its debounce.
        await workspace.openDocument(from: b)
        let bText = "func other() { orphan() }\n"
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        textView.replace(NSRange(location: 0, length: (textView.text as NSString).length), withText: bText)
        let flushed = await waitForBuffer(bText, at: b, in: workspace)
        XCTAssertTrue(flushed, "the edit flushes to the adapter before the save")
        let savedB = await workspace.saveActiveDocument()
        XCTAssertTrue(savedB, "saving B re-runs every open document's pass")
        let cleared = await pollInspection(of: aText, at: a, in: workspace, present: false)
        XCTAssertTrue(cleared, "B's call reaches A's pass before it asks the index")
    }

    /// Waits until the adapter's document for `url` shows `text` (edits flush on a debounce).
    private func waitForBuffer(_ text: String, at url: URL, in workspace: IDEWorkspace) async -> Bool {
        let key = url.standardizedFileURL
        for _ in 0..<200 {
            let current = workspace.swiftSupport.openSwiftDocuments?().first {
                $0.url?.standardizedFileURL == key
            }.map { $0.contentSnapshot.text ?? $0.substring(utf16Offset: 0, length: $0.contentSnapshot.utf16Length) }
            if current == text { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// Polls A's merged analysis until the unused-declaration finding is (or is not) there.
    private func pollInspection(of text: String, at url: URL, in workspace: IDEWorkspace, present: Bool) async -> Bool {
        for _ in 0..<200 {
            let ids = workspace.swiftSupport.inspections.analysis(of: text, url: url).findings.map(\.id)
            if ids.contains(SwiftInspectionRule.unusedDeclaration.code) == present { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func testAResultMenuOffersSafeDeleteForAProjectWideFinding() async throws {
        let a = directory.appendingPathComponent("Sources/A.swift")
        let b = directory.appendingPathComponent("Sources/B.swift")
        let aText = "func orphan() {}\nfunc keeper() {}\nfunc caller() { keeper() }\n"
        try aText.write(to: a, atomically: true, encoding: .utf8)
        try "func other() {}\n".write(to: b, atomically: true, encoding: .utf8)
        let workspace = try await makeWorkspace()
        await workspace.swiftSupport.waitForIndex()
        for _ in 0..<200 {
            let hasA = await workspace.swiftSupport.index.contains(a)
            let hasB = await workspace.swiftSupport.index.contains(b)
            if hasA, hasB { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // The entry as a run would hold it: the finding and its editor range.
        let options = SwiftInspectionOptions().only([.unusedDeclaration])
        let analysis = await SwiftInspectionPipeline.analyze(
            text: aText, options: options, url: a, isTest: false, lookup: workspace.swiftSupport.index,
            cache: SwiftSyntaxParseCache(capacity: 1)
        )
        let finding = try XCTUnwrap(analysis.findings.first {
            $0.id == SwiftInspectionRule.unusedDeclaration.code && $0.message.contains("'orphan'")
        })
        let entry = IDEInspectionRun.Entry(
            key: "safe-delete", url: a,
            inspection: IDEInspectionFinding(SwiftLocatedInspection(
                inspection: finding, range: analysis.map.range(bytes: finding.bytes)
            ))
        )
        let fixes = await workspace.quickFixes(for: entry)
        XCTAssertEqual(fixes.first?.title, "Safe delete 'orphan'")
        XCTAssertTrue(fixes.contains { $0.title.hasPrefix("Suppress") })
    }

    func testTheCommitCheckCountsStagedSwiftFilesAndReviewOpensTheirRun() async throws {
        let bad = directory.appendingPathComponent("Sources/Bad.swift")
        let good = directory.appendingPathComponent("Sources/Good.swift")
        try "func f() {\n    do { try g() } catch { }\n}\nfunc g() throws {}\n".write(to: bad, atomically: true, encoding: .utf8)
        try "func ok() {}\n".write(to: good, atomically: true, encoding: .utf8)
        let workspace = try await makeWorkspace()

        let analysis = await workspace.analyzeForCommit([bad, good])
        XCTAssertEqual(analysis.warnings, 1, "the empty catch is a warning")
        XCTAssertEqual(analysis.errors, 0)
        XCTAssertEqual(analysis.paths, ["Sources/Bad.swift"])

        // A profile that switches the rule off for that file leaves nothing to count.
        workspace.inspections.edit { $0.swift.setEnabled(false, for: .emptyCatch) }
        let quiet = await workspace.analyzeForCommit([bad])
        XCTAssertFalse(quiet.hasProblems)

        workspace.reviewCommitAnalysis(relativePaths: ["Sources/Bad.swift"])
        let run = try XCTUnwrap(workspace.inspectionRuns.selectedRun)
        XCTAssertEqual(run.language, .swift)
        try await waitForRun(run)
    }
}

