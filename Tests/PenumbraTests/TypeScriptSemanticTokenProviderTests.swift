import EditorIntelligence
import Foundation
import XCTest
@testable import TypeScriptIntelligence

/// Armada step 3: module-level variables and instance fields get their own roles, which legacy
/// palettes resolve exactly as before (`variable.global` has no colour, `property.instance` peels to `property`).
final class TypeScriptSemanticTokenProviderTests: XCTestCase {
    private func highlights(_ source: String) async throws -> [SemanticHighlight] {
        let result = await TypeScriptSemanticTokenProvider().semanticHighlights(forSource: source)
        let tokens = try XCTUnwrap(result)
        for (left, right) in zip(tokens, tokens.dropFirst()) {
            XCTAssertLessThanOrEqual(left.range.upperBound, right.range.lowerBound)
        }
        return tokens
    }

    private func roles(_ name: String, in tokens: [SemanticHighlight], of source: String) -> [String] {
        tokens.filter { (source as NSString).substring(with: NSRange($0.range)) == name }.map(\.highlightName)
    }

    func testModuleVariablesAreGlobalButFunctionValuesAndLocalsAreNot() async throws {
        let source = """
        const API = 1;
        let count = 0;
        const helper = () => count;
        function run(step) { const inner = count + step; return inner + API; }
        """
        let tokens = try await highlights(source)
        func roles(_ name: String) -> [String] { self.roles(name, in: tokens, of: source) }
        XCTAssertEqual(roles("API"), ["variable.global", "variable.global"])
        XCTAssertEqual(roles("count").first, "variable.global")
        XCTAssertGreaterThanOrEqual(roles("count").count, 2)
        XCTAssertTrue(roles("count").allSatisfy { $0 == "variable.global" }, "\(roles("count"))")
        XCTAssertFalse(roles("helper").contains("variable.global"))
        XCTAssertTrue(roles("inner").allSatisfy { $0 == "variable.local" }, "\(roles("inner"))")
        XCTAssertTrue(roles("step").allSatisfy { $0 == "variable.parameter" }, "\(roles("step"))")
    }

    func testFieldsAreInstanceMembersUnlessStatic() async throws {
        let source = """
        class Box {
          size = 1;
          static shared = 2;
        }
        """
        let tokens = try await highlights(source)
        func roles(_ name: String) -> [String] { self.roles(name, in: tokens, of: source) }
        XCTAssertEqual(roles("size"), ["property.instance"])
        XCTAssertEqual(roles("shared"), ["property"])
    }

    func testCancelledRequestReturnsNil() async {
        let task = Task { () -> [SemanticHighlight]? in
            while !Task.isCancelled { await Task.yield() }
            return await TypeScriptSemanticTokenProvider().semanticHighlights(forSource: "const a = 1")
        }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
    }
}
