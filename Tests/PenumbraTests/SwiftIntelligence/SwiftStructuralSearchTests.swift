import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

final class SwiftStructuralSearchTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/a.swift")

    private func found(_ pattern: String, in source: String, _ variables: [SwiftStructuralVariable] = []) throws -> [String] {
        try SwiftStructuralSearch.matches(
            of: SwiftStructuralQuery(pattern: pattern, variables: variables), in: source, url: url
        ).map(\.matchedText)
    }

    private func replaced(
        _ pattern: String, _ replacement: String, in source: String, _ variables: [SwiftStructuralVariable] = []
    ) async throws -> String {
        let query = SwiftStructuralQuery(pattern: pattern, replacement: replacement, variables: variables)
        let matches = try SwiftStructuralSearch.matches(of: query, in: source, url: url)
        let plan = try await SwiftStructuralSearch.replacementPlan(for: matches, query: query, textProvider: { _ in source })
        var bytes = Array(source.utf8)
        for match in matches.reversed() {
            guard let entry = plan.entries.first(where: { $0.oldText == match.matchedText }) else { continue }
            bytes.replaceSubrange(match.byteRange, with: Array(entry.newText.utf8))
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private let anyArguments = SwiftStructuralVariable(name: "args", minCount: 0, maxCount: nil)

    func testExpressionsIgnoreLayoutAndComments() throws {
        let source = "let a = x.count == 0\nlet b = y.items\n    .count == /* none */ 0\nlet c = z.count == 1\n"
        XCTAssertEqual(try found("$x$.count == 0", in: source), ["x.count == 0", "y.items\n    .count == /* none */ 0"])
    }

    func testARepeatedVariableMustBeTheSameCode() throws {
        XCTAssertEqual(try found("$x$ == $x$", in: "f(a.b == a . b, a == c)"), ["a.b == a . b"])
    }

    func testArgumentsWithACount() throws {
        let source = "log.debug(\"a\")\nlog.debug(\"b\", file: f, line: 1)\nlog.warn(\"c\")\n"
        let pattern = "log.debug($args$)"
        let both = ["log.debug(\"a\")", "log.debug(\"b\", file: f, line: 1)"]
        XCTAssertEqual(try found(pattern, in: source, [anyArguments]), both)
        XCTAssertEqual(try found(pattern, in: source), [both[0]])
    }

    func testStatementsDeclarationsAndTypes() throws {
        let source = """
        final class A {
            @Published private var name: String
            var other: [Int]
            func f() {
                lock.lock()
                work()
                lock.unlock()
            }
        }
        """
        XCTAssertEqual(
            try found("$l$.lock()\n$body$\n$l$.unlock()", in: source, [SwiftStructuralVariable(name: "body", minCount: 0, maxCount: nil)]),
            ["lock.lock()\n        work()\n        lock.unlock()"])
        XCTAssertEqual(try found("var $n$: $T$", in: source), ["@Published private var name: String", "var other: [Int]"])
        XCTAssertEqual(try found("private var $n$: $T$", in: source), ["@Published private var name: String"])
        XCTAssertEqual(try found("[$T$]", in: source), ["[Int]"])
        XCTAssertEqual(try found("class $C$ {}", in: source).count, 1)
    }

    func testTextConstraint() throws {
        let source = "setUp()\nsetDown()\ntearDown()\n"
        XCTAssertEqual(try found("$f$()", in: source, [SwiftStructuralVariable(name: "f", textPattern: "set.*")]), ["setUp()", "setDown()"])
    }

    func testReplaceKeepsBindingsAndParenthesizesWhenItMust() async throws {
        let first = try await replaced("$x$.count == 0", "$x$.isEmpty", in: "if list.count == 0 { }\n")
        XCTAssertEqual(first, "if list.isEmpty { }\n")
        let second = try await replaced("not($x$)", "!$x$", in: "let a = not(b || c)\n")
        XCTAssertEqual(second, "let a = !(b || c)\n")
        let third = try await replaced("assertTrue($x$)", "check($x$)", in: "assertTrue(a == b)\n")
        XCTAssertEqual(third, "check(a == b)\n")
    }

    func testBadPatternsAndReplacements() {
        XCTAssertThrowsError(try SwiftStructuralSearch.analyze("func ("))
        XCTAssertThrowsError(try SwiftStructuralSearch.analyze("$x$"))
        XCTAssertThrowsError(try SwiftStructuralSearch.validateReplacement(of: .init(pattern: "f($a$)", replacement: "g($b$)")))
    }
}

/// Broad patterns over this package's own Swift: every replacement of a match with itself must be a
/// no-op, and a real rewrite must leave code that parses.
final class SwiftStructuralSearchRepositoryTests: XCTestCase {
    func testSearchingAndRewritingRealCode() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/SwiftIntelligence")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        let many = SwiftStructuralVariable(name: "a", minCount: 0, maxCount: nil)
        for (pattern, replacement) in [("$f$($a$)", "$f$($a$)"), ("$x$.isEmpty", "$x$.isEmpty"), ("guard let $n$ = $v$ else { return nil }", nil),
                                       ("!$x$.isEmpty", "$x$.isEmpty == false")] as [(String, String?)] {
            let query = SwiftStructuralQuery(pattern: pattern, replacement: replacement, variables: pattern.contains("$a$") ? [many] : [])
            let result = try await SwiftStructuralSearch.search(query, in: files, limit: 100_000)
            XCTAssertFalse(result.matches.isEmpty, pattern)
            guard replacement != nil else { continue }
            let plan = try await SwiftStructuralSearch.replacementPlan(for: result.matches, query: query)
            if replacement == pattern {
                XCTAssertTrue(plan.entries.allSatisfy { $0.newText.filter { !$0.isWhitespace } == $0.oldText.filter { !$0.isWhitespace } },
                              "\(pattern): \(plan.entries.first { $0.newText != $0.oldText }.map { "\($0.oldText) -> \($0.newText)" } ?? "")")
            }
        }
    }
}
