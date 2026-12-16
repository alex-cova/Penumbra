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
