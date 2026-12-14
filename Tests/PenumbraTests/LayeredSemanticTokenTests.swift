import XCTest
@testable import EditorIntelligence

final class LayeredSemanticTokenTests: XCTestCase {
    private struct Fixed: SemanticTokenProviding {
        let highlights: [SemanticHighlight]?
        func semanticHighlights(forSource source: String) async -> [SemanticHighlight]? { highlights }
    }

    private func highlight(_ range: Range<Int>, _ name: String) -> SemanticHighlight {
        SemanticHighlight(range: range, highlightName: name)
    }

    func testTheOverlayWinsWhereItSpeaksAndTheBaseKeepsTheRest() async {
        let base = [highlight(0..<3, "type.class"), highlight(4..<8, "function.call"), highlight(10..<12, "property")]
        let overlay = [highlight(4..<8, "variable"), highlight(20..<22, "type")]
        let provider = LayeredSemanticTokenProvider(base: Fixed(highlights: base), overlay: Fixed(highlights: overlay))
        let result = await provider.semanticHighlights(forSource: "")
        XCTAssertEqual(result, [base[0], overlay[0], base[2], overlay[1]])
    }

    func testAFinerBaseNameSurvivesACoarserOverlayOfTheSameRange() {
        let base = [highlight(0..<3, "type.enum"), highlight(4..<8, "variable.parameter")]
        let overlay = [highlight(0..<3, "type"), highlight(4..<8, "variable")]
        XCTAssertEqual(LayeredSemanticTokenProvider.merge(base, under: overlay), base)
    }

    func testAServerThatAnswersNothingLeavesTheBaseShowing() async {
        let base = [highlight(0..<3, "type.class")]
        for answer: [SemanticHighlight]? in [nil, []] {
            let provider = LayeredSemanticTokenProvider(base: Fixed(highlights: base), overlay: Fixed(highlights: answer))
            let result = await provider.semanticHighlights(forSource: "")
            XCTAssertEqual(result, base)
        }
    }

    func testTheBaseIsHandedOverBeforeTheOverlayAnswers() async {
        let base = [highlight(0..<3, "type.class")]
        let provider = LayeredSemanticTokenProvider(
            base: Fixed(highlights: base), overlay: Fixed(highlights: [highlight(5..<6, "type")]))
        let early = Box()
        _ = await provider.semanticHighlights(forSource: "", documentURL: nil, interim: { await early.set($0) })
        let seen = await early.value
        XCTAssertEqual(seen, base)
    }

    private actor Box {
        var value: [SemanticHighlight]?
        func set(_ value: [SemanticHighlight]) { self.value = value }
    }
}
