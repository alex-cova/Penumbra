import XCTest
import AppKit
import Penumbra
import EditorIntelligence

private final class MockRenameProvider: RenameProviding, @unchecked Sendable {
    var target: RenameTarget?
    var plan: RenamePlan
    private(set) var renameCalls: [String] = []
    private(set) var optionsSeen: [RenameOptions] = []

    init(target: RenameTarget?, plan: RenamePlan = RenamePlan()) {
        self.target = target
        self.plan = plan
    }

    func prepareRename(_ context: NavigationContext) async -> RenameTarget? { target }

    func rename(_ context: NavigationContext, to newName: String) async throws -> RenamePlan {
        renameCalls.append(newName)
        return plan
    }

    func rename(_ context: NavigationContext, to newName: String, options: RenameOptions) async throws -> RenamePlan {
        optionsSeen.append(options)
        return try await rename(context, to: newName)
    }
}

@MainActor
final class EditorIntelligenceControllerRenameTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/Foo.java")

    private func makeRange(_ start: Int, _ end: Int) -> EditorIntelligence.TextRange {
        EditorIntelligence.TextRange(
            start: TextPosition(line: 0, column: start, utf16Offset: start),
            end: TextPosition(line: 0, column: end, utf16Offset: end)
        )
    }

    private func makeController(provider: RenameProviding?) async throws -> (EditorIntelligenceController, TextView) {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.theme = DefaultTheme()
        textView.text = "class Foo {}"
        textView.selectedRange = NSRange(location: 7, length: 0)
        let controller = EditorIntelligenceController(
            textView: textView,
            completionEngine: CompletionEngine(providers: [], debounceInterval: 0),
            hoverEngine: HoverEngine(providers: []),
            diagnosticEngine: DiagnosticEngine(providers: []),
            services: EditorIntelligenceServices(renameProvider: provider)
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        return (controller, textView)
    }

    private func entry(_ newText: String = "Bar", ambiguous: Bool = false, readOnly: Bool = false) -> RenamePlanEntry {
        RenamePlanEntry(
            url: url, range: makeRange(6, 9), oldText: "Foo", newText: newText,
            lineText: "class Foo {}", isAmbiguous: ambiguous, isReadOnly: readOnly
        )
    }

    func testRenameActionIsHandledWithoutProviderAndDoesNotPrompt() async throws {
        let (controller, textView) = try await makeController(provider: nil)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        var prompted = false
        controller.onRequestRename = { _, _ in prompted = true }
        XCTAssertTrue(textView.perform(.rename))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(prompted)
    }

    func testPrepareReturningNilNeverPrompts() async throws {
        let provider = MockRenameProvider(target: nil)
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        var prompted = false
        controller.onRequestRename = { _, _ in prompted = true }
        XCTAssertTrue(controller.rename())
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(prompted)
        XCTAssertTrue(provider.renameCalls.isEmpty)
    }

    func testCancelledPromptDoesNotPlan() async throws {
        let provider = MockRenameProvider(target: RenameTarget(range: makeRange(6, 9), currentName: "Foo"))
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        controller.onRequestRename = { _, completion in completion(nil) }
        var presented = false
        controller.onPresentRenamePlan = { _, _ in presented = true }
        controller.rename()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(provider.renameCalls.isEmpty)
        XCTAssertFalse(presented)
    }

    func testTheHostsTextOccurrencesChoiceReachesTheProvider() async throws {
        let provider = MockRenameProvider(
            target: RenameTarget(range: makeRange(6, 9), currentName: "Foo", offersTextOccurrences: true),
            plan: RenamePlan(entries: [entry()])
        )
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        controller.onPresentRenamePlan = { _, _ in }

        controller.onRequestRename = { _, completion in completion("Bar") }
        controller.rename()
        await waitForCondition("the first plan") { provider.optionsSeen.count == 1 }
        XCTAssertEqual(provider.optionsSeen, [RenameOptions(includesTextOccurrences: false)], "off unless the host asks")

        controller.onRequestRename = { [unowned controller] _, completion in
            controller.renameIncludesTextOccurrences = true
            completion("Bar")
        }
        controller.rename()
        await waitForCondition("the second plan") { provider.optionsSeen.count == 2 }
        XCTAssertEqual(provider.optionsSeen.last, RenameOptions(includesTextOccurrences: true))
    }

    func testAProviderWithoutOptionsStillRenames() async throws {
        // The protocol's default forwards to the two-argument rename.
        struct Plain: RenameProviding {
            func prepareRename(_ context: NavigationContext) async -> RenameTarget? { nil }
            func rename(_ context: NavigationContext, to newName: String) async throws -> RenamePlan {
                RenamePlan(warnings: ["plain \(newName)"])
            }
        }
        let document = Document(
            url: url, displayName: "Foo.java", contentSnapshot: TextSnapshot(version: 0, text: "class Foo {}"),
            selection: Selection(range: makeRange(7, 7)), cursor: Cursor(position: makeRange(7, 7).start),
            viewport: Viewport(x: 0, y: 0, width: 10, height: 10), languageIdentifier: "java"
        )
        let context = NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .definition)
        let plan = try await Plain().rename(context, to: "Bar", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertEqual(plan.warnings, ["plain Bar"])
    }

    func testBlockingErrorIsReportedAndPlanNotPresented() async throws {
        let provider = MockRenameProvider(
            target: RenameTarget(range: makeRange(6, 9), currentName: "Foo"),
            plan: RenamePlan(entries: [entry()], blockingError: "Overrides a library method")
        )
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        controller.onRequestRename = { _, completion in completion("Bar") }
        var presented = false
        controller.onPresentRenamePlan = { _, _ in presented = true }
        var failure: String?
        controller.onRenameFailed = { failure = $0 }
        controller.rename()
        await waitForCondition("the blocking error") { failure != nil }
        XCTAssertEqual(provider.renameCalls, ["Bar"])
        XCTAssertFalse(presented)
        XCTAssertEqual(failure, "Overrides a library method")
    }

    func testPlanIsPresentedAndApplyRunsThroughHost() async throws {
        let provider = MockRenameProvider(
            target: RenameTarget(range: makeRange(6, 9), currentName: "Foo", kindDescription: "class"),
            plan: RenamePlan(entries: [entry(), entry("Bar", ambiguous: true)])
        )
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        var promptedTarget: RenameTarget?
        controller.onRequestRename = { target, completion in
            promptedTarget = target
            completion("Bar")
        }
        var presentedPlan: RenamePlan?
        var applyClosure: ((WorkspaceEdit) async -> WorkspaceEditApplyResult)?
        controller.onPresentRenamePlan = { plan, apply in
            presentedPlan = plan
            applyClosure = apply
        }
        var appliedEdit: WorkspaceEdit?
        let url = self.url
        controller.onApplyWorkspaceEdit = { edit in
            appliedEdit = edit
            return WorkspaceEditApplyResult(appliedFiles: [url])
        }
        controller.rename()
        await waitForCondition("the plan") { presentedPlan != nil }

        XCTAssertEqual(promptedTarget?.currentName, "Foo")
        XCTAssertEqual(presentedPlan?.entries.count, 2)
        let plan = try XCTUnwrap(presentedPlan)
        let result = await applyClosure?(plan.workspaceEdit())
        XCTAssertEqual(result?.appliedFiles, [url])
        // The ambiguous entry is left out by default.
        XCTAssertEqual(appliedEdit?.editCount, 1)
        XCTAssertEqual(appliedEdit?.changes[url]?.first?.replacement, "Bar")
    }

    func testUnchangedNameIsIgnored() async throws {
        let provider = MockRenameProvider(target: RenameTarget(range: makeRange(6, 9), currentName: "Foo"))
        let (controller, textView) = try await makeController(provider: provider)
        // Only this test holds them: the controller keeps its text view weakly and would be released after its last use.
        defer { withExtendedLifetime((controller, textView)) {} }
        controller.onRequestRename = { _, completion in completion("Foo") }
        controller.rename()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(provider.renameCalls.isEmpty)
    }

    func testRenameTargetDefaultValidation() {
        let target = RenameTarget(range: makeRange(0, 1), currentName: "a")
        XCTAssertNotNil(target.validate(""))
        XCTAssertNotNil(target.validate("1abc"))
        XCTAssertNotNil(target.validate("a-b"))
        XCTAssertNil(target.validate("_ok$1"))
    }

    func testRenameIsBoundInEveryPreset() {
        // ⇧F6 is IntelliJ's key, and Default and Sublime use it too; VS Code has F2 (F28).
        XCTAssertEqual(Keymap.intelliJ.action(for: KeyStroke(KeyChord(code: 0x61, .shift))), .rename)
        XCTAssertEqual(Keymap.default_.action(for: KeyStroke(KeyChord(code: 0x61, .shift))), .rename)
        XCTAssertEqual(Keymap.sublime.action(for: KeyStroke(KeyChord(code: 0x61, .shift))), .rename)
        XCTAssertEqual(Keymap.vsCode.action(for: KeyStroke(KeyChord(code: 0x78))), .rename)
        XCTAssertEqual(EditorActionID.rename.title, "Rename…")
    }
}
