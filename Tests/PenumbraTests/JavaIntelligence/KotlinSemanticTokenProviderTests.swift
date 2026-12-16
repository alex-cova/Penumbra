import AppKit
import EditorIntelligence
import JavaIntelligence
import PenumbraLanguages
import XCTest
@testable import Penumbra

final class KotlinSemanticTokenProviderTests: XCTestCase {
    private func highlights(_ source: String) async throws -> [SemanticHighlight] {
        let result = await KotlinSemanticTokenProvider().semanticHighlights(forSource: source)
        let tokens = try XCTUnwrap(result)
        for (left, right) in zip(tokens, tokens.dropFirst()) {
            XCTAssertLessThanOrEqual(left.range.upperBound, right.range.lowerBound)
        }
        return tokens
    }

    func testShadowingNamedArgumentsAndReceivers() async throws {
        let source = """
        // 🦉
        var count = 1
        class Box(var value: Int) {
            fun update(count: Int) {
                var current = count
                this.value = current
                other.value = current
                send(count = current)
                list.map { current -> current + count }
                current += count
            }
        }
        """
        let tokens = try await highlights(source)
        func roles(_ name: String) -> [String] {
            tokens.filter { (source as NSString).substring(with: NSRange($0.range)) == name }.map(\.highlightName)
        }
        XCTAssertEqual(roles("count"), ["variable.package.mutable"] + Array(repeating: "variable.parameter", count: 4))
        XCTAssertEqual(roles("value"), ["property.instance.mutable", "property.instance.mutable"])
        XCTAssertEqual(roles("current"), Array(repeating: "variable.local.mutable", count: 4) +
                       ["variable.parameter", "variable.parameter", "variable.local.mutable"])
        XCTAssertTrue(roles("other").isEmpty)
    }

    func testInitializerUsesOuterBindingAndValDoesNotLeak() async throws {
        let source = """
        fun demo() {
            var n = 1
            if (true) {
                val n = n + 1
                print(n)
            }
            print(n)
        }
        """
        let tokens = try await highlights(source)
        XCTAssertEqual(tokens.map(\.highlightName), [
            "variable.local.mutable", "variable.local", "variable.local.mutable", "variable.local", "variable.local.mutable"
        ])
    }

    func testSemanticUnderlineAppearsAndClearsWithoutFontChange() async throws {
        let source = "fun demo() { var n = 1; n += 1 }"
        let tokens = try await highlights(source)
        let palette = ThemeCatalog.palette(id: "armada-dark", fallbackDark: true)
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let grammar = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: "kotlin"))
        let state = TextViewState(text: source, theme: theme, language: grammar)
        let highlighter = try XCTUnwrap(state.languageMode.createLineSyntaxHighlighter() as? TreeSitterSyntaxHighlighter)
        let store = SemanticHighlightStore()
        highlighter.theme = theme
        highlighter.semanticHighlights = store
        let text = NSMutableAttributedString(string: source)
        let input = LineSyntaxHighlighterInput(attributedString: text, byteRange: ByteRange(from: 0, to: source.byteCount))
        highlighter.syntaxHighlight(input)
        let original = NSAttributedString(attributedString: text)
        store.set(tokens.map { SyntaxHighlightRange(range: NSRange($0.range), highlightName: $0.highlightName) })
        highlighter.syntaxHighlight(input)
        let offset = (source as NSString).range(of: "n +=").location
        let effect = try XCTUnwrap(text.attribute(TokenDecoration.key, at: offset, effectiveRange: nil) as? TokenDecoration)
        XCTAssertEqual(effect.effect, .underline)
        XCTAssertEqual(effect.color, NSColor(rgb: 0x555558))
        XCTAssertEqual(text.attribute(.font, at: offset, effectiveRange: nil) as? NSFont, theme.font)
        store.set([])
        highlighter.syntaxHighlight(input)
        XCTAssertTrue(text.isEqual(to: original))
    }
}

extension KotlinSemanticTokenProviderTests {
    func testLargeUnicodeFileOffsets() async throws {
        let source = (0..<1000).map { "fun demo\($0)(n: Int) {\n    // 🦉\n    var x = n\n    x++\n}\n" }.joined()
        let tokens = try await highlights(source)
        XCTAssertEqual(tokens.count, 4000)
        XCTAssertEqual(tokens.last?.range.lowerBound, source.utf16.count - "x++\n}\n".utf16.count)
    }
}

