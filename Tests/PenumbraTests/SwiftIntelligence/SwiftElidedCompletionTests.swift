import EditorIntelligence
import Foundation
import SwiftIntelligence
import TypeScriptIntelligence
import XCTest

/// File-backed documents reach completion with no snapshot text. The providers have to read the
/// ranged reader, or an open Swift or TypeScript file offers nothing.
final class SwiftElidedCompletionTests: XCTestCase {
    func testSwiftElidedDocumentCompletesLocalAndMember() async {
        let source = """
        struct Context {
            var radius: Int
            func run(box: Context) {
                let alpha = 1
                al
                box.
            }
        }
        """
        let url = URL(fileURLWithPath: "/tmp/ElidedContext.swift")
        let index = SwiftIndex()
        let statement = await items(source: source, marker: "\n        al", language: "swift", url: url) {
            await SwiftCompletionProvider(index: index).provide(context: $0)
        }
        XCTAssertTrue(statement.contains("alpha"), "\(statement)")
        let member = await items(source: source, marker: "box.", language: "swift", url: url) {
            await SwiftCompletionProvider(index: index).provide(context: $0)
        }
        XCTAssertTrue(member.contains("radius"), "\(member)")
        XCTAssertFalse(member.contains("alpha"))
    }

    func testTypeScriptElidedDocumentCompletesLocalAndMember() async {
        let source = """
        class Context {
            radius = 1
            run(box: Context) {
                const alpha = 1
                al
                box.
            }
        }
        """
        let url = URL(fileURLWithPath: "/tmp/ElidedContext.ts")
        let index = TypeScriptIndex()
        let cache = TypeScriptAnalysis.makeCache()
        let statement = await items(source: source, marker: "\n        al", language: "typescript", url: url) {
            await TypeScriptCompletionProvider(cache: cache, index: index).provide(context: $0)
        }
        XCTAssertTrue(statement.contains("alpha"), "\(statement)")
        let member = await items(source: source, marker: "box.", language: "typescript", url: url) {
            await TypeScriptCompletionProvider(cache: cache, index: index).provide(context: $0)
        }
        XCTAssertTrue(member.contains("radius"), "\(member)")
        XCTAssertFalse(member.contains("alpha"))
    }

    private func items(
        source: String, marker: String, language: String, url: URL,
        provide: (CompletionContext) async -> [CompletionItem]
    ) async -> [String] {
        let ns = source as NSString
        let found = ns.range(of: marker)
        precondition(found.location != NSNotFound)
        let caret = found.location + found.length
        let prefixStart = marker.hasSuffix(".") ? caret : caret - 2
        let end = CompletionCorpusRunner.position(in: source, utf16Offset: caret)
        let start = CompletionCorpusRunner.position(in: source, utf16Offset: prefixStart)
        let stored = source
        let reader = TextRangeReader(utf16Length: ns.length) { offset, length in
            let text = stored as NSString
            return text.substring(with: NSRange(location: offset, length: length))
        }
        let document = Document(
            url: url,
            displayName: url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: 1, utf16Length: ns.length, text: nil, rangeReader: reader),
            selection: Selection(range: TextRange(start: end, end: end)),
            cursor: Cursor(position: end),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: language
        )
        let context = CompletionContext(
            document: document,
            cursor: Cursor(position: end),
            trigger: marker.hasSuffix(".") ? .keystroke(".") : .keystroke("l"),
            prefix: marker.hasSuffix(".") ? "" : "al",
            range: TextRange(start: start, end: end),
            invocationCount: 1
        )
        return await provide(context).map(\.label)
    }
}
