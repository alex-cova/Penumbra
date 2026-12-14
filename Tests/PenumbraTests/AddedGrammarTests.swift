import AppKit
import XCTest
import PenumbraLanguages
@testable import Penumbra

/// The vendored PHP, C#, Scala, Zig, Terraform, Ruby, R, Lua and Dart grammars: each query compiles
/// against its grammar and colours the basic roles of a sample.
final class AddedGrammarTests: XCTestCase {
    private static let palette = ThemePalette(
        id: "test", name: "Test", isDark: true,
        background: 0x000000, text: 0xFFFFFF,
        gutterBackground: 0, gutterHairline: 0, lineNumber: 0,
        selectedLineBackground: 0, selectedLinesLineNumber: 0, selectedLinesGutterBackground: 0,
        invisibleCharacters: 0, pageGuideHairline: 0, pageGuideBackground: 0, markedTextBackground: 0,
        comment: 0x110000, constant: 0x220000, type: 0x330000, function: 0x440000, keyword: 0x550000,
        number: 0x660000, property: 0x770000, string: 0x880000, variableBuiltin: 0x990000,
        punctuation: 0xAA0000
    )

    private struct Sample {
        let id: String
        let source: String
        /// Text in the source and the palette colour its first character must have.
        let expected: [(String, UInt32)]
    }

    private static let comment = palette.comment
    private static let type = palette.type
    private static let function = palette.function
    private static let keyword = palette.keyword
    private static let number = palette.number
    private static let property = palette.property
    private static let string = palette.string

    private static let samples: [Sample] = [
        Sample(id: "php", source: "<?php\n// note\nfunction greet() { return \"hi\" . 42; }\n",
               expected: [("// note", comment), ("function", keyword), ("greet", function), ("return", keyword),
                          ("\"hi", string), ("42", number)]),
        Sample(id: "csharp", source: "// note\nclass Greeter { string Greet() { return \"hi\" + 42; } }\n",
               expected: [("// note", comment), ("class", keyword), ("Greeter", type), ("Greet()", function),
                          ("return", keyword), ("\"hi", string), ("42", number)]),
        Sample(id: "scala", source: "// note\nobject Greeter { def greet(): String = { return \"hi\" + 42 } }\n",
               expected: [("// note", comment), ("object", keyword), ("greet", function), ("String", type),
                          ("\"hi", string), ("42", number)]),
        Sample(id: "zig", source: "// note\nfn greet() u8 { const s = \"hi\"; return 42; }\n",
               expected: [("// note", comment), ("fn", keyword), ("greet", function), ("u8", type),
                          ("\"hi", string), ("return", keyword), ("42", number)]),
        Sample(id: "terraform", source: "# note\nresource \"aws_s3\" \"b\" {\n  count = 42\n  name = upper(var.id)\n}\n",
               expected: [("# note", comment), ("resource", keyword), ("\"aws_s3", string), ("count", property),
                          ("42", number), ("upper", function), ("var.", palette.variableBuiltin)]),
        Sample(id: "ruby", source: "# note\ndef greet\n  return \"hi\" + 42.to_s\nend\n",
               expected: [("# note", comment), ("def", keyword), ("greet", function), ("return", keyword),
                          ("\"hi", string), ("42", number), ("end", keyword)]),
        Sample(id: "r", source: "# note\ngreet <- function(x) { if (x) paste(\"hi\", 42) }\n",
               expected: [("# note", comment), ("function", keyword), ("paste", function), ("\"hi", string),
                          ("42", number), ("if", keyword)]),
        Sample(id: "lua", source: "-- note\nlocal function greet() return \"hi\" .. 42 end\n",
               expected: [("-- note", comment), ("local", keyword), ("greet", function), ("return", keyword),
                          ("\"hi", string), ("42", number)]),
        Sample(id: "dart", source: "// note\nclass Greeter { String greet() { return \"hi\" + 42.toString(); } }\n",
               expected: [("// note", comment), ("class", keyword), ("Greeter", type), ("return", keyword),
                          ("\"hi", string), ("42", number)])
    ]

    func testEveryQueryCompilesAgainstItsGrammar() throws {
        for sample in Self.samples {
            let language = try XCTUnwrap(BundledLanguages.language(forIdentifier: sample.id), sample.id)
            let query = try XCTUnwrap(language.highlightsQuery, sample.id)
            XCTAssertNoThrow(try language.replacingQueries(highlights: query), sample.id)
            XCTAssertNotNil(language.lineCommentPrefix, sample.id)
        }
    }

    func testSamplesAreColored() throws {
        let theme = PaletteTheme(palette: Self.palette, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        for sample in Self.samples {
            let language = try XCTUnwrap(BundledLanguages.language(forIdentifier: sample.id), sample.id)
            let highlighted = StringSyntaxHighlighter(theme: theme, language: language).syntaxHighlight(sample.source)
            let text = highlighted.string as NSString
            for (needle, expected) in sample.expected {
                let range = text.range(of: needle)
                XCTAssertNotEqual(range.location, NSNotFound, "\(sample.id): \(needle)")
                guard range.location != NSNotFound else { continue }
                let color = highlighted.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
                XCTAssertEqual(color, NSColor(rgb: expected), "\(sample.id): \(needle)")
            }
        }
    }
}
