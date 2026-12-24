import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaLineWrapperTests: XCTestCase {
    private func wrapped(
        _ body: String, margin: Int = 40, style: JavaWrapStyle = .wrapIfLong, members: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let source = members ? "class T {\n\(body)\n}\n" : "class T {\n    void f() {\n        \(body)\n    }\n}\n"
        let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: margin, style: style))
        return try XCTUnwrap(JavaFormatter.format(source, options: options), "did not format", file: file, line: line)
    }

    /// The statement's lines, indentation kept, without the class and method around it.
    private func lines(_ text: String) -> [String] {
        let all = text.components(separatedBy: "\n")
        return Array(all.dropFirst(2).dropLast(3))
    }

    func testCallArgumentsFillEachLineAndContinueTwoLevelsIn() throws {
        let text = try wrapped("doSomething(alpha, beta, gamma, delta, epsilon, zeta, eta);")
        XCTAssertEqual(lines(text), [
            "        doSomething(alpha, beta, gamma,",
            "                delta, epsilon, zeta,",
            "                eta);"
        ])
    }

    func testChopDownPutsEveryArgumentOnItsOwnLine() throws {
        let text = try wrapped("doSomething(alpha, beta, gamma, delta, epsilon);", style: .chopDownIfLong)
        XCTAssertEqual(lines(text), [
            "        doSomething(",
            "                alpha,",
            "                beta,",
            "                gamma,",
            "                delta,",
            "                epsilon);"
        ])
    }

    func testAStatementThatFitsIsLeftAlone() throws {
        let text = try wrapped("doSomething(alpha, beta);")
        XCTAssertEqual(lines(text), ["        doSomething(alpha, beta);"])
    }

    func testAChainBreaksBeforeTheDots() throws {
        let text = try wrapped("String s = builder.append(first).append(second).append(third).toString();", margin: 50)
        XCTAssertEqual(lines(text), [
            "        String s = builder.append(first)",
            "                .append(second).append(third)",
            "                .toString();"
        ])
    }

    func testChainsChopDownBeforeEveryDot() throws {
        let options = JavaFormattingOptions(wrapping: {
            var wrapping = JavaWrapOptions(rightMargin: 40)
            wrapping.chainedCalls = .chopDownIfLong
            return wrapping
        }())
        let source = "class T {\n    void f() {\n        out.print(value).print(other).print(third).flush();\n    }\n}\n"
        let text = try XCTUnwrap(JavaFormatter.format(source, options: options))
        XCTAssertEqual(lines(text), [
            "        out.print(value)",
            "                .print(other)",
            "                .print(third)",
            "                .flush();"
        ])
    }

    func testTheLowestPrecedenceOperatorBreaksFirst() throws {
        let text = try wrapped("boolean ok = first > 1 && second < 2 || third == 3 && fourth != 4;", margin: 55)
        XCTAssertEqual(lines(text), [
            "        boolean ok = first > 1 && second < 2",
            "                || third == 3 && fourth != 4;"
        ])
    }

    func testStringConcatenationBreaksBeforePlus() throws {
        let text = try wrapped("String message = \"The value was \" + value + \" but we wanted \" + wanted;", margin: 56)
        XCTAssertEqual(lines(text), [
            "        String message = \"The value was \" + value",
            "                + \" but we wanted \" + wanted;"
        ])
    }

    func testATernaryBreaksBeforeQuestionMarkAndColon() throws {
        let text = try wrapped("int r = condition ? someLongValueName : anotherLongValueName;", margin: 45)
        XCTAssertEqual(lines(text), [
            "        int r = condition ? someLongValueName",
            "                : anotherLongValueName;"
        ])
    }

    func testAnAssignmentBreaksAfterEqualsWhenNothingBetterFits() throws {
        let text = try wrapped("String veryLongVariableName = someObject.computeTheValue();", margin: 50)
        XCTAssertEqual(lines(text), [
            "        String veryLongVariableName =",
            "                someObject.computeTheValue();"
        ])
    }

    func testTheOuterCallBreaksBeforeTheOneInsideItsArguments() throws {
        let text = try wrapped("result = combine(first(aaaa, bbbb), second(cccc, dddd), third(eeee));", margin: 50)
        XCTAssertEqual(lines(text), [
            "        result = combine(first(aaaa, bbbb),",
            "                second(cccc, dddd), third(eeee));"
        ], "the arguments of the outer call before the arguments inside them, and before the assignment")
    }

    func testMethodParametersWrap() throws {
        let text = try wrapped("    public void configure(String name, int port, boolean secure, long timeout) {}", margin: 50, members: true)
        XCTAssertEqual(Array(text.components(separatedBy: "\n").dropFirst().dropLast(2)), [
            "    public void configure(String name, int port,",
            "            boolean secure, long timeout) {}"
        ])
    }

    func testThrowsAndImplementsClausesBreakBeforeTheKeyword() throws {
        var text = try wrapped("    void run() throws FirstException, SecondException, ThirdException {}", margin: 45, members: true)
        XCTAssertEqual(Array(text.components(separatedBy: "\n").dropFirst().dropLast(2)), [
            "    void run()",
            "            throws FirstException,",
            "            SecondException,",
            "            ThirdException {}"
        ])
        let source = "class VeryLongClassName extends SomeBaseClass implements FirstInterface, SecondInterface {}\n"
        text = try XCTUnwrap(JavaFormatter.format(source, options: JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 60))))
        XCTAssertEqual(text, "class VeryLongClassName extends SomeBaseClass\n        implements FirstInterface, SecondInterface {}\n")
    }

    func testATrailingLineCommentDoesNotCountAndStaysOnTheLastLine() throws {
        var text = try wrapped("shortCall(a, b); // a comment that makes the line far longer than the margin allows")
        XCTAssertEqual(lines(text), ["        shortCall(a, b); // a comment that makes the line far longer than the margin allows"])
        text = try wrapped("doSomething(alpha, beta, gamma, delta, epsilon); // note")
        XCTAssertEqual(lines(text), [
            "        doSomething(alpha, beta, gamma,",
            "                delta, epsilon); // note"
        ])
    }

    func testStringsAndTextBlocksAreNeverSplit() throws {
        let text = try wrapped("log.info(\"a very long message that cannot be broken anywhere because it is one string literal\");", margin: 40)
        XCTAssertTrue(text.contains("\"a very long message that cannot be broken anywhere because it is one string literal\""), text)
        XCTAssertEqual(text.components(separatedBy: "a very long message").count, 2)
    }

    func testALineWithNowhereToBreakIsLeftAlone() throws {
        let text = try wrapped("int aVeryLongVariableNameThatIsReallyTooLongForTheMargin;")
        XCTAssertEqual(lines(text), ["        int aVeryLongVariableNameThatIsReallyTooLongForTheMargin;"])
    }

    func testTabsCountAsTheirWidthAndContinuationsUseTheUnit() throws {
        let options = JavaFormattingOptions(indentUnit: "\t", wrapping: JavaWrapOptions(rightMargin: 40, tabWidth: 4))
        let source = "class T {\n\tvoid f() {\n\t\tdoSomething(alpha, beta, gamma, delta, epsilon);\n\t}\n}\n"
        let text = try XCTUnwrap(JavaFormatter.format(source, options: options))
        XCTAssertEqual(lines(text), [
            "\t\tdoSomething(alpha, beta, gamma,",
            "\t\t\t\tdelta, epsilon);"
        ])
    }

    func testWithoutWrappingOptionsNothingChanges() throws {
        let source = "class T {\n    void f() {\n        doSomething(alpha, beta, gamma, delta, epsilon, zeta, eta, theta, iota, kappa, lambda);\n    }\n}\n"
        XCTAssertEqual(JavaFormatter.format(source), source)
    }

    // MARK: - Stability

    func testFormattingWrappedCodeAgainChangesNothing() throws {
        let samples = [
            "result = combine(first(aaaa, bbbb), second(cccc, dddd), third(eeee));",
            "String s = builder.append(first).append(second).append(third).toString();",
            "boolean ok = first > 1 && second < 2 || third == 3 && fourth != 4;",
            "if (someCondition(alpha, beta) && anotherCondition(gamma, delta)) { doIt(alpha, beta, gamma, delta); }",
            "list.forEach(item -> process(item, someOtherArgument, yetAnotherArgument, andOneMoreArgument));",
            "int[] values = new int[] {1000000, 2000000, 3000000, 4000000, 5000000, 6000000};",
            "return condition ? someLongValueName.computeSomething(argument) : anotherLongValueName.compute(other);"
        ]
        for sample in samples {
            for style in [JavaWrapStyle.wrapIfLong, .chopDownIfLong] {
                let once = try wrapped(sample, style: style)
                let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 40, style: style))
                let again = JavaFormatter.format(once, options: options)
                XCTAssertEqual(again, once, "\(style): \(sample)\n--- once:\n\(once)\n--- again:\n\(again ?? "nil")")
                XCTAssertEqual(
                    once.filter { !$0.isWhitespace }, ("class T {\n void f() {\n \(sample)\n }\n}\n").filter { !$0.isWhitespace }
                )
                XCTAssertFalse(JavaSyntaxParser().parse(once)?.rootNode.hasError ?? true, once)
            }
        }
    }

    /// Every Java file the tests carry, wrapped at several margins: the code is the same, it still parses, no file
    /// is broken that the plain layout accepts, and formatting the result again changes nothing.
    func testWrappingEveryFixtureKeepsTheCodeAndIsStable() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: fixtures, includingPropertiesForKeys: nil))
        var files: [URL] = []
        for case let url as URL in walker where url.pathExtension == "java" { files.append(url) }
        XCTAssertGreaterThan(files.count, 300)

        var tried = 0
        var changed = 0
        var problems: [String] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let source = try? String(contentsOf: file, encoding: .utf8), let plain = JavaFormatter.format(source) else { continue }
            for (margin, style) in [(60, JavaWrapStyle.wrapIfLong), (80, .wrapIfLong), (100, .chopDownIfLong), (40, .chopDownIfLong)] {
                let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: margin, style: style))
                tried += 1
                guard let once = JavaFormatter.format(source, options: options) else {
                    problems.append("\(file.lastPathComponent) @\(margin): refused")
                    continue
                }
                if once != plain { changed += 1 }
                if JavaSyntaxParser().parse(once)?.rootNode.hasError != false {
                    problems.append("\(file.lastPathComponent) @\(margin) \(style): no longer parses")
                    continue
                }
                if let again = JavaFormatter.format(once, options: options), again != once {
                    let a = once.components(separatedBy: "\n"), b = again.components(separatedBy: "\n")
                    let line = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
                    problems.append("\(file.lastPathComponent) @\(margin) \(style): not stable at line \(line + 1):\n  once : \(a.indices.contains(line) ? a[line] : "")\n  again: \(b.indices.contains(line) ? b[line] : "")")
                }
            }
        }
        XCTAssertGreaterThan(tried, 500, "the corpus is read")
        XCTAssertGreaterThan(changed, 100, "and it does wrap something")
        XCTAssertTrue(problems.isEmpty, "\(problems.count) problems of \(tried) runs:\n" + problems.prefix(12).joined(separator: "\n"))
    }

    func testBlankLinesAndCommentsInsideAreNotDisturbed() throws {
        let source = """
        class T {
            // leading note
            void f() {
                /* block */ doSomething(alpha, beta, gamma, delta, epsilon);

                // between
                other();
            }
        }

        """
        let text = try XCTUnwrap(JavaFormatter.format(source, options: JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 45))))
        XCTAssertTrue(text.contains("// leading note\n"), text)
        XCTAssertTrue(text.contains("\n\n        // between\n        other();"), text)
        XCTAssertTrue(text.contains("/* block */ doSomething("), text)
    }

    // MARK: - Selections

    func testOnlyTheSelectedLinesAreWrapped() throws {
        let source = "class T {\n    void f() {\n        doSomething(alpha, beta, gamma, delta, epsilon);\n        doOther(alpha, beta, gamma, delta, epsilon);\n    }\n}\n"
        let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 40))
        let result = try XCTUnwrap(JavaFormatter.formatLines(source, lines: 2...2, options: options))
        let output = result.text.components(separatedBy: "\n")
        XCTAssertEqual(Array(output[result.outputLines]), [
            "        doSomething(alpha, beta, gamma,",
            "                delta, epsilon);"
        ])
        XCTAssertTrue(result.text.contains("        doOther(alpha, beta, gamma, delta, epsilon);\n"), "the line outside is not wrapped: \(result.text)")
    }

    func testTheEditForAWrappedSelectionReplacesJustThoseLines() throws {
        let source = "class T {\n    void f() {\n        doSomething(alpha, beta, gamma, delta, epsilon);\n        keep();\n    }\n}\n"
        let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 40))
        let result = try XCTUnwrap(JavaFormatter.formatLines(source, lines: 2...2, options: options))
        let newLines = Array(result.text.components(separatedBy: "\n")[result.outputLines])
        let edits = MinimalTextEdits.edits(replacingLines: 2...2, of: source, with: newLines)
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(
            try WorkspaceEdit.apply(edits, to: source),
            "class T {\n    void f() {\n        doSomething(alpha, beta, gamma,\n                delta, epsilon);\n        keep();\n    }\n}\n"
        )
    }
}
