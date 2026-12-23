import AppKit
import Foundation
import Penumbra
import XCTest

@testable import Umbra

@MainActor
final class IDEAgentRichBlocksTests: XCTestCase {
    func testMermaidIsRecognisedByFenceLanguage() {
        XCTAssertTrue(IDEAgentRichBlocks.isMermaid("mermaid"))
        XCTAssertTrue(IDEAgentRichBlocks.isMermaid(" Mermaid "))
        XCTAssertFalse(IDEAgentRichBlocks.isMermaid("swift"))
        XCTAssertFalse(IDEAgentRichBlocks.isMermaid(nil))
    }

    func testAFenceWithAGrammarComesBackColoured() async throws {
        let highlighted = await IDEAgentRichBlocks.highlight("let answer = 42\n", language: "swift")
        let text = try XCTUnwrap(highlighted)
        XCTAssertEqual(String(text.characters), "let answer = 42\n")
        let colours = Set(text.runs.compactMap { $0.appKit.foregroundColor })
        XCTAssertGreaterThan(colours.count, 1, "keywords and numbers should not share one colour")
        let ns = NSAttributedString(text)
        var hasFont = false
        ns.enumerateAttribute(.font, in: NSRange(location: 0, length: ns.length)) { value, _, _ in
            if value != nil { hasFont = true }
        }
        XCTAssertFalse(hasFont, "the font is left to the view")
    }

    func testAFenceWithoutAGrammarOrLanguageStaysPlain() async {
        let unknown = await IDEAgentRichBlocks.highlight("a b c", language: "no-such-language")
        let unlabelled = await IDEAgentRichBlocks.highlight("a b c", language: nil)
        XCTAssertNil(unknown)
        XCTAssertNil(unlabelled)
    }

    func testAnOversizedFenceIsNotHighlighted() async {
        let huge = String(repeating: "x = 1\n", count: IDEAgentRichBlocks.maxHighlightedCharacters)
        let highlighted = await IDEAgentRichBlocks.highlight(huge, language: "swift")
        XCTAssertNil(highlighted)
    }

    func testAFlowchartIsDrawn() async {
        let diagram = await IDEAgentRichBlocks.diagram("graph TD\n  A[Start] --> B[End]\n")
        guard case let .image(image, size) = diagram else {
            return XCTFail("expected a drawn diagram, got \(diagram)")
        }
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    func testABrokenDiagramReportsWhyInsteadOfDrawing() async {
        let diagram = await IDEAgentRichBlocks.diagram("this is not mermaid at all {{{")
        guard case .failed(let message) = diagram else {
            return XCTFail("expected a failure, got \(diagram)")
        }
        XCTAssertFalse(message.isEmpty)
    }

    // MARK: - Colours that suit the chat's brightness

    /// Runs `body` with the given UI scheme and editor theme, then puts both back.
    private func withAppearance(dark: Bool, editorTheme: String, _ body: () async throws -> Void) async rethrows {
        let store = IDEThemeStore.shared
        let savedScheme = store.scheme
        defer {
            store.setScheme(savedScheme)
            IDEPreferences.shared.applyTheme()
        }
        store.setScheme(dark ? IDEUmbraUIColorScheme.shared : IDEUmbraLightUIColorScheme.shared)
        let font = IDEEditorTheme.shared.current.font
        IDEEditorTheme.shared.rebuild(themeID: editorTheme, fontSize: Double(font.pointSize), fontName: IDEEditorFonts.defaultFamilyName)
        try await body()
    }

    private func luminance(_ colour: NSColor) -> Double {
        let rgb = colour.usingColorSpace(.sRGB) ?? colour
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb.redComponent) + 0.7152 * channel(rgb.greenComponent) + 0.0722 * channel(rgb.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (high, low) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
        return (high + 0.05) / (low + 0.05)
    }

    func testADarkEditorThemeInALightChatGetsALightSyntaxTheme() async {
        await withAppearance(dark: false, editorTheme: ThemeCatalog.defaultDarkID) {
            let shared = IDEEditorTheme.shared
            let theme = shared.syntaxTheme(dark: false)
            XCTAssertFalse(theme === shared.current)
            XCTAssertGreaterThanOrEqual(contrast(theme.textColor, IDEAppearance.NSToken.editor), 4.5)
            XCTAssertEqual(theme.font.pointSize, shared.current.font.pointSize)
        }
    }

    func testALightEditorThemeInADarkChatGetsADarkSyntaxTheme() async {
        await withAppearance(dark: true, editorTheme: ThemeCatalog.defaultLightID) {
            let shared = IDEEditorTheme.shared
            let theme = shared.syntaxTheme(dark: true)
            XCTAssertFalse(theme === shared.current)
            XCTAssertGreaterThanOrEqual(contrast(theme.textColor, IDEAppearance.NSToken.editor), 4.5)
        }
    }

    func testAMatchingEditorThemeIsUsedAsItIs() async {
        await withAppearance(dark: true, editorTheme: ThemeCatalog.defaultDarkID) {
            XCTAssertTrue(IDEEditorTheme.shared.syntaxTheme(dark: true) === IDEEditorTheme.shared.current)
        }
        await withAppearance(dark: false, editorTheme: ThemeCatalog.defaultLightID) {
            XCTAssertTrue(IDEEditorTheme.shared.syntaxTheme(dark: false) === IDEEditorTheme.shared.current)
        }
    }

    /// The raster cache keeps highlights for one theme instance, so asking twice must not build a second one.
    func testTheFallbackThemeIsTheSameInstanceUntilTheEditorThemeChanges() async {
        await withAppearance(dark: false, editorTheme: ThemeCatalog.defaultDarkID) {
            let shared = IDEEditorTheme.shared
            let first = shared.syntaxTheme(dark: false)
            XCTAssertTrue(shared.syntaxTheme(dark: false) === first)
            shared.rebuild(themeID: ThemeCatalog.defaultDarkID, fontSize: 14, fontName: IDEEditorFonts.defaultFamilyName)
            XCTAssertFalse(shared.syntaxTheme(dark: false) === first, "a rebuilt editor font must reach the fallback")
        }
    }

    func testHighlightedCodeReadsOnALightChatWithADarkEditorTheme() async throws {
        try await withAppearance(dark: false, editorTheme: ThemeCatalog.defaultDarkID) {
            let highlighted = await IDEAgentRichBlocks.highlight("func sum(_ a: Int) -> Int {\n    return a + 1\n}\n", language: "swift")
            let text = try XCTUnwrap(highlighted)
            let background = IDEAppearance.NSToken.editor
            var worst = Double.infinity
            for run in text.runs {
                guard let colour = run.appKit.foregroundColor else { continue }
                worst = min(worst, contrast(colour, background))
            }
            print("RICHBLOCKS worst contrast on a light chat: \(worst)")
            XCTAssertGreaterThanOrEqual(worst, 3.0, "every token must stay legible on the chat's background")
        }
    }

    func testChangingTheEditorThemeChangesTheKeyThatHighlightsAgain() async {
        await withAppearance(dark: false, editorTheme: ThemeCatalog.defaultLightID) {
            let before = IDEAgentRichBlocks.appearanceKey
            IDEEditorTheme.shared.rebuild(
                themeID: ThemeCatalog.defaultDarkID,
                fontSize: Double(IDEEditorTheme.shared.current.font.pointSize),
                fontName: IDEEditorFonts.defaultFamilyName)
            XCTAssertNotEqual(IDEAgentRichBlocks.appearanceKey, before)
        }
    }
}
