import AppKit
import XCTest
import PenumbraLanguages
@testable import Penumbra

final class ArmadaTests: XCTestCase {
    private let palette = ThemeCatalog.palette(id: "armada-dark", fallbackDark: true)

    func testInheritanceAndRoundTrip() throws {
        let data = try JSONEncoder().encode(palette)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: data), palette)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["highlights"] = ["keyword": ["fontTraits": [], "foreground": "#123456"],
                              "keyword.control": ["fontTraits": ["italic"]]] as [String: Any]
        let custom = try JSONDecoder().decode(ThemePalette.self, from: JSONSerialization.data(withJSONObject: json))
        let theme = PaletteTheme(palette: custom, postscriptName: nil)
        XCTAssertEqual(theme.fontTraits(for: "keyword.other"), [])
        XCTAssertEqual(theme.fontTraits(for: "keyword.control.if"), .italic)
        XCTAssertEqual(theme.textColor(for: "keyword.control.if"), NSColor(rgb: 0x123456))
        XCTAssertNil(theme.textColor(for: "unknown"))
    }

    func testSourceMappings() throws {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        XCTAssertEqual(theme.textColor(for: "string.escape"), NSColor(rgb: 0x82D2CE))
        XCTAssertEqual(theme.textColor(for: "attribute.annotation"), NSColor(rgb: 0xA8CC7C))
        XCTAssertEqual(theme.fontTraits(for: "function.declaration", language: "kotlin"), .bold)
        XCTAssertEqual(theme.fontTraits(for: "function.declaration", language: "python"), [])
        XCTAssertEqual(theme.fontTraits(for: "constant.enum", language: "kotlin"), .italic)
        let kotlin = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: "kotlin"))
        let sample = StringSyntaxHighlighter(theme: theme, language: kotlin).syntaxHighlight("fun hello() = 42")
        let font = try XCTUnwrap(sample.attribute(.font, at: 4, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold))
    }
}

extension ArmadaTests {
    func testPreviewGrammarsAndThemes() throws {
        let samples = [
            "css": "div { color: #123456 !important; }",
            "yaml": "key: &id value\nother: *id",
            "javascript": "function greet(name) { return this.name }",
            "typescript": "function greet(name: string) { return name }",
            "java": "@Deprecated class Demo { int count = 1; }",
            "kotlin": "fun greet() = 123",
            "swift": "func greet() { print(42) }",
            "python": "def greet(self): return 42",
            "json": #"{"name": "Hi\n"}"#,
            "html": "<div>Hi</div>"
        ]
        for (id, source) in samples {
            let grammar = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: id))
            XCTAssertNoThrow(try grammar.replacingQueries(highlights: grammar.highlightsQuery), id)
            for palette in ThemeCatalog.all {
                let theme = PaletteTheme(palette: palette, postscriptName: nil)
                let output = StringSyntaxHighlighter(theme: theme, language: grammar).syntaxHighlight(source)
                XCTAssertEqual(output.string, source)
                var colors = Set<NSColor>()
                output.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: output.length)) { value, _, _ in
                    if let color = value as? NSColor { colors.insert(color) }
                }
                XCTAssertGreaterThan(colors.count, 1, "\(id) in \(palette.id)")
            }
        }
    }

    func testDecorationsAndInvalidColor() throws {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        XCTAssertFalse(theme.usesDecorations(language: "java"))
        XCTAssertTrue(theme.usesDecorations(language: "markdown"))
        XCTAssertTrue(theme.usesDecorations(language: "html", canInject: true))
        let quote = theme.decoration(for: "markup.quote", language: "markdown", foreground: nil)
        XCTAssertEqual(quote?.background, NSColor(rgb: 0x2A2B2D))
        XCTAssertNil(theme.decoration(for: "markup.quote", language: "java", foreground: nil))
        let strike = theme.decoration(for: "markup.strikethrough", language: "markdown", foreground: nil)
        XCTAssertEqual(strike?.effect, .strikethrough)
        XCTAssertThrowsError(try JSONDecoder().decode(ThemeHighlightStyle.self, from: Data(#"{"background":"bad"}"#.utf8)))
    }
}

extension ArmadaTests {
    func testSemanticPrecedenceAndRemoval() throws {
        let grammar = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: "java"))
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let source = "class Demo {}"
        let state = TextViewState(text: source, theme: theme, language: grammar)
        let highlighter = try XCTUnwrap(state.languageMode.createLineSyntaxHighlighter() as? TreeSitterSyntaxHighlighter)
        highlighter.theme = theme
        let store = SemanticHighlightStore()
        highlighter.semanticHighlights = store
        let text = NSMutableAttributedString(string: source)
        let input = LineSyntaxHighlighterInput(attributedString: text, byteRange: ByteRange(from: 0, to: source.byteCount))
        let range = NSRange(location: 6, length: 4)
        for (name, color) in [("attribute", 0xA8CC7C), ("unknown", 0x87C3FF), ("", 0x87C3FF)] {
            store.set(name.isEmpty ? [] : [SyntaxHighlightRange(range: range, highlightName: name)])
            highlighter.syntaxHighlight(input)
            XCTAssertEqual(text.attribute(.foregroundColor, at: 6, effectiveRange: nil) as? NSColor, NSColor(rgb: UInt32(color)))
        }
    }

    func testDecorationRunAndDiagnosticPriority() {
        let range = NSRange(location: 0, length: 3)
        let token = TokenDecoration(background: .green, effect: .dotted, color: .blue)
        let text = NSAttributedString(string: "abc", attributes: [TokenDecoration.key: token])
        let fragment = LineFragment(id: LineFragmentID(lineId: "demo", lineFragmentIndex: 0),
                                    index: 0, visibleRange: range, line: CTLineCreateWithAttributedString(text),
                                    descent: 2, baseSize: .zero, scaledSize: .zero, yPosition: 0)
        var highlights: [HighlightedRangeFragment] = []
        TokenDecoration.insert(TokenDecoration.fragments(for: fragment), into: &highlights)
        XCTAssertEqual(highlights.map(\.tokenEffect), [nil, .dotted])
        highlights = [HighlightedRangeFragment(range: range, containsStart: true, containsEnd: true,
                                               color: .red, cornerRadius: 0, style: .squiggle(color: .red))]
        TokenDecoration.insert(TokenDecoration.fragments(for: fragment), into: &highlights)
        XCTAssertEqual(highlights.map(\.color), [.green, .red])
    }
}

