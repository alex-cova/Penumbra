import AppKit
import XCTest
import EditorIntelligence
@testable import Penumbra

@MainActor
final class EditorIntelligenceParameterInfoTests: XCTestCase {
    private final class RecordingProvider: SignatureHelpProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var positions: [Int] = []
        var model: ParameterHintsModel?

        init(model: ParameterHintsModel?) {
            self.model = model
        }

        var requestedOffsets: [Int] {
            lock.withLock { positions }
        }

        func signatureHelp(for document: Document, at position: TextPosition) async -> ParameterHintsModel? {
            lock.withLock { positions.append(position.utf16Offset) }
            return model
        }
    }

    private func makeController(
        provider: SignatureHelpProviding?, text: String = "call(one, two)", caret: Int = 8
    ) async throws -> (EditorIntelligenceController, TextView) {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.theme = DefaultTheme()
        textView.text = text
        textView.selectedRange = NSRange(location: caret, length: 0)
        let controller = EditorIntelligenceController(
            textView: textView,
            completionEngine: CompletionEngine(providers: [], debounceInterval: 0),
            hoverEngine: HoverEngine(providers: []),
            diagnosticEngine: DiagnosticEngine(providers: []),
            services: EditorIntelligenceServices(signatureHelpProvider: provider)
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        return (controller, textView)
    }

    func testParameterInfoAsksTheProviderAtTheCaret() async throws {
        let provider = RecordingProvider(model: ParameterHintsModel(signatures: ["void call(int a, int b)"],
                                                                     activeSignature: 0, activeParameter: 1))
        let (controller, textView) = try await makeController(provider: provider)
        withExtendedLifetime(controller) {
            XCTAssertTrue(textView.perform(.showParameterInfo), "The controller handles the action")
        }
        await waitForCondition("the request") { !provider.requestedOffsets.isEmpty }

        XCTAssertEqual(provider.requestedOffsets, [8])
    }

    func testParameterInfoIsNotHandledWithoutAProvider() async throws {
        let (controller, textView) = try await makeController(provider: nil)
        withExtendedLifetime(controller) {
            XCTAssertFalse(textView.perform(.showParameterInfo))
        }
    }

    func testAnEmptyAnswerDoesNotCrash() async throws {
        let provider = RecordingProvider(model: nil)
        let (controller, textView) = try await makeController(provider: provider)
        withExtendedLifetime(controller) {
            XCTAssertTrue(textView.perform(.showParameterInfo))
        }
        await waitForCondition("the request") { !provider.requestedOffsets.isEmpty }
        XCTAssertEqual(provider.requestedOffsets, [8])
    }

    func testCommandPIsParameterInfoOnlyInTheIntelliJKeymap() {
        XCTAssertEqual(Keymap.intelliJ.action(for: KeyStroke(KeyChord("p", .command))), .showParameterInfo)
        // Everywhere else ⌘P is Go to File (Default gained it with the F28 palette keys).
        XCTAssertEqual(Keymap.default_.action(for: KeyStroke(KeyChord("p", .command))), .quickOpenFile)
        XCTAssertEqual(Keymap.sublime.action(for: KeyStroke(KeyChord("p", .command))), .quickOpenFile)
    }

    func testParameterHintsShowEveryOverloadUpToSixRows() {
        let three = ParameterHintsModel(signatures: ["a()", "b(int x)", "c(int x, int y)"], activeSignature: 2)
        XCTAssertEqual(ParameterHintsView.preferredHeight(for: three), 3 * 16 + 12)
        let ten = ParameterHintsModel(signatures: (0..<10).map { "f\($0)(int x)" }, activeSignature: 8)
        XCTAssertEqual(ParameterHintsView.preferredHeight(for: ten), 6 * 16 + 12)
        let empty = ParameterHintsModel(signatures: [])
        XCTAssertEqual(ParameterHintsView.preferredHeight(for: empty), 1 * 16 + 12)
    }

    func testThePopupKeepsTheActiveOverloadVisibleAmongMany() {
        let model = ParameterHintsModel(
            signatures: (0..<8).map { "f\($0)(int x)" }, activeSignature: 7, activeParameter: 0
        )
        let view = ParameterHintsView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 420, height: ParameterHintsView.preferredHeight(for: model))
        XCTAssertEqual(view.frame.height, 6 * 16 + 12)
        // Drawing the clipped list must not trap for an active signature at either end.
        view.displayIfNeeded()
        view.update(model: ParameterHintsModel(signatures: model.signatures, activeSignature: 0))
        view.displayIfNeeded()
    }

    func testClosingANestedCallAsksAgainInsteadOfHidingTheOuterSignature() async throws {
        let provider = RecordingProvider(model: ParameterHintsModel(signatures: ["void outer(int n)", "void inner(int n)"]))
        let (controller, textView) = try await makeController(provider: provider, text: "outer(inner(a", caret: 13)
        withExtendedLifetime(controller) {
            XCTAssertTrue(textView.perform(.showParameterInfo))
        }
        await waitForCondition("the first request") { !provider.requestedOffsets.isEmpty }
        let before = provider.requestedOffsets.count
        textView.insertText(")")
        await waitForCondition("a second request after the closing paren") { provider.requestedOffsets.count > before }
        XCTAssertEqual(provider.requestedOffsets.last, 14)

        provider.model = nil
        let count = provider.requestedOffsets.count
        textView.insertText(")")
        await waitForCondition("the provider asked after leaving the call") { provider.requestedOffsets.count > count }
        await waitForCondition("the hints hide") { !controller.isShowingParameterHints }
    }

    func testClosingTheCallHidesTheHintsWhenTheProviderHasNoAnswer() async throws {
        let provider = RecordingProvider(model: ParameterHintsModel(signatures: ["void call(int a, int b)"]))
        let (controller, textView) = try await makeController(provider: provider, text: "call(a", caret: 6)
        withExtendedLifetime(controller) {
            XCTAssertTrue(textView.perform(.showParameterInfo))
        }
        await waitForCondition("the hints show") { controller.isShowingParameterHints }
        provider.model = nil
        textView.insertText(")")
        await waitForCondition("the hints hide") { !controller.isShowingParameterHints }
    }
}
