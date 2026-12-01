import EditorIntelligence
import XCTest
@testable import JavaIntelligence

/// A comment inside a parameter or argument list is not a parameter or an argument. Tree-sitter keeps comments among
/// the named children, so a rule that counts them reads `toString(/* none */)` as a call with one argument.
final class JavaCommentArityInspectionTests: XCTestCase {
    private func count(_ rule: JavaInspectionRule, _ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source), file: file, line: line)
        let context = try XCTUnwrap(
            JavaInspectionContext(
                source: source, tree: tree, url: URL(fileURLWithPath: "/proj/T.java"), index: JavaIndex(), languageLevel: 21
            ),
            "source must parse", file: file, line: line
        )
        return JavaInspectionRunner.run(context: context, enabled: [rule]).count
    }

    func testAnEmptyArgumentListWithACommentIsStillEmpty() throws {
        let plain = "class T {\n    void f(Object o) {\n        String r = \"a\" + o.toString();\n    }\n}\n"
        let commented = plain.replacingOccurrences(of: "toString()", with: "toString(/* none */)")
        XCTAssertEqual(try count(.unnecessaryToString, plain), 1)
        XCTAssertEqual(try count(.unnecessaryToString, commented), 1)
    }

    func testAnEmptyParameterListWithACommentIsStillEmpty() throws {
        let plain = """
        class T {
            @Override public boolean equals(Object o) { return o == this; }
            @Override public int hashCode() { return 1; }
        }
        """
        let commented = plain.replacingOccurrences(of: "hashCode()", with: "hashCode(/* none */)")
        XCTAssertEqual(try count(.equalsHashCodePair, plain), 0)
        XCTAssertEqual(try count(.equalsHashCodePair, commented), 0, "hashCode(/* none */) is still hashCode()")
    }
}