extension ArmadaTests {
    func testAuditedGrammarColors() throws {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let cases: [(String, String, String, UInt32)] = [
            ("rust", "fn run(value: i32) {}", "i32", 0x82BBF4),
            ("rust", "fn main() { println!(\"hello\"); }", "println", 0xA8CC7C),
            ("toml", "enabled = true", "true", 0x82D2CE),
            ("toml", "day = 2026-12-16", "2026", 0xAF9CFF),
            ("lua", "return self.value + 42", "self", 0xCC7C8A),
            ("lua", "return self.value + 42", "42", 0xAF9CFF),
            ("r", "x <- 42 + 1", "+", 0x82D2CE),
            ("r", "x <- 42 + 1", "42", 0xAF9CFF),
            ("zig", "const n = @sizeOf(u32);", "@sizeOf", 0xA8CC7C)
        ]
        for (id, source, token, expected) in cases {
            let language = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: id))
            let result = StringSyntaxHighlighter(theme: theme, language: language).syntaxHighlight(source)
            let location = (source as NSString).range(of: token).location
            let color = result.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor
            XCTAssertEqual(color, NSColor(rgb: expected), "\(id) \(token)")
        }
    }

    func testEveryExactSourceChannel() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/ArmadaDark.csv")
        let rows = try String(contentsOf: fixture, encoding: .utf8).split(separator: "\n").dropFirst()
        XCTAssertEqual(rows.count, 640)
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let roles: [String: UInt32?] = [
            "selectedLineBackground": palette.selectedLineBackground, "selectionColor": palette.selectionColor,
            "gutterBackground": palette.gutterBackground, "lineNumber": palette.lineNumber,
            "selectedLinesLineNumber": palette.selectedLinesLineNumber, "pageGuideHairline": palette.pageGuideHairline,
            "invisibleCharacters": palette.invisibleCharacters
        ]
        var checked = 0
        for row in rows where row.contains(",exact,") {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6 else { return XCTFail(String(row)) }
            let target = fields[5]
            checked += 1
            if fields[0] == "colors" {
                XCTAssertEqual(try XCTUnwrap(roles[target]), UInt32(fields[3], radix: 16), fields[1])
                continue
            }
            let parts = target.components(separatedBy: ":")
            let language = parts.count == 2 ? parts.first : nil
            let names = target == "text + background" ? ["text"] : parts.last!.components(separatedBy: " + ")
            for name in names {
                for value in fields[3].split(separator: " ") {
                    let pair = value.split(separator: "=")
                    let rgb = try XCTUnwrap(UInt32(pair[1], radix: 16))
                    switch pair[0] {
                    case "FOREGROUND":
                        let color = name == "text" ? theme.textColor : theme.textColor(for: name, language: language)
                        XCTAssertEqual(color, NSColor(rgb: rgb), fields[1])
                    case "BACKGROUND": XCTAssertEqual(palette.background, rgb, fields[1])
                    case "FONT_TYPE":
                        XCTAssertEqual(theme.fontTraits(for: name, language: language).rawValue, Int(rgb), fields[1])
                    case "EFFECT_TYPE":
                        XCTAssertEqual(rgb, 3)
                        XCTAssertEqual(theme.decoration(for: name, language: language, foreground: nil)?.effect, .strikethrough)
                    default: XCTFail(String(row))
                    }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 94)
    }
}

