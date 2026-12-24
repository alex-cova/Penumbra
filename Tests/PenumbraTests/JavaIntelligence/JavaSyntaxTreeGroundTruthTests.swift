@testable import JavaIntelligence
import XCTest

/// The tree-sitter-java shapes `JavaSourceStubBuilder` and completion are written against, complete code and the
/// half-typed code completion sees. A grammar upgrade that changes one fails here, next to the source it changed for,
/// before it shows up as a missing symbol or an empty popup.
///
/// `Fixtures/Java/SyntaxShapes.txt` holds each source line followed by its indented S-expression. After an intended
/// change, check what reads the shape, then write the tree from the failure into the file.
final class JavaSyntaxTreeGroundTruthTests: XCTestCase {
    func testTheGrammarStillProducesTheShapesTheBuilderReads() throws {
        let text = try String(contentsOf: JavaFixtures.directory.appendingPathComponent("SyntaxShapes.txt"), encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertEqual(lines.count, 96, "48 sources, each with its tree")
        let parser = JavaSyntaxParser()
        for index in stride(from: 0, to: lines.count - 1, by: 2) {
            let source = lines[index]
            let tree = try XCTUnwrap(parser.parse(source), source)
            XCTAssertEqual(tree.rootNode.sExpression, lines[index + 1].trimmingCharacters(in: .whitespaces), source)
        }
    }

    /// The fixture whose compiled class the stub tests compare against has to parse without recovery.
    func testTheFixtureSourceParsesWithoutErrors() throws {
        let source = try String(contentsOf: JavaFixtures.directory.appendingPathComponent("src/Fixture.java"), encoding: .utf8)
        let shape = try XCTUnwrap(JavaSyntaxParser().parse(source)).rootNode.sExpression
        XCTAssertTrue(shape.contains("class_declaration"), shape)
        XCTAssertFalse(shape.contains("ERROR"), shape)
        XCTAssertFalse(shape.contains("MISSING"), shape)
    }
}