// Scope hardening. Each fixture names the roles expected for every occurrence of an identifier, in
// source order. An empty list means the name is left to syntax.
extension KotlinSemanticTokenProviderTests {
    private func assertRoles(_ source: String, _ expected: [String: [String]],
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let tokens = try await highlights(source)
        let text = source as NSString
        for (name, roles) in expected.sorted(by: { $0.key < $1.key }) {
            let actual = tokens.filter { text.substring(with: NSRange($0.range)) == name }.map(\.highlightName)
            XCTAssertEqual(actual, roles, name, file: file, line: line)
        }
    }

    func testDestructuringDeclaresEachNameAfterItsInitializer() async throws {
        try await assertRoles("""
        fun demo(pair: Pair<Int, Int>) {
            val (first, _) = pair
            var (left, right) = pair
            print(first + left + right)
            listOf(pair).forEach { (a, b) -> print(a + b) }
        }
        """, [
            "pair": Array(repeating: "variable.parameter", count: 4),
            "first": ["variable.local", "variable.local"],
            "left": ["variable.local.mutable", "variable.local.mutable"],
            "right": ["variable.local.mutable", "variable.local.mutable"],
            "a": ["variable.parameter", "variable.parameter"],
            "_": []
        ])
    }

    func testLoopVariableIsInvisibleInItsOwnIterable() async throws {
        try await assertRoles("""
        fun demo(items: List<Int>) {
            var row = items
            for (row in row) { print(row) }
            for ((i, v) in row.withIndex()) { print(i + v) }
            when (val row = row + 1) { 1 -> print(row) else -> {} }
        }
        """, [
            "row": ["variable.local.mutable", "variable.local", "variable.local.mutable", "variable.local",
                    "variable.local.mutable", "variable.local", "variable.local.mutable", "variable.local"],
            "i": ["variable.local", "variable.local"]
        ])
    }

    func testConstructorParametersReachInitializersOnly() async throws {
        try await assertRoles("""
        var seed = "top"
        class Box(seed: Int, val size: Int = seed) : Base(seed) {
            val doubled = seed * 2
            init { println(seed) }
            fun read() = seed
        }
        """, [
            "seed": ["variable.package.mutable"] + Array(repeating: "variable.parameter", count: 5)
                + ["variable.package.mutable"],
            "size": ["property.instance"]
        ])
    }

    func testImplicitReceiversLeaveMembersToSyntax() async throws {
        try await assertRoles("""
        var label = ""
        class View(var title: String) {
            fun render(builder: Builder) {
                val local = 1
                with(builder) { print(title + label + local) }
                title.let { print(title + it) }
                run { this.title = "x" }
                this.title = "y"
            }
        }
        fun String.shout() = length + label.length
        """, [
            "title": Array(repeating: "property.instance.mutable", count: 4),
            "label": ["variable.package.mutable"],
            "local": ["variable.local", "variable.local"],
            "it": ["variable.builtin"],
            "length": []
        ])
    }

    func testAccessorsSeeMembersButNotConstructorParameters() async throws {
        try await assertRoles("""
        class Counter(start: Int) {
            var count = start
                get() = field + offset
                set(value) { field = value + start }
            val offset = 1
        }
        val String.initial: Char
            get() = this[0]
        """, [
            "count": ["property.instance.mutable"],
            "start": ["variable.parameter", "variable.parameter"],
            "offset": ["property.instance", "property.instance"],
            "value": ["variable.parameter", "variable.parameter"],
            "field": [],
            "initial": []
        ])
    }

    func testRangesAfterNonBMPCharactersOnTheSameLine() async throws {
        let source = """
        val s = "🦉𝄞"; val t = s
        fun f() { val `🦉x` = t; print(`🦉x`) }
        """
        try await assertRoles(source, [
            "s": ["variable.package", "variable.package"],
            "t": ["variable.package", "variable.package"],
            "`🦉x`": ["variable.local", "variable.local"]
        ])
        let tokens = try await highlights(source)
        let last = try XCTUnwrap(tokens.last)
        XCTAssertEqual(last.range.upperBound, (source as NSString).range(of: "`)", options: .backwards).location + 1)
    }

    func testCancelledRequestReturnsNil() async throws {
        let source = String(repeating: "fun demo(n: Int) { var x = n; x++ }\n", count: 2000)
        let task = Task { () -> [SemanticHighlight]? in
            while !Task.isCancelled { await Task.yield() }
            return await KotlinSemanticTokenProvider().semanticHighlights(forSource: source)
        }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
    }
}