extension ArmadaTests {
    func testJVMDeclarationStyles() throws {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        func check(_ language: String, _ source: String, _ token: String,
                   color: UInt32? = nil, trait: NSFontDescriptor.SymbolicTraits? = nil) throws {
            let grammar = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: language))
            let result = StringSyntaxHighlighter(theme: theme, language: grammar).syntaxHighlight(source)
            let index = (source as NSString).range(of: token).location
            if let color {
                XCTAssertEqual(result.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor,
                               NSColor(rgb: color), token)
            }
            if let trait {
                let font = try XCTUnwrap(result.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
                XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(trait), token)
            }
        }
        try check("java", "enum Color { Green }", "Green", color: 0xD6D6DD)
        try check("java", "@Flag(enabled = true) class Box {}", "enabled", color: 0xA1C377)
        try check("java", "class Box { Box() {} }", "Box()", trait: .bold)
        try check("kotlin", "var total = 1", "total", color: 0xAF9CFF, trait: .italic)
    }
}

extension ArmadaTests {
    /// Step 3: JavaScript labels, parentheses, destructured parameters and instance members, from the
    /// grammar alone. TypeScript keeps its own palette, so its parentheses stay plain punctuation.
    func testJavaScriptLabelsParenthesesParametersAndInstanceMembers() throws {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        func color(_ language: String, _ source: String, _ token: String, at occurrence: Int = 0) throws -> NSColor? {
            let grammar = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: language))
            let result = StringSyntaxHighlighter(theme: theme, language: grammar).syntaxHighlight(source)
            var range = NSRange(location: 0, length: 0)
            for _ in 0...occurrence {
                let start = range.location + range.length
                range = (source as NSString).range(of: token, range: NSRange(location: start, length: source.utf16.count - start))
            }
            return result.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        let loop = "outer: for (;;) { break outer; }"
        XCTAssertEqual(try color("javascript", loop, "outer"), NSColor(rgb: 0xD6D7DA))
        XCTAssertEqual(try color("javascript", loop, "outer", at: 1), NSColor(rgb: 0xD6D7DA))
        XCTAssertEqual(try color("javascript", loop, "("), NSColor(rgb: 0xD1D1D1))
        XCTAssertEqual(try color("javascript", loop, "{"), NSColor(rgb: 0xE0E1E4))
        let params = "function run({ key, value: alias }, [first], ...rest) {}"
        for name in ["key", "alias", "first", "rest"] {
            XCTAssertEqual(try color("javascript", params, name), NSColor(rgb: 0xA1C377), name)
        }
        let members = "class Box { size = 1; static shared = 2; grow() { return this.size } }"
        XCTAssertEqual(try color("javascript", members, "size"), NSColor(rgb: 0xD6D7DA))
        XCTAssertEqual(try color("javascript", members, "size", at: 1), NSColor(rgb: 0xD6D7DA))
        XCTAssertEqual(try color("javascript", members, "shared"), NSColor(rgb: 0xAF9CFF))
        XCTAssertEqual(try color("typescript", "run(1)", "("), NSColor(rgb: 0xE0E1E4))
    }
}
