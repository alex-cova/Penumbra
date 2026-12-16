import AppKit
import PenumbraLanguages
import XCTest
@testable import Penumbra

final class PaletteCaptureCacheTests: XCTestCase {
    private let palette = ThemeCatalog.palette(id: "armada-dark", fallbackDark: true)

    func testCatalogIdentityAndFallbacks() {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let names = ["function.declaration", "string.escape.special", "unknown", "markup.quote", "markup.strikethrough"]
        let kotlin = TreeSitterQuery.CaptureCatalog(language: "kotlin", names: names)
        let first = theme.captureTable(for: kotlin)
        XCTAssertTrue(first === theme.captureTable(for: kotlin))
        XCTAssertEqual(first.styles[0].traits, .bold)
        XCTAssertNil(first.styles[2].foreground)
        for language in ["python", "markdown", "kotlin"] {
            let other = TreeSitterQuery.CaptureCatalog(language: language, names: names.reversed())
            let table = theme.captureTable(for: other)
            XCTAssertFalse(first === table)
            for (index, name) in other.names.enumerated() {
                let style = table.styles[index]
                let color = theme.textColor(for: name, language: language)
                XCTAssertEqual(style.foreground, color)
                XCTAssertEqual(style.traits, theme.fontTraits(for: name, language: language))
                XCTAssertEqual(style.decoration, theme.decoration(for: name, language: language, foreground: color))
            }
        }
    }

    func testHeadingFontsFollowThemeAndScaling() throws {
        let catalog = TreeSitterQuery.CaptureCatalog(language: "markdown", names: ["markup.heading.1"])
        let small = PaletteTheme(size: 12, palette: palette, postscriptName: nil)
        let large = PaletteTheme(size: 18, palette: palette, postscriptName: nil)
        let flat = PaletteTheme(size: 18, palette: palette, postscriptName: nil, markupStyle: .none)
        let smallFont = try XCTUnwrap(small.captureTable(for: catalog).styles[0].font)
        let largeFont = try XCTUnwrap(large.captureTable(for: catalog).styles[0].font)
        XCTAssertTrue(smallFont === small.font(for: "markup.heading.1"))
        XCTAssertGreaterThan(largeFont.pointSize, smallFont.pointSize)
        XCTAssertNil(flat.captureTable(for: catalog).styles[0].font)
    }

    func testInjectedLanguagesAndThemeSwitch() throws {
        let source = "<script>function greet(name) { return this.name; }</script><style>div { color: red; }</style>"
        let dark = PaletteTheme(palette: palette, postscriptName: nil)
        let light = PaletteTheme(palette: ThemeCatalog.palette(id: "hextech-light", fallbackDark: false), postscriptName: nil)
        let highlighter = StringSyntaxHighlighter(theme: dark, language: .html, languageProvider: BundledLanguageProvider())
        for theme in [dark, light, dark] {
            highlighter.theme = theme
            let result = highlighter.syntaxHighlight(source)
            for (token, language, name) in [
                ("script", "html", "keyword.tag"), ("this", "javascript", "variable.builtin.this"),
                ("div", "css", "keyword.tag"), ("color", "css", "property.name")
            ] {
                let offset = (source as NSString).range(of: token).location
                let actual = result.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor
                XCTAssertEqual(actual, theme.textColor(for: name, language: language), token)
            }
        }
    }

    func testConcurrentReadsAndCatalogEviction() {
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        let catalog = TreeSitterQuery.CaptureCatalog(language: "java", names: ["string.escape"])
        let original = theme.captureTable(for: catalog)
        let originalID = ObjectIdentifier(original)
        DispatchQueue.concurrentPerform(iterations: 128) { _ in
            XCTAssertEqual(originalID, ObjectIdentifier(theme.captureTable(for: catalog)))
        }
        for _ in 0..<64 {
            _ = theme.captureTable(for: .init(language: "java", names: ["keyword"]))
        }
        let refreshed = theme.captureTable(for: catalog)
        XCTAssertFalse(original === refreshed)
        XCTAssertEqual(original.styles[0].foreground, refreshed.styles[0].foreground)
    }
}

extension PaletteCaptureCacheTests {
    func testBatchAndInteractiveAttributesAgree() throws {
        let samples = [
            ("java", "@Deprecated class Demo { int n = 42; }"),
            ("kotlin", "fun greet(name: String) = name"),
            ("html", "<script>function greet(name) { return this.name; }</script><style>div { color: red; }</style>"),
            ("markdown", "# Heading\n\n> quote\n")
        ]
        for (id, source) in samples {
            let language = try XCTUnwrap(TreeSitterLanguage.bundled(forIdentifier: id))
            let theme = PaletteTheme(palette: palette, postscriptName: nil)
            let state = TextViewState(text: source, theme: theme, language: language, languageProvider: BundledLanguageProvider())
            let highlighter = try XCTUnwrap(state.languageMode.createLineSyntaxHighlighter() as? TreeSitterSyntaxHighlighter)
            XCTAssertFalse(highlighter.usesCaptureTables)
            highlighter.theme = theme
            func render() -> NSAttributedString {
                let text = NSMutableAttributedString(string: source)
                highlighter.syntaxHighlight(LineSyntaxHighlighterInput(
                    attributedString: text, byteRange: ByteRange(from: 0, to: source.byteCount)
                ))
                return text
            }
            let interactive = render()
            highlighter.usesCaptureTables = true
            XCTAssertTrue(interactive.isEqual(to: render()), id)
        }
    }
}
